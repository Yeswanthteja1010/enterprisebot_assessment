# Enterprise Bot — DevOps take-home

| Part | Where |
|---|---|
| 1. Service (Python/Flask + gunicorn) | `service/` |
| 2. Helm chart | `chart/` |
| 3. One-command setup | `setup.sh` |
| 4. Debug lab | `lab/` (fixes in `lab/broken-chart/`, write-up in `lab/FINDINGS.md`, recording in `lab/part4-session.log`) |
| 5. Written question | `ANSWERS.md` |

I developed and tested this in a GitHub Codespace (`.devcontainer/` installs Docker-in-Docker,
kubectl 1.31, helm 3.16 and kind 0.24).

## Run it

```bash
./setup.sh          # creates/reuses kind cluster "demo", installs ingress-nginx, builds+loads the image, installs release "demo" in ns "demo"
./setup.sh          # second run is a no-op apart from `helm upgrade`; exits 0
```

`setup.sh` only talks to the `kind-demo` context (`--context` / `--kube-context` on every call),
so it can't touch another cluster in your kubeconfig. `HTTP_PORT`/`HTTPS_PORT` override the host
ports if 80/443 are taken.

## Verify

```bash
# through the ingress
curl -s -H "Host: demo.local" http://localhost/
# {"app":"demo","pod":"demo-5f956b6949-g97z7","version":"0.1.0"}

curl -s -o /dev/null -w '%{http_code}\n' -H "Host: demo.local" http://localhost/healthz   # 200
kubectl -n demo get deploy,pods,svc,ingress,cm

# both replicas serve traffic ("pod" alternates)
for i in 1 2 3 4 5 6; do curl -s -H "Host: demo.local" http://localhost/; echo; done

# config follows the ConfigMap without a restart (allow ~60s for the kubelet to sync)
kubectl -n demo patch configmap demo --type merge -p '{"data":{"APP_NAME":"patched"}}'
for i in $(seq 1 12); do curl -s -H "Host: demo.local" http://localhost/; echo; sleep 10; done

# chart follows overrides
helm template demo ./chart --set replicaCount=3 --set config.appName=foo | grep -E 'replicas:|APP_NAME'
```

Debug lab:

```bash
cd lab && ./scenario.sh up && ./scenario.sh verify
```

## Design choices worth knowing

- **Config reload.** `APP_NAME` and `VERSION` come from the ConfigMap in two ways: as env vars
  (`envFrom`) and as files in `/etc/demo-config`. The app reads them on every request and
  prefers the files when `CONFIG_DIR` is set. That's because env vars are fixed when the
  container starts, while mounted ConfigMap files are refreshed by the kubelet. So a
  `kubectl patch` on the ConfigMap shows up in `GET /` in about a minute with no restart, and
  `docker run -e APP_NAME=...` still works. A `checksum/config` pod annotation makes
  `helm upgrade --set config.*` roll the pods immediately.
- **Image.** Multi-stage build on `python:3.12.6-slim-bookworm`, gunicorn with 2 workers, numeric
  UID 10001. The UID has to be numeric because `runAsNonRoot` can't verify a user name (Defect 2
  in the lab is exactly this). The pod runs with a read-only root filesystem, all capabilities
  dropped, no privilege escalation and `seccompProfile: RuntimeDefault`. Gunicorn's `/tmp` is
  an `emptyDir`.
- **Idempotency.** `setup.sh` checks before creating the cluster, and otherwise uses
  `kubectl apply` and `helm upgrade --install`. The image tag is a hash of `service/`, so a
  re-run with unchanged code produces the same tag and no rollout, while changed code produces
  a new tag and a rollout. I build with `--provenance=false` because the containerd image store
  adds attestation manifests that some kind versions fail to load.
- **Rollout.** `maxUnavailable: 0`, `maxSurge: 1`, so an update never drops below 2 Ready pods.

## Resources — requests `50m` CPU / `96Mi`, limits `250m` CPU / `192Mi`

