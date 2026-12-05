# Enterprise Bot — DevOps take-home

| Part | Where |
|---|---|
| 1. Service (Python/Flask + gunicorn) | `service/` |
| 2. Helm chart | `chart/` |
| 3. One-command setup | `setup.sh` |
| 4. Debug lab | `lab/`: fixes in `broken-chart/`, notes in `FINDINGS.md`, recording in `part4-session.log` |
| 5. Written question | `ANSWERS.md` |

My work laptop doesn't have Docker, kind or WSL, and its kubectl is 1.22. So I did everything
in a GitHub Codespace. `.devcontainer/` sets up Docker-in-Docker, kubectl 1.31, helm 3.16 and
kind 0.24.

## Running it

```bash
./setup.sh    # creates or reuses kind cluster "demo", installs ingress-nginx, builds and loads the image, installs release "demo" in namespace "demo"
./setup.sh    # running it again is safe; exits 0
```

Every `kubectl`/`helm` call in the script uses the `kind-demo` context explicitly, so it can't
hit some other cluster in your kubeconfig. If 80/443 are taken, set `HTTP_PORT`/`HTTPS_PORT`.

## Checking it works

```bash
# through the ingress
curl -s -H "Host: demo.local" http://localhost/
# {"app":"demo","pod":"demo-5f956b6949-g97z7","version":"0.1.0"}

curl -s -o /dev/null -w '%{http_code}\n' -H "Host: demo.local" http://localhost/healthz   # 200
kubectl -n demo get deploy,pods,svc,ingress,cm

# both replicas answer (the "pod" field changes)
for i in 1 2 3 4 5 6; do curl -s -H "Host: demo.local" http://localhost/; echo; done

# patching the ConfigMap shows up without a restart (give it about a minute)
kubectl -n demo patch configmap demo --type merge -p '{"data":{"APP_NAME":"patched"}}'
for i in $(seq 1 12); do curl -s -H "Host: demo.local" http://localhost/; echo; sleep 10; done

# the chart follows overrides
helm template demo ./chart --set replicaCount=3 --set config.appName=foo | grep -E 'replicas:|APP_NAME'
```

Lab:

```bash
cd lab && ./scenario.sh up && ./scenario.sh verify
```

## A few decisions

- **Config changes without a restart.** Env vars are fixed when a container starts, so
  patching the ConfigMap alone wouldn't change `GET /`. The chart passes the ConfigMap in as
  env vars and also mounts it as files in `/etc/demo-config`. The app reads on every request
  and prefers the files when `CONFIG_DIR` is set. The kubelet refreshes mounted ConfigMap
  files, so a patch shows up in about a minute. `docker run -e APP_NAME=...` still works
  because it falls back to the env vars. A `checksum/config` annotation makes
  `helm upgrade --set config.*` roll the pods straight away.
- **Image.** Multi-stage build on `python:3.12.6-slim-bookworm`, gunicorn with 2 workers,
  running as UID 10001. It has to be a number: `runAsNonRoot` can't check a user name, which
  is exactly lab defect 2. In the pod it also has a read-only root filesystem, no
  capabilities, no privilege escalation and `RuntimeDefault` seccomp. `/tmp` is an `emptyDir`
  for gunicorn.
- **Re-running setup.** The script checks before creating the cluster, and uses
  `kubectl apply` and `helm upgrade --install` for the rest. The image tag is a hash of
  `service/`: if the code hasn't changed, the tag is the same and nothing rolls; if it has,
  the pods roll. I build with `--provenance=false` because the Codespace's Docker (containerd
  image store) adds attestation manifests that some kind versions can't load.
- **Updates.** `maxUnavailable: 0` and `maxSurge: 1`, so an update never drops below 2 Ready
  pods.

## Resources: requests `50m` CPU / `96Mi`, limits `250m` CPU / `192Mi`

- **Memory.** A gunicorn master plus 2 sync workers running Flask is roughly 35–45 MiB each,
  so around 100 MiB in total. The request covers that. The limit gives about 2x headroom, so
  normal growth won't get it OOM-killed but a leak still gets caught. I always keep memory
  limits, because they're what protects the node.
- **CPU.** It's idle apart from requests and probes, so 50m is plenty and lets lots of
  replicas fit on a small node. 250m allows short bursts. A CPU limit that's too low costs
  latency (throttling), not outages.
- **I haven't measured these.** kind has no metrics-server. To get real numbers I'd read the
  cgroup files while load-testing with something like `hey`:
  `kubectl -n demo exec <pod> -- cat /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.peak`.

## What I skipped, and the risk

| Skipped | Risk |
|---|---|
| TLS on the Ingress | Plaintext traffic. OK on a local kind cluster, not anywhere else. |
| Pinning the base image by digest | If the `3.12.6-slim-bookworm` tag gets re-pushed, the build changes without me knowing. |
| ingress-nginx `controller-v1.11.2` (pinned; the project is EOL) | It's older than the fixes for the 2025 "IngressNightmare" admission-webhook CVEs (e.g. CVE-2025-1974). Fine for a throwaway local cluster. On a real one I'd upgrade first and then move off it (see `ANSWERS.md`). |
| PodDisruptionBudget, HPA, topology spread | A node drain could take both replicas down together; no scaling under load. On one kind node they share a failure domain anyway. |
| NetworkPolicy | Any pod in the cluster can reach the service. |
| Measured resource numbers | The requests and limits might be wrong. See above. |
| CI pipeline (bonus) | No automatic lint, build or Trivy scan on push. |
| Tests for `app.py` | Only checked with the curl commands above. |
| Lab reporter | Still 0/1 and `/report` fails. What I tried and what I'd do next is in `lab/FINDINGS.md`. |

## For production I'd change

- Push to a registry, pin by digest, sign the image and scan it in CI (Trivy, failing on
  HIGH/CRITICAL).
- Deploy with GitOps (Argo CD or Flux) rather than a script, with values per environment.
- Add TLS with cert-manager, a PDB (`minAvailable: 1`), an HPA, topology spread across zones,
  and a default-deny NetworkPolicy.
- Add a startup probe, and a readiness check that tests real dependencies.
- Set resources from load tests, with VPA in recommend-only mode.
- Use JSON logs, a `/metrics` endpoint, and SLO-based alerts.
- Replace ingress-nginx with Gateway API (`ANSWERS.md`).

## How I used AI

I used Devin (an AI coding agent) as a pair throughout. It ran on my laptop; I ran everything
in the Codespace and pasted the output back to it.

- It explained the brief and the grading checks, and noticed that my laptop couldn't run the
  stack, which is why I moved to a Codespace.
- For parts 1–3 it drafted the code, chart and `setup.sh`. I built, ran and tested all of it.
  The outputs in this README are from my cluster.
- For the lab it suggested commands and helped me read the output. I ran every command
  myself in the recorded session and made the fixes there.
- It drafted `FINDINGS.md`, `ANSWERS.md` and this README from my session output. I reviewed
  and edited them.

Things it got wrong that I had to fix or work around:
- It used `--name t` for a test container, which Docker 29 rejects (names need at least
  2 characters).
- One `kubectl describe rs $(... -o name)` command passed the resource type twice and failed.
- A `sed` range cut off the part of the output I needed.
- A few times `kubectl logs deploy/...` showed an old pod in the middle of a rollout, which
  made one reporter test inconclusive.
- Its first idea for the reporter (a scratch file on the read-only filesystem) turned out to
  be wrong once I looked at the strings in the binary.
