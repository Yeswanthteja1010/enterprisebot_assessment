# Findings — Part 4 debug lab

Session recording: `lab/part4-session.log`. I numbered the defects in the order I hit them.
Most were hidden behind the previous one, so fixing one usually exposed the next. Each fix
has its own commit.

Where I ended up: `verify` shows 7/11. Backend and gateway do work. I checked them with my own
probe pod (see "Other things I noticed"), but `verify`'s probe still reports them as failing.
I didn't get the reporter working. What I tried is at the bottom.

---

## Defect 1 — migrate Job had `restartPolicy: Always`

**Symptom:** the chart wouldn't even install.

```
$ ./scenario.sh up
Error: 1 error occurred:
        * Job.batch "migrate" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"
```

**Cause:** `migrate-job.yaml` had `restartPolicy: Always`. Jobs need their pods to be able to
finish, so only `Never` or `OnFailure` are allowed. The message says "Required value", which
threw me for a second: the field was there, it just had the one value Jobs reject.

**Fix:** changed it to `Never`. I picked `Never` over `OnFailure` because every retry gets a
new pod, so the logs from failed attempts stick around. With `OnFailure` the container
restarts in the same pod, and the earlier attempts are harder to look at. `backoffLimit: 2`
still caps the retries.

**How I found it:** the helm error named the field, so I opened the template and also
rendered it with `helm template -s templates/migrate-job.yaml` to check what was actually
sent.

---

## Defect 2 — `runAsNonRoot: true`, but the image user is a name, not a UID

**Symptom:** once the chart installed, every pod (and the Job) was stuck:

```
pod/backend-794fdd8bbd-k9l42   0/1   CreateContainerConfigError   0   14m
...
Warning  Failed  pod/backend-794fdd8bbd-k9l42  Error: container has runAsNonRoot and image has non-numeric user (nonroot), cannot verify user is non-root
```

**Cause:** the image sets `USER nonroot`. The kubelet doesn't look inside the image's
`/etc/passwd`, so it can't tell whether `nonroot` is UID 0, and with `runAsNonRoot: true` it
refuses to start the container.

**Fix:** kept `runAsNonRoot: true` and added `runAsUser: 65532` and `runAsGroup: 65532` to all
six workloads. Deleting `runAsNonRoot` would also have made the error go away, but that's
switching off a security check to hide a symptom.

**How I found it:** the events showed the same message on every pod. The image has no shell,
so instead of guessing the UID I pulled it out of the image:

```
$ docker image inspect ... --format 'User={{.Config.User}} Entrypoint={{.Config.Entrypoint}}'
User=nonroot Entrypoint=[/eb-debug-app] Cmd=[]
$ docker cp "$cid":/etc/passwd - | tar -xO
nonroot:x:65532:65532:nonroot:/home/nonroot:/sbin/nologin
```

**Side effect:** the next `up` failed with
`UPGRADE FAILED: cannot patch "migrate" with kind Job ... spec.template: ... field is immutable`.
You can't change a Job's pod template after it exists. I checked that the Job had never
actually run (`{"active":1,"ready":0,...}`, no `succeeded` or `failed`), then deleted it so
Helm would recreate it with the fixed spec. A fresh install, which is what the grader does,
never hits this. For a real chart I'd turn `migrate` into a Helm hook with
`helm.sh/hook-delete-policy: before-hook-creation` so upgrades just replace it.

---

## Defect 3 — app listens on 8081, chart expects 8080

**Symptom:** pods `Running` but never Ready:

```
$ kubectl -n debug-lab logs backend-548575964-gzwdp
eb-debug-app 2.0.0 starting: mode=api ... listening on :8081 (image default is 8081; set PORT to override)
$ kubectl -n debug-lab describe pod backend-548575964-gzwdp
    Port:           8080/TCP
    Readiness:  http-get http://:8080/healthz ...
  Warning  Unhealthy ... Readiness probe failed: Get "http://10.244.0.17:8080/healthz": dial tcp 10.244.0.17:8080: connect: connection refused
```

