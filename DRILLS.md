# Failure drills

Each entry: what I did, what I expected, what happened, the commands that showed it, and the fix.
"Expected" is written before running the drill. "What happened" is filled in from real output: paste it, don't paraphrase it.

Keep `make loop` running in a second terminal for every drill, so you see what a user would see.

---

## 1. Kill an app pod

**Did:** `make drill-1` (`kubectl delete pod <app-pod>`)

**Expected:** The ReplicaSet notices it has 1 of 2 pods and creates a replacement. The Service only routes to Ready pods, so the surviving replica serves everything. `make loop` shows no failures (a single error is possible if a request was in flight on the dying pod).

**What happened:**
```
<paste: make loop output around the deletion, kubectl get pods showing the new pod>
```

**Commands:** `kubectl -n hitcounter get pods -o wide -w`, `kubectl -n hitcounter get events --sort-by=.lastTimestamp`

**Fix:** None needed. Kubernetes self-heals.

---

## 2. Kill Redis

**Did:** `make drill-2` (`kubectl delete pod redis-0`)

**Expected:** The StatefulSet recreates `redis-0` with the same name and reattaches the same PVC (`data-redis-0`), so the AOF file is still there and `hits` continues from its old value. While Redis is down, `/ready` fails on every app pod, they leave the endpoints list, and the Ingress answers 503. `/healthz` keeps passing, so **no app pod restarts**.

**What happened:**
```
<paste: before/after counter, kubectl get endpoints app during the gap>
```

**Commands:** `kubectl -n hitcounter get endpoints app -w`, `kubectl -n hitcounter get pvc`, `kubectl -n hitcounter describe pod <app-pod>` (readiness probe failures in Events)

**Fix:** None needed. Recovery is automatic.

---

## 3. Bad image rollout

**Did:** `make drill-3` (`kubectl set image deploy/app app=hitcounter:9.9`)

**Expected:** With `maxSurge: 1, maxUnavailable: 0`, Kubernetes starts one new pod and doesn't touch the old ones until it is Ready. It never becomes Ready: `ErrImagePull`, then `ImagePullBackOff` (the image doesn't exist locally, and `IfNotPresent` makes it try a registry). The old pods keep serving and the rollout stalls without ever finishing.

**What happened:**
```
<paste: kubectl get pods, the Events section of describe on the new pod>
```

**Commands:** `kubectl -n hitcounter rollout status deploy/app`, `kubectl -n hitcounter describe pod <new-pod>`

**Fix:** `make drill-3-fix` → `kubectl rollout undo deploy/app`

---

## 4. Redis gone for good (scale to 0)

**Did:** `make drill-4` (`kubectl scale sts redis --replicas=0`)

**Expected:** Every app pod fails readiness, so `kubectl get endpoints app` shows nothing and the Ingress returns **503**. The restart count stays at 0, because liveness checks `/healthz`, which doesn't touch Redis.

**Why that's correct:** liveness answers "is this process broken and needs a restart?", while readiness answers "should this pod get traffic right now?". Restarting the app wouldn't bring Redis back. If liveness depended on Redis, a database outage would turn into a restart storm across every app pod.

**What happened:**
```
<paste: empty endpoints, 503 status, RESTARTS column at 0>
```

**Commands:** `kubectl -n hitcounter get endpoints app`, `kubectl -n hitcounter get pods` (RESTARTS), `curl -i localhost:8080/`

**Fix:** `make drill-4-fix` → `kubectl scale sts redis --replicas=1`

---

## 5. Out of memory

**Did:** `make drill-5` (memory request and limit set to `16Mi`; the request must be lowered too, because a request can't exceed its limit)

**Expected:** The new pod's container exceeds 16Mi while gunicorn starts, and the kernel kills it: `OOMKilled`, exit code **137** (128 + SIGKILL 9). It restarts, gets killed again, and lands in `CrashLoopBackOff`. As in drill 3, the rollout strategy keeps the old pods serving, so users see nothing.

**What happened:**
```
<paste: kubectl describe pod → Last State: Terminated, Reason: OOMKilled, Exit Code: 137>
```

**Commands:** `kubectl -n hitcounter describe pod <new-pod>`, `kubectl -n hitcounter logs <new-pod> --previous` (usually empty: the process is killed with no chance to log)

**Fix:** `make drill-5-fix` (re-apply `k8s/30-app.yaml`)

---

## 6. Load → autoscaling

**Did:** `make drill-6` (a busybox pod runs 10 parallel `wget` loops against `/burn`), watched `kubectl -n hitcounter get hpa -w`, then `make drill-6-stop`

**Expected:** CPU utilization is measured against the **request** (100m), so it can go well past 100%, up to 250% at the limit. The HPA targets 50%, scales up to 6 within a minute or two, and new pods get placed on both workers. After the load stops, scale-down waits for the default 5-minute stabilization window, then drops back to 2.

**What happened:**
```
<paste: kubectl get hpa -w output, peak replica count, time until scale-down>
```

**Commands:** `kubectl -n hitcounter get hpa -w`, `kubectl top pods -n hitcounter`, `kubectl -n hitcounter describe hpa app` (scaling events)

**Fix:** None needed. Note: if TARGETS shows `<unknown>`, metrics-server isn't ready (check the `--kubelet-insecure-tls` patch).

---

## 7. Drain a worker

**Did:** `make drill-7` (drains the worker that does **not** host `redis-0`), then `make drill-7-fix`

**Expected:** The node is cordoned, then its pods are evicted. The PDB (`minAvailable: 1`) means the eviction API refuses to evict an app pod if that would leave fewer than 1 Ready. Evicted pods get recreated on the other worker.

**Try the harder version too:** `make drill-7 NODE=<node running redis-0>`. kind's `standard` StorageClass uses local-path volumes, which are tied to one node. When `redis-0` is evicted, its replacement stays `Pending` (volume node affinity conflict), so the app goes unready. The PDB then blocks evicting the last app pod, and the drain hangs until `--timeout`. The PDB is protecting availability that no longer exists. On a cloud cluster, network-attached volumes would follow the pod.

**What happened:**
```
<paste: drain output, get pods -o wide before/after>
```

**Commands:** `kubectl get nodes`, `kubectl -n hitcounter get pods -o wide`, `kubectl -n hitcounter get pdb app`, `kubectl -n hitcounter describe pod redis-0`

**Fix:** `make drill-7-fix` (`kubectl uncordon`)

---

## Bonus: deliberate rolling update to 2.0

**Did:** `make rollout-v2` with `make loop` running, then `make history`

**Expected:** The loop output shows `version=1.0` and `version=2.0` mixed for a few seconds, then only 2.0. There are no failed requests, because each new pod must pass readiness before an old one is removed. Changing the ConfigMap on its own doesn't restart anything: env vars are read once, at container start.

**What happened:**
```
<paste: loop output during the switch, rollout history>
```
