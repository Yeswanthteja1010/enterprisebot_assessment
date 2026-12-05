# Findings — Part 4 debug lab

Recording: `lab/part4-session.log` (`script -q`). Defects are numbered in the order
I found them; several were masked by the previous one. Each fix is its own commit.

Final state: 7/11 `verify` checks green. Backend and gateway are verified working by a
deterministic in-cluster probe (see "Observations"); the reporter is **not fully
resolved** — see the last section.

---

## Defect 1 — migrate Job uses `restartPolicy: Always`

**Symptom** — the chart did not install at all:

```
$ ./scenario.sh up
Error: 1 error occurred:
        * Job.batch "migrate" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"
```

**Cause:** `templates/migrate-job.yaml` set `restartPolicy: Always`. A Job's pods must be
able to terminate, so the API only accepts `Never` or `OnFailure`. The error says
"Required value", but the field was present — it held the one value a Job rejects.

**Fix:** `restartPolicy: Never`. Each retry becomes a new pod (bounded by
`backoffLimit: 2`), so logs of failed attempts survive for `kubectl logs`. `OnFailure`
would restart the container in place and make earlier attempts harder to inspect.

**How I found it:** read the helm error, then `cat templates/migrate-job.yaml` and
`helm template ... -s templates/migrate-job.yaml` to confirm the rendered value.

---

## Defect 2 — `runAsNonRoot: true` with an image whose user is non-numeric

**Symptom** — after the chart installed, every pod (and the Job) stuck:

```
pod/backend-794fdd8bbd-k9l42   0/1   CreateContainerConfigError   0   14m
...
Warning  Failed  pod/backend-794fdd8bbd-k9l42  Error: container has runAsNonRoot and image has non-numeric user (nonroot), cannot verify user is non-root
```

**Cause:** the image declares `USER nonroot` (a name). The kubelet does not read the
image's `/etc/passwd`, so with `runAsNonRoot: true` it cannot prove the user isn't UID 0
and refuses to start the container.

**Fix:** keep `runAsNonRoot: true` and add `runAsUser: 65532` / `runAsGroup: 65532` to all
six workloads. Removing `runAsNonRoot` would also "work", but it disables a guardrail to
make a symptom go away.

**How I found it:** `kubectl get events` showed the message on every pod. The image has no
shell, so I read the UID from the image itself instead of guessing:

```
$ docker image inspect ... --format 'User={{.Config.User}} Entrypoint={{.Config.Entrypoint}}'
User=nonroot Entrypoint=[/eb-debug-app] Cmd=[]
$ docker cp "$cid":/etc/passwd - | tar -xO
nonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin
```

**Side effect worth noting:** the next `up` failed with
`UPGRADE FAILED: cannot patch "migrate" with kind Job ... spec.template: ... field is immutable`.
Job pod templates are immutable. The existing Job had never run
(`{"active":1,"ready":0,...}`, no `succeeded`/`failed`), so I deleted it and let Helm
recreate it from the fixed template. A fresh install (what the harness does) isn't
affected. In production I'd make `migrate` a Helm hook with
`helm.sh/hook-delete-policy: before-hook-creation` so upgrades replace it cleanly.

---

## Defect 3 — the app listens on 8081; the chart assumes 8080

**Symptom:** pods `Running` but `0/1`:

```
$ kubectl -n debug-lab logs backend-548575964-gzwdp
eb-debug-app 2.0.0 starting: mode=api ... listening on :8081 (image default is 8081; set PORT to override)
$ kubectl -n debug-lab describe pod backend-548575964-gzwdp
    Port:           8080/TCP
    Readiness:  http-get http://:8080/healthz ...
  Warning  Unhealthy ... Readiness probe failed: Get "http://10.244.0.17:8080/healthz": dial tcp 10.244.0.17:8080: connect: connection refused
```

**Cause:** `values.yaml` says "Every workload serves plain HTTP on this port"
(`common.port: 8080`), and the containerPort, probes and Service targetPorts all use it —
but nothing told the process to listen there. "Connection refused" = nothing listening on
that port, not a crashed process.