**Cause:** `values.yaml` even says "Every workload serves plain HTTP on this port"
(`common.port: 8080`), and the containerPort, probes and Services all use it. But nothing
tells the process to listen on it. "Connection refused" meant the process was fine, just on
another port.

**Fix:** added `PORT: {{ .Values.common.port }}` to every workload, so the port the app
listens on, the probe and the Service all come from one value. I didn't switch everything to
8081: that relies on an image default, and clients call `backend:8080` anyway.

**How I found it:** put the port from the startup log next to the port and readiness probe in
`describe pod`.

---

## Defect 4 — worker can't write its cache (read-only root filesystem)

**Symptom:**

```
pod/worker-7d8d5bd7c6-vk9mn   0/1   CrashLoopBackOff   5 (36s ago)   3m33s
$ kubectl -n debug-lab logs deploy/worker --previous
FATAL: worker could not initialise its cache: mkdir /var/cache/app: read-only file system — the process needs a writable directory at /var/cache/app (mount a volume there, or set CACHE_DIR)
```

**Cause:** `readOnlyRootFilesystem: true` is good hardening, but the worker needs to write to
`/var/cache/app` and nothing was mounted there.

**Fix:** mounted an `emptyDir` at `/var/cache/app` and kept the root filesystem read-only.
It's a scratch cache that only needs to live as long as the pod. Turning off
`readOnlyRootFilesystem` would have opened up the whole filesystem to fix one directory.

**How I found it:** `logs --previous`, because the current container had already died. Then
`describe pod` showed `Last State: Terminated, Exit Code: 1`.

---

## Defect 5 — metrics asks for more CPU than the LimitRange allows

**Symptom:** no new metrics pod at all, only ReplicaSet errors:

```
$ kubectl -n debug-lab get rs -l app=metrics
metrics-6b94df8c49   1         0         0       6m20s
$ kubectl -n debug-lab describe rs metrics-54fbfd55
  Warning  FailedCreate  replicaset-controller  Error creating: pods "metrics-54fbfd55-s46zv" is forbidden: maximum cpu usage per Container is 1, but limit is 4
```

