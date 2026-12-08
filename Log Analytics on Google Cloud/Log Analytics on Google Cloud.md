# Log Analytics on Google Cloud || [GSP1088](https://www.skills.google/focuses/49749?parent=catalog) ||

> Lab tested **2026-08-06** — GKE `day2-ops` + Online Boutique + log bucket/sink + Observability Analytics

## Checkpoints

| # | Checkpoint | Pts | Script |
|---|------------|-----|--------|
| 1 | Deploy application | — | clone microservices-demo → apply → pods Running → HTTP 200 |
| 2 | Create a Log bucket | — | bucket **`day2ops-log`** (global) + analytics + BQ **`day2ops_log`** |
| 3 | Create the log sink | — | sink **`day2ops-sink`** → `day2ops-log`, filter `k8s_container` |

Task 4 (SQL trong Log Analytics / BigQuery) — **không có checkpoint**, chạy tay trong console:

```sql
-- View: `PROJECT_ID.global.day2ops-log._AllLogs`
SELECT hour, MIN(took_ms) AS min, MAX(took_ms) AS max, AVG(took_ms) AS avg
FROM (
  SELECT FORMAT_TIMESTAMP("%H", timestamp) AS hour,
         CAST(JSON_VALUE(json_payload, '$."http.resp.took_ms"') AS INT64) AS took_ms
  FROM `PROJECT_ID.global.day2ops-log._AllLogs`
  WHERE timestamp > TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 24 HOUR)
    AND json_payload IS NOT NULL
    AND SEARCH(labels, "frontend")
    AND JSON_VALUE(json_payload.message) = "request complete"
) GROUP BY 1 ORDER BY 1;
```

## Solution [here](https://youtu.be/l7UOU56TWzk)

### Run in Cloud Shell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Log%20Analytics%20on%20Google%20Cloud/gsp1088.sh

sudo chmod +x gsp1088.sh

./gsp1088.sh
```

Script tự:

1. `get-credentials day2-ops` (auto zone/region từ cluster)
2. Clone + `kubectl apply` Online Boutique → **chờ toàn bộ pods Running** + IP + **HTTP 200**
3. Tạo bucket **`day2ops-log`** → `--enable-analytics` → link dataset **`day2ops_log`**
4. Sink **`day2ops-sink`** → bucket, filter `resource.type="k8s_container"`, IAM `bucketWriter`
5. In status 3 checkpoint + view name cho Task 4

**Check my progress:** Deploy → Create Log bucket → Create log sink.

### Manual (nếu script fail)

```
# Task 1
gcloud container clusters get-credentials day2-ops --region <REGION>
kubectl get nodes

# Task 2
git clone https://github.com/GoogleCloudPlatform/microservices-demo.git
cd microservices-demo
kubectl apply -f release/kubernetes-manifests.yaml
kubectl get pods   # chờ all Running
export EXTERNAL_IP=$(kubectl get service frontend-external -o jsonpath="{.status.loadBalancer.ingress[0].ip}")
curl -o /dev/null -s -w "%{http_code}\n" http://${EXTERNAL_IP}   # 200

# Task 3 — bucket
gcloud logging buckets create day2ops-log --location=global
gcloud logging buckets update day2ops-log --location=global --enable-analytics
gcloud logging buckets update day2ops-log --location=global --link-bigquery-dataset=day2ops_log

# Task 3 — sink
gcloud logging sinks create day2ops-sink \
  logging.googleapis.com/projects/$DEVSHELL_PROJECT_ID/locations/global/buckets/day2ops-log \
  --log-filter='resource.type="k8s_container"' \
  --include-children
```

### 🎉 Congratulations for completing the Lab!

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
