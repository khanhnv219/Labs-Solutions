# Rate Limiting with Cloud Armor || [GSP975](https://www.skills.google/focuses/21571?parent=catalog) ||

> Lab tested **2026-10-28** — 5 checkpoint × 20đ.

## Checkpoints

| # | Checkpoint | Script |
|---|------------|--------|
| 1 | Configure HTTP and health check firewall rules | `default-allow-http` + `default-allow-health-check` |
| 2 | Configure instance templates and create instance groups | `{region}-template` / `{region}-mig` ×2 |
| 3 | Configure the HTTP Load Balancer | `http-backend` + `http-lb` IPv4/IPv6 |
| 4 | Test the HTTP Load Balancer | `siege-vm` + cài `siege` |
| 5 | Create Cloud Armor Rate Limiting Policy | `rate-limit-siege` (50/120s, deny-429) attach backend |

## Solution [here](https://youtu.be/B1Qcze6PBg8)

### Run in Cloud Shell

```
# Optional: set regions from lab panel (else auto us-central1 + us-east1)
# export REGION_1=<region-backend1>
# export REGION_2=<region-backend2>
# export ZONE=<zone-for-siege>

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Rate%20Limiting%20with%20Cloud%20Armor/gsp975.sh

sudo chmod +x gsp975.sh

./gsp975.sh
```

Script tự:

1. Firewall HTTP + health-check (130.211.0.0/22, 35.191.0.0/16)
2. 2 instance template (`startup-script-url=gs://spls/gsp975/startup.sh`) + 2 regional MIG + autoscaling + named port
3. Global external ALB: `http-backend` (RATE 50 / UTIL 80) + `http-lb` IPv4+IPv6
4. `siege-vm` + cài siege (bấm Check **Test**)
5. Policy **`rate-limit-siege`**: rule 100 `rate-based-ban`, 50 req / 120s, ban 300s, **deny-429**, key **ip** → attach `http-backend`

Check my progress theo thứ tự **1 → 5**. Script in status cuối.

### Rate limit policy (lab text)

```
gcloud compute security-policies create rate-limit-siege \
    --description "policy for rate limiting"

gcloud beta compute security-policies rules create 100 \
    --security-policy=rate-limit-siege \
    --expression="true" \
    --action=rate-based-ban \
    --rate-limit-threshold-count=50 \
    --rate-limit-threshold-interval-sec=120 \
    --ban-duration-sec=300 \
    --conform-action=allow \
    --exceed-action=deny-429 \
    --enforce-on-key-configs=ip

gcloud compute backend-services update http-backend \
    --security-policy rate-limit-siege --global
```

### Task 6 (verify — grader không checkpoint riêng)

```
# Trên siege-vm:
export LB_IP=<LB_IPv4>
curl http://$LB_IP          # mong đợi 200
siege -c 250 http://$LB_IP  # sẽ bị ban sau ~50 req / 120s
```

Logs: Cloud Armor policies → `rate-limit-siege` → Logs → resource `http-lb-forwarding-rule`.

# 🎉 Woohoo! You Did It! 🎉

### 💬 Stay Connected with Our Community!

💚 [WhatsApp Community](https://chat.whatsapp.com/ECJ9h8GA3CA1ksaI9m5NrX)  📢 [Telegram Channel](https://t.me/cloudwalabanda)
👥 [Discussion Group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