- **Memory.** Gunicorn master plus 2 sync workers running Flask is roughly 35–45 MiB per
  process, so about 100 MiB in total. The request (96Mi) is what the scheduler reserves for
  that steady state. The limit is about 2x headroom, so normal growth doesn't get the pod
  OOM-killed, while a leak still gets caught. Memory limits are what protect the node, so I
  keep them.
- **CPU.** The service is idle except for requests and probes, so 50m is enough to schedule
  many replicas on a small node. The 250m limit allows short bursts. CPU limits throttle rather
  than kill, so the risk of setting it too low is latency, not outages.
- **These are estimates, not measurements.** kind has no metrics-server. The measurement I'd
  base them on is per-container cgroup usage under load:
  `kubectl -n demo exec <pod> -- cat /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.peak`,
  plus a load test (e.g. `hey`) to see CPU usage and throttling.

## What I deliberately skipped, and the risk

| Skipped | Risk |
|---|---|
| TLS on the Ingress | Traffic is plaintext. Fine for a local kind cluster, not anywhere else. |
| Image pinned by tag, not digest | A re-pushed `3.12.6-slim-bookworm` tag changes the build silently. |
| ingress-nginx `controller-v1.11.2` (pinned, EOL project) | Older than the fixes for the 2025 "IngressNightmare" admission-webhook CVEs (e.g. CVE-2025-1974). Acceptable on a throwaway local cluster; in a real one I'd upgrade first, then migrate off (see `ANSWERS.md`). |
| PodDisruptionBudget, HPA, topology spread | A node drain can take both replicas at once; no scaling under load; on one kind node both replicas share a failure domain anyway. |
| NetworkPolicy | Any pod in the cluster can reach the service. |
| Measured resource numbers | Requests and limits may be off. See above. |
| CI pipeline (optional bonus) | No automated lint, build or Trivy scan on push. |
| Tests for `app.py` | Behaviour is only checked by the curl commands above. |
| Lab: reporter not fully fixed | The `reporter` Deployment stays 0/1 and `/report` fails. Full evidence and next steps are in `lab/FINDINGS.md`. |

## What I'd change for production

- Push images to a registry, pinned by digest, signed, and scanned in CI (Trivy, failing on
  HIGH/CRITICAL). Use an SBOM.
- Deploy through GitOps (Argo CD / Flux) instead of a script, with per-environment values.
- Add TLS via cert-manager, a PDB (`minAvailable: 1`), an HPA on CPU/RPS, topology spread
  across zones, and a default-deny NetworkPolicy.
- Add a startup probe, and a separate readiness check that exercises real dependencies.
- Use resource numbers from real load tests, and VPA in recommend-only mode.
- Use structured JSON logs, a `/metrics` endpoint, and dashboards and alerts on SLOs.
- Replace ingress-nginx with Gateway API (`ANSWERS.md`).

## How I used AI

I used **Devin** (an AI coding agent, in Devin Desktop) throughout. It ran on my Windows
laptop, while I ran everything in a GitHub Codespace and pasted output back to it.

- **Understanding the brief.** It walked me through the requirements and the grading gates,
  and pointed out that my laptop lacked Docker/kind/WSL and had kubectl 1.22. That's why I
  moved to a Codespace.
- **Parts 1–3.** It drafted the app changes, Dockerfile tweaks, chart and `setup.sh`. I built
  and ran everything myself, and the outputs in this README are from my cluster.
- **Part 4.** It suggested which commands to run and helped me interpret the output. I ran
  every command in the recorded session and made the fixes there. The reasoning for each
  defect is in `FINDINGS.md`.
- **Docs.** It drafted `FINDINGS.md`, `ANSWERS.md` and this README from my session output. I
  reviewed and edited them.

**What had to be corrected:**
- It used `--name t` for a test container, which Docker 29 rejects (names need at least
  2 characters).
- A `kubectl describe rs $(... -o name)` command was wrong (it passed the type twice).
- One `sed` range cut off the output I needed (`Mounts:`).
- Several times `kubectl logs deploy/...` read an old pod during a rollout, which made one
  reporter experiment inconclusive.
- It proposed a "scratch file on read-only FS" hypothesis for the reporter that the binary's
  strings disproved.