**Fix:** inject `PORT: {{ .Values.common.port }}` into every workload, so the listening
port, probe and Service all come from one value. Changing everything to 8081 would rely on
an image default and still break `backend:8080` that clients use.

**How I found it:** compared the port in the app's startup log with `describe pod`
(Port + Readiness) and the probe event.

---

## Defect 4 — worker needs a writable cache under a read-only root filesystem

**Symptom:**

```
pod/worker-7d8d5bd7c6-vk9mn   0/1   CrashLoopBackOff   5 (36s ago)   3m33s
$ kubectl -n debug-lab logs deploy/worker --previous
FATAL: worker could not initialise its cache: mkdir /var/cache/app: read-only file system — the process needs a writable directory at /var/cache/app (mount a volume there, or set CACHE_DIR)
```

**Cause:** `readOnlyRootFilesystem: true` (correct hardening) but the worker writes to
`/var/cache/app` and no volume was mounted there.

**Fix:** an `emptyDir` mounted at `/var/cache/app`, keeping the root filesystem read-only.
It's a scratch cache with pod lifetime, so no persistence is needed. Turning off
`readOnlyRootFilesystem` would also "work" but weakens every path, not just the one needed.

**How I found it:** `logs --previous` on the crash-looping pod (the current container had
already exited), confirmed with `describe pod` → `Last State: Terminated, Exit Code: 1`.

---

## Defect 5 — metrics requests more CPU than the namespace LimitRange allows

**Symptom:** no new metrics pod at all; the ReplicaSet couldn't create one:

```
$ kubectl -n debug-lab get rs -l app=metrics
metrics-6b94df8c49   1         0         0       6m20s
$ kubectl -n debug-lab describe rs metrics-54fbfd55
  Warning  FailedCreate  replicaset-controller  Error creating: pods "metrics-54fbfd55-s46zv" is forbidden: maximum cpu usage per Container is 1, but limit is 4
```

**Cause:** `values.yaml` gave metrics `requests.cpu: "2"`, `limits.cpu: "4"`. The
environment's LimitRange (`cluster-state/limits.yaml`, not modifiable) caps containers at
1 CPU, so admission rejects the pod before it exists — which is why there are no pod
events, only ReplicaSet events.

**Fix:** `50m` request / `200m` limit, the same profile as the other `api`-mode workloads
running the same binary. The values were an outlier, not a sizing decision backed by
anything I could find.

**How I found it:** `DESIRED 1 / CURRENT 0` on the ReplicaSet pointed at admission, not
scheduling; `describe rs` showed the LimitRange rejection, and
`describe limitrange debug-lab-guardrails` showed the 1-CPU max.

---

## Defect 6 — RoleBinding grants the reporter's Role to the wrong ServiceAccount

**Symptom:**

```
FAIL  ServiceAccount debug-lab/reporter cannot list pods
$ kubectl -n debug-lab get rolebinding reporter-read -o yaml
subjects:
- kind: ServiceAccount
  name: default
$ kubectl -n debug-lab get pod reporter-6d86f74f87-g4bb7 -o jsonpath='{.spec.serviceAccountName}'
reporter
$ kubectl -n debug-lab logs reporter-6d86f74f87-g4bb7
pod list failed: kubernetes API returned HTTP 403: ... User "system:serviceaccount:debug-lab:reporter" cannot list resource "pods" ...
```

**Cause:** the Role (`pods: get, list`) was fine; the binding's subject was `default`, but
the pod runs as `reporter`.

**Fix:** subject name = `{{ .Values.reporter.serviceAccountName }}`, the same value the
Deployment uses, so the two can't drift apart again. I did not add `watch`: the app's
error was a 403 on `list`, and granting extra verbs without evidence is just widening
permissions.

**How I found it:** compared the pod's `serviceAccountName` with the RoleBinding subjects,
and confirmed with `kubectl auth can-i list pods --as=system:serviceaccount:debug-lab:reporter`
(`no` before, `yes` after).

---

## Defect 7 — gateway points at the backend in the wrong namespace

**Symptom:** gateway `Running` but `0/1`, readiness returns 503:

