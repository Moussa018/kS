# hitcounter: deploy, break, observe.  `make help` lists the targets.
# Recipes run in sh (Git Bash on Windows).

NS          := hitcounter
CLUSTER     := lab
V           ?= 1.0
URL         := http://localhost:8080
K           := kubectl -n $(NS)
INGRESS_URL := https://kind.sigs.k8s.io/examples/ingress/deploy-ingress-nginx.yaml
METRICS_URL := https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
FIRST_APP_POD = $$($(K) get pod -l app=app -o jsonpath='{.items[0].metadata.name}')
NEWEST_APP_POD = $$($(K) get pod -l app=app --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')

.RECIPEPREFIX = >
.DEFAULT_GOAL := help
.PHONY: help up down cluster addons image deploy reset test loop status events \
        drill-1 drill-2 drill-3 drill-3-fix drill-4 drill-4-fix drill-5 drill-5-fix \
        drill-6 drill-6-stop drill-7 drill-7-fix rollout-v2 history

help: ## list targets
> @grep -E '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-13s %s\n", $$1, $$2}'

# ---------------------------------------------------------------- lifecycle
up: cluster addons image deploy test ## create everything from zero

cluster: ## create the kind cluster (skipped if it exists)
> kind get clusters | grep -qx $(CLUSTER) || kind create cluster --name $(CLUSTER) --config kind-cluster.yaml

addons: ## install ingress-nginx and metrics-server
> kubectl apply -f $(INGRESS_URL)
> kubectl apply -f $(METRICS_URL)
> kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls \
    || kubectl -n kube-system patch deployment metrics-server --type=json \
       -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
> kubectl -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=180s

image: ## build hitcounter:$(V) and load it into kind (make image V=2.0)
> docker build -t hitcounter:$(V) app/
> kind load docker-image hitcounter:$(V) --name $(CLUSTER)

deploy: ## apply k8s/ and wait for Redis and the app
> kubectl apply -f k8s/
> $(K) rollout status sts/redis --timeout=120s
> $(K) rollout status deploy/app --timeout=120s

reset: ## delete the namespace (and the Redis volume) and redeploy
> kubectl delete namespace $(NS) --ignore-not-found
> $(MAKE) deploy

down: ## delete the cluster
> kind delete cluster --name $(CLUSTER)

# ---------------------------------------------------------------- observe
test: ## one request through the ingress
> curl -s $(URL)/

loop: ## curl forever; run this in a second terminal during drills
> while true; do curl -s -m 2 $(URL)/ || echo "$$(date +%T) request failed"; sleep 0.3; done

status: ## pods, endpoints, HPA
> $(K) get pods -o wide
> $(K) get endpoints app
> $(K) get hpa app

events: ## recent events in the namespace
> $(K) get events --sort-by=.lastTimestamp | tail -25

# ---------------------------------------------------------------- drills
drill-1: ## delete one app pod
> $(K) delete pod $(FIRST_APP_POD) --wait=false
> sleep 3
> $(K) get pods -l app=app -o wide

drill-2: ## delete redis-0; the counter must survive
> @echo "before: $$(curl -s $(URL)/)"
> $(K) delete pod redis-0 --wait=false
> sleep 3
> $(K) get endpoints app
> $(K) wait --for=condition=ready pod/redis-0 --timeout=120s
> sleep 5
> $(K) get endpoints app
> @echo "after:  $$(curl -s $(URL)/)"

drill-3: ## roll out an image that does not exist
> $(K) set image deploy/app app=hitcounter:9.9
> sleep 20
> $(K) get pods -l app=app
> $(K) rollout status deploy/app --timeout=5s || true
> curl -s $(URL)/
> @echo "recover with: make drill-3-fix"

drill-3-fix: ## rollout undo
> $(K) rollout undo deploy/app
> $(K) rollout status deploy/app --timeout=120s

drill-4: ## scale Redis to zero
> $(K) scale sts redis --replicas=0
> sleep 12
> $(K) get endpoints app
> $(K) get pods -l app=app
> curl -s -o /dev/null -w "ingress status: %{http_code}\n" $(URL)/
> @echo "recover with: make drill-4-fix"

drill-4-fix: ## bring Redis back
> $(K) scale sts redis --replicas=1
> $(K) rollout status sts/redis --timeout=120s

drill-5: ## set the memory limit to 16Mi
> $(K) set resources deploy/app -c app --requests=memory=16Mi --limits=memory=16Mi
> sleep 40
> $(K) get pods -l app=app
> $(K) get pod $(NEWEST_APP_POD) -o jsonpath='{.status.containerStatuses[0].lastState.terminated}{"\n"}'
> @echo "full view: kubectl -n $(NS) describe pod <newest pod>   recover: make drill-5-fix"

drill-5-fix: ## restore the manifest's resources
> kubectl apply -f k8s/30-app.yaml
> $(K) rollout status deploy/app --timeout=120s

drill-6: ## start CPU load from inside the cluster; watch: kubectl -n hitcounter get hpa -w
> $(K) run load --image=busybox:1.36 --restart=Never -- \
    sh -c 'for i in $$(seq 1 10); do (while true; do wget -q -O /dev/null http://app/burn; done) & done; wait'
> @echo "load running. watch: kubectl -n $(NS) get hpa -w   stop: make drill-6-stop"

drill-6-stop: ## stop the load; scale-down follows after about 5 minutes
> $(K) delete pod load --ignore-not-found --now

drill-7: ## drain a worker (default: the one without redis-0; override with NODE=...)
> @REDIS_NODE=$$($(K) get pod redis-0 -o jsonpath='{.spec.nodeName}'); \
  TARGET=$${NODE:-$$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | grep -vx "$$REDIS_NODE" | head -1)}; \
  echo "redis-0 is on $$REDIS_NODE, draining $$TARGET"; \
  $(K) get pods -o wide; \
  kubectl drain $$TARGET --ignore-daemonsets --delete-emptydir-data --timeout=180s; \
  $(K) get pods -o wide

drill-7-fix: ## uncordon every node
> kubectl get nodes -o name | xargs kubectl uncordon

# ---------------------------------------------------------------- rollout
rollout-v2: ## build 2.0, update the ConfigMap, roll out (run `make loop` alongside)
> $(MAKE) image V=2.0
> $(K) patch configmap app-config -p '{"data":{"APP_VERSION":"2.0"}}'
> $(K) annotate deploy/app kubernetes.io/change-cause="hitcounter:2.0" --overwrite
> $(K) set image deploy/app app=hitcounter:2.0
> $(K) rollout status deploy/app --timeout=180s

history: ## rollout history
> $(K) rollout history deploy/app
