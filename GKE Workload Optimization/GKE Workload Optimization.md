# GKE Workload Optimization || [GSP769](https://www.skills.google/focuses/15706?parent=catalog) ||

> Lab: GKE `test-cluster` (3 nodes, `--enable-ip-alias`) + gb-frontend + container-native Ingress + Locust + probes + PDB

## Tasks

| # | Task | Script / Manual |
|---|------|-----------------|
| Setup | Cluster + single Pod `gb-frontend` | auto |
| 1 | Container-native load balancing through Ingress | auto — **Check my progress** |
| 2 | Load testing (Locust) | auto build/deploy; **stress chạy tay** trong UI Locust |
| 3 | Readiness + liveness probes | auto demo pods |
| 4 | Pod Disruption Budget + Deployment 5 replicas | auto |

## Solution [here](https://youtu.be/GQwdfE9AZeU)

### Run in Cloud Shell

```
export ZONE=<lab-zone>

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/GKE%20Workload%20Optimization/gsp769.sh

sudo chmod +x gsp769.sh

./gsp769.sh
```

Script tự:

1. Tạo `test-cluster` (idempotent) + `get-credentials`
2. Pod `gb-frontend` (cpu 100m / mem 256Mi) → chờ Ready
3. Service NEG annotation + Ingress → chờ IP + backend HEALTHY → **CP Task 1**
4. `gs://spls/gsp769` locust image + deploy (Task 2 setup)
5. Demo liveness (`/tmp/alive`) + readiness (`/tmp/healthz`)
6. Xoá pod → Deployment 5 replicas → `poddisruptionbudget gb-pdb --min-available 4`

**Load test (Task 2):** mở IP của service `locust-main` → Users **200**, Hatch **20** → Start swarming → xem CPU/Memory trong GKE Workloads.

### Manual ingress (nếu script fail Task 1)

```
gcloud container clusters create test-cluster --num-nodes=3 --enable-ip-alias --zone=$ZONE
kubectl apply -f gb_frontend_pod.yaml
kubectl apply -f gb_frontend_cluster_ip.yaml   # annotation cloud.google.com/neg
kubectl apply -f gb_frontend_ingress.yaml
kubectl get ingress -w
```

### PDB (Task 4)

```
kubectl delete pod gb-frontend
kubectl apply -f gb_frontend_deployment.yaml   # replicas: 5
kubectl create poddisruptionbudget gb-pdb --selector run=gb-frontend --min-available 4
```

### 🎉 Congratulations for completing the Lab!

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
