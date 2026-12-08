# Deploy Applications with GKE Autopilot || [GSP957](https://www.skills.google/focuses/20936?parent=catalog) ||

> Lab 2026-12-05: **Cloud Shell** + pre-provisioned `dev-cluster` + **Cloud Build → Artifact Registry** + `kubectl`  
> Region theo lab (vd `us-east4`), bucket **`${PROJECT_ID}-assets`**, REPO **`${REGION}-docker.pkg.dev/${PROJECT_ID}/voting-app`**.

## Checkpoints

| # | Checkpoint | Pts | |
|---|------------|-----|-|
| 1 | Deploy the voting application | 40 | build + apply, pods Running |
| 2 | Test the voting application | 30 | vote + `/results` success:true |
| 3 | Delete the application from the cluster | 30 | `kubectl delete -f kubernetes/` |

## Solution [here](https://youtu.be/fMmKo5VRwpM)

### Run in Cloud Shell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20Applications%20with%20GKE%20Autopilot/gsp957.sh

sudo chmod +x gsp957.sh

./gsp957.sh
```

Script tự:

1. **REGION** = location của `dev-cluster` (vd `us-east4`) — không dùng metadata mặc định
2. Bucket **`${PROJECT_ID}-assets`** (hoặc list bucket) → `voting-demo.tar.gz` → `~/voting-demo`
3. `gcloud container clusters get-credentials dev-cluster --region $REGION`
4. `REPO=${REGION}-docker.pkg.dev/${PROJECT_ID}/voting-app`  
   `gcloud builds submit` `web:v1` + `vote:v1`
5. sed image → `kubectl apply -f kubernetes/` + rollout (2–4 phút)
6. Chờ IP `web-external` + HTTP 200 → **POST vote** → `/results` (`success: true`)
7. Hỏi Y/n → `kubectl delete -f kubernetes/` (CP3)

**Check my progress:** Deploy → Test → Delete.

### Manual theo lab (nếu script fail)

```
# Task 1
mkdir -p ~/voting-demo
gcloud storage cp gs://${PROJECT_ID}-assets/voting-demo.tar.gz ~/voting-demo/
tar -xzf ~/voting-demo/voting-demo.tar.gz -C ~/voting-demo
cd ~/voting-demo/v2

# Task 2 (region = lab region, vd us-east4)
gcloud config set compute/region us-east4
gcloud container clusters get-credentials dev-cluster --region us-east4
kubectl get namespaces

# Task 3
export REPO=us-east4-docker.pkg.dev/${PROJECT_ID}/voting-app
gcloud builds submit src/web --tag="${REPO}/web:v1"
gcloud builds submit src/vote --tag="${REPO}/vote:v1"
sed -i "s|gcr.io/voting-app/web|${REPO}/web:v1|g" kubernetes/web.yaml
sed -i "s|gcr.io/voting-app/vote|${REPO}/vote:v1|g" kubernetes/vote.yaml
kubectl apply -f kubernetes/
kubectl rollout status deployment/database --timeout=5m
kubectl rollout status deployment/vote --timeout=5m
kubectl rollout status deployment/web --timeout=5m
kubectl get pods

# Task 4
EXTERNAL_IP=$(kubectl get svc web-external -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "http://${EXTERNAL_IP}"
# browser: click Tabs/Spaces
curl -s "http://${EXTERNAL_IP}/results"
# mong đợi: {"results":{"a":0,"b":1},"success":true}

# Task 5
kubectl delete -f kubernetes/
```

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
