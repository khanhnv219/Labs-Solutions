# Deploy Applications with GKE Autopilot || [GSP957](https://www.skills.google/focuses/20936?parent=catalog) ||

> Lab tested **2026-12-05**: **Cloud Shell** + pre-provisioned `dev-cluster` + **Cloud Build → Artifact Registry** + `kubectl`  
> (không còn Cloud Code / clone git / `skaffold` như bản cũ).

## Checkpoints

| # | Checkpoint | Pts | Script step |
|---|------------|-----|-------------|
| 1 | Deploy the voting application | 40 | download GCS → build → apply |
| 2 | Test the voting application | 30 | LB IP → POST vote → `/results` |
| 3 | Delete the application from the cluster | 30 | `kubectl delete -f kubernetes/` |

## Solution [here](https://youtu.be/fMmKo5VRwpM)

### Run in Cloud Shell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20Applications%20with%20GKE%20Autopilot/gsp957.sh

sudo chmod +x gsp957.sh

./gsp957.sh
```

Script tự:

1. Tìm bucket chứa `voting-demo.tar.gz` → extract `~/voting-demo`
2. `gcloud container clusters get-credentials dev-cluster --region $REGION`
3. `gcloud builds submit` `web` + `vote` → `${REGION}-docker.pkg.dev/$PROJECT_ID/voting-app`
4. Patch manifest image → `kubectl apply -f kubernetes/` + chờ rollout
5. Chờ IP `web-external`, **POST vote**, in `/results` (`success: true`)
6. Hỏi **Y/n** để `kubectl delete -f kubernetes/` (checkpoint 3)

**Thứ tự Check my progress:** Deploy → Test → (sau khi script delete) Delete.

### Manual (nếu script fail)

```
# 1) Assets bucket (xem lab panel hoặc)
gcloud storage buckets list
gcloud storage cp gs://ASSETS_BUCKET/voting-demo.tar.gz ~/voting-demo/
tar -xzf ~/voting-demo/voting-demo.tar.gz -C ~/voting-demo
cd ~/voting-demo/v2

# 2) Cluster
gcloud config set compute/region REGION
gcloud container clusters get-credentials dev-cluster --region REGION

# 3) Build + deploy
export REPO=REGION-docker.pkg.dev/PROJECT_ID/voting-app
gcloud builds submit src/web --tag="${REPO}/web:v1"
gcloud builds submit src/vote --tag="${REPO}/vote:v1"
sed -i "s|gcr.io/voting-app/web|${REPO}/web:v1|g" kubernetes/web.yaml
sed -i "s|gcr.io/voting-app/vote|${REPO}/vote:v1|g" kubernetes/vote.yaml
kubectl apply -f kubernetes/
kubectl rollout status deployment/web --timeout=5m

# 4) Test
EXTERNAL_IP=$(kubectl get svc web-external -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
curl -X POST "http://${EXTERNAL_IP}/" -d "vote=b"
curl "http://${EXTERNAL_IP}/results"

# 5) Delete
kubectl delete -f kubernetes/
```

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