```
Warning  Unhealthy ... Readiness probe failed: HTTP probe failed with statuscode: 503
```

**Cause:** `gateway.env.BACKEND_URL: "http://backend.default.svc:8080"`. There's no backend
in `default`; it lives in the release namespace. The gateway's `/healthz` depends on its
backend check, so it was never Ready.

**Fix:** `BACKEND_URL: "http://backend:8080"` — the in-namespace short name works in
whatever namespace the chart is installed into.

**How I found it:** 503 (process up, reporting itself unhealthy) rather than connection
refused; the gateway's env vs `kubectl get svc` showed the namespace mismatch. Verified
afterwards with a probe pod:

```
PROBE_GATEWAY_BODY={"app":"gateway","backend":"ok","backend_url":"http://backend:8080","pod":"gateway-7cb875975c-shmxq","self":"ok","version":"2.0.0"}
```

The brief says six defects; I fixed seven things. I'd group them however the authors
intended — the list above is what I actually found.

---

## Observations (not chart defects)

- **LimitRange race on first `up`:** `kubectl apply -f cluster-state/` created the namespace
  and LimitRange in one call; the LimitRange failed with `namespaces "debug-lab" not found`.
  Re-applying `cluster-state/` unmodified fixed it. If I hadn't noticed, my cluster would
  have lacked the guardrail the harness applies, and Defect 5 would have been invisible.
- **`verify` in-cluster checks lose output:** `kubectl run -i` printed
  `If you don't see a command prompt...` and dropped the first lines of the probe script.
  Re-running the same checks as a pod and reading `kubectl logs` gave deterministic results:
  `PROBE_BACKEND=ok` and `"backend":"ok"`, while `verify` still reported both as FAIL.
  `PROBE_DNS=fail` comes from busybox `nslookup` returning non-zero on NXDOMAIN for the
  Codespace's extra search domain; `backend` itself resolved.

---

## Not resolved — reporter still can't parse the pod list

After Defect 6 the 403 is gone, but the reporter stays `0/1`:

```
pod list failed: parse pod list: unexpected end of JSON input
GET /healthz -> 503
$ curl -s -i localhost:18080/report      # via port-forward
{"error":"parse pod list: unexpected end of JSON input","status":"unhealthy"}
```

That Go error means it unmarshalled an empty or truncated body. What I ruled out, and how:

| Hypothesis | Test | Result |
|---|---|---|
| RBAC still wrong | `auth can-i get/list` as SA reporter | `yes`/`yes` (watch: `no`, but a missing verb would be a 403, not a parse error) |
| Stale pod from before the RBAC fix | `rollout restart`, read newest pod's logs | same error |
| Response size | isolated namespace `reptest` with only rbac+reporter rendered from this chart (6.8 KB list) | same error |
| Read-only root filesystem | patched to `false` in `reptest` | same error |
| CPU/memory limits | raised to 1 CPU / 512Mi in `reptest` | **inconclusive** — `logs deploy/...` picked the old pod |
| API returns something odd | replayed the app's request (`/api/v1/namespaces/debug-lab/pods?limit=100`) with a real token for SA reporter from a curl pod | `HTTP/2 200`, `application/json`, full 105 KB PodList |
| Hidden configuration | `strings` on the extracted binary | only `APP_MODE` and `CACHE_DIR`; API URL is `https://kubernetes.default.svc` |

One notable difference: the API streams the list **without a `Content-Length`**, while the
403 the reporter parsed correctly was a small response that had one. If the app sizes its
read from `Content-Length`, a streamed response reads as 0 bytes. I have not proven this.

**What I'd do next:**
1. Finish the inconclusive resource test properly (newest pod's logs, not `deploy/...`).
2. Run the real binary against a fake TLS API server (`--network-alias kubernetes.default.svc`,
   own CA mounted as the SA `ca.crt`) that logs request headers and serves the captured
   PodList with and without `Content-Length`. That shows exactly what the app sends and
   which response shape it can parse, and tells me whether the remaining fix lives in the
   chart or is an image bug to report upstream.