**Cause:** metrics had `requests.cpu: "2"` and `limits.cpu: "4"`. The namespace LimitRange
(`cluster-state/limits.yaml`, which I'm not allowed to touch) caps containers at 1 CPU. So the
pod is rejected before it exists. That's why the pods had no events and the only errors were
on the ReplicaSet.

**Fix:** `50m` request and `200m` limit, the same as the other `api`-mode workloads (same
binary). The 2/4 values were the odd ones out, and nothing I found justified them.

**How I found it:** `DESIRED 1 / CURRENT 0` told me the pod was being refused at creation, not
failing to schedule. `describe rs` showed the reason, and
`describe limitrange debug-lab-guardrails` showed the 1-CPU max.

---

## Defect 6 — RoleBinding points at the wrong ServiceAccount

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

**Cause:** the Role itself (`pods: get, list`) was fine. The binding just gave it to
`default`, while the pod runs as `reporter`.

**Fix:** set the subject name to `{{ .Values.reporter.serviceAccountName }}`, the same value
the Deployment uses, so the two can't drift apart. I didn't add `watch`. The app's error was a
403 on `list`, and adding verbs "just in case" is how permissions creep.

**How I found it:** compared the pod's `serviceAccountName` with the binding's subjects, then
`kubectl auth can-i list pods --as=system:serviceaccount:debug-lab:reporter` said `no` before
the fix and `yes` after.

---

## Defect 7 — gateway looks for the backend in the `default` namespace

**Symptom:** gateway `Running` but not Ready, readiness returning 503:

```
Warning  Unhealthy ... Readiness probe failed: HTTP probe failed with statuscode: 503
```

**Cause:** `BACKEND_URL: "http://backend.default.svc:8080"`. There's no backend in `default`;
it's in the release namespace. The gateway's `/healthz` depends on reaching its backend, so it
never went Ready.

**Fix:** `BACKEND_URL: "http://backend:8080"`. The short name resolves in whatever namespace
the chart is installed into.

**How I found it:** a 503 (the process is up but reporting itself unhealthy) instead of
connection refused pointed at a dependency. The env var plus `kubectl get svc` showed the
namespace mismatch. Confirmed afterwards from a probe pod:

```
PROBE_GATEWAY_BODY={"app":"gateway","backend":"ok","backend_url":"http://backend:8080","pod":"gateway-7cb875975c-shmxq","self":"ok","version":"2.0.0"}
```

The brief says six defects and I changed seven things. I'm not sure how the authors grouped
them; this is just what I found.

---

## Other things I noticed (not chart bugs)

- **LimitRange race on the first `up`.** `kubectl apply -f cluster-state/` created the
  namespace and the LimitRange in one go, and the LimitRange failed with
  `namespaces "debug-lab" not found`. Applying `cluster-state/` again (unchanged) fixed it. If
  I'd missed that, my cluster wouldn't have had the guardrail, and I'd never have seen
  Defect 5.
- **`verify`'s in-cluster probe drops output.** `kubectl run -i` printed
  `If you don't see a command prompt...` and lost the first lines of the probe. When I ran the
  same checks as a normal pod and read `kubectl logs`, I got `PROBE_BACKEND=ok` and
  `"backend":"ok"`, while `verify` still said FAIL for both. `PROBE_DNS=fail` is busybox
  `nslookup` exiting non-zero because of an extra search domain in the Codespace; `backend`
  itself resolved fine.

---

## Not fixed — the reporter still can't parse the pod list

After fixing the RBAC the 403 went away, but the reporter stayed `0/1`:

```
pod list failed: parse pod list: unexpected end of JSON input
GET /healthz -> 503
$ curl -s -i localhost:18080/report      # via port-forward
{"error":"parse pod list: unexpected end of JSON input","status":"unhealthy"}
```

In Go that error means it tried to parse an empty or cut-off body. Here's what I ruled out:

| Idea | What I did | Result |
|---|---|---|
| RBAC still wrong | `auth can-i get/list` as SA reporter | `yes`/`yes`. `watch` is `no`, but a missing verb would give a 403, not a parse error. |
| Old pod from before the RBAC fix | `rollout restart`, read the newest pod's logs | same error |
| Too many pods / response too big | ran just rbac+reporter from this chart in a scratch namespace `reptest` (6.8 KB list) | same error |
| Read-only root filesystem | set it to `false` in `reptest` | same error |
| CPU/memory limits | raised to 1 CPU / 512Mi in `reptest` | not conclusive: `logs deploy/...` showed me the old pod |
| API sending something odd | ran the app's exact request (`/api/v1/namespaces/debug-lab/pods?limit=100`) with a real token for SA reporter from a curl pod | `HTTP/2 200`, `application/json`, full 105 KB PodList |
| Some hidden setting | `strings` on the binary I copied out of the image | only `APP_MODE` and `CACHE_DIR`; API URL is `https://kubernetes.default.svc` |

The one difference I noticed: the API sends the list without a `Content-Length` header (it's
streamed), while the 403 it parsed fine was small and had one. If the app sizes its read from
`Content-Length`, a streamed response would read as 0 bytes. That's a guess I haven't proven.

**What I'd try next:**
1. Redo the resource test properly, reading the newest pod's logs.
2. Run the binary against a small fake API server (TLS, `--network-alias kubernetes.default.svc`,
   my own CA mounted as the SA `ca.crt`) that logs the request headers and serves the same
   PodList with and without `Content-Length`. That would show what the app actually sends and
   what it can parse, and whether the fix belongs in the chart or is a bug in the image.
