# Cloud Monitoring: Qwik Start || [GSP089](https://www.skills.google/focuses/10599?parent=catalog) ||

> Lab: VM `lamp-1-vm` (e2-medium, Debian 12) + Apache2 + Ops Agent + Uptime + Alert

## Checkpoints

| # | Checkpoint | Script |
|---|------------|--------|
| 1 | Create a Compute Engine instance | `lamp-1-vm` e2-medium + firewall HTTP |
| 2 | Add Apache2 HTTP Server | `apache2 php` (Debian 12) + HTTP **200** |
| 2b | Get a success response over External IP | `curl http://$IP` → 200 |
| 3 | Create an uptime check and alerting policy | **Lamp Uptime Check** + **Inbound Traffic Alert** (threshold 500) |

Task 5–7 (dashboard, logs, start/stop VM) — **không checkpoint**, làm tay.

## Solution [here](https://youtu.be/xVgxKmGz-30)

### Run in Cloud Shell

```
# Optional (else auto from lab metadata)
# export ZONE=<lab-zone>
# export ALERT_EMAIL=your@email.com

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Monitor%20a%20Compute%20Engine%20Instance%20with%20Cloud%20Monitoring/gsp089.sh

sudo chmod +x gsp089.sh

./gsp089.sh
```

Script tự:

1. Firewall HTTP (lab không cho tạo firewall → dùng `default-allow-http` sẵn có) + tạo `lamp-1-vm` (retry zone nếu `ZONE_RESOURCE_POOL_EXHAUSTED`)
2. `apache2 php` + **Ops Agent** (`--also-install`) qua **startup-script** khi tạo VM, chờ HTTP 200; nếu chưa có thì SSH (chờ sshd sẵn sàng) cài lại
3. **Uptime check** `Lamp Uptime Check` — đúng lab: **Protocol HTTP / Resource Type URL / Hostname = External IP / 1 minute** (xóa config cũ nếu sai rồi tạo lại)
4. Email channel (từ `ALERT_EMAIL`/`USER_EMAIL` hoặc prompt) + policy **Inbound Traffic Alert** (`agent.googleapis.com/interface/traffic` > 500, 60s)
5. In status từng checkpoint

**Trước khi run:** vào **Monitoring** 1 lần để tạo metrics scope  
https://console.cloud.google.com/monitoring

**Check my progress:** Create VM → Apache2 → External IP 200 → Uptime + Alert.

### Manual (nếu script fail)

```
export ZONE=<lab-zone>
gcloud compute instances create lamp-1-vm --zone=$ZONE \
  --machine-type=e2-medium --image-family=debian-12 --image-project=debian-cloud \
  --tags=http-server --metadata=enable-oslogin=TRUE

gcloud compute ssh lamp-1-vm --zone=$ZONE
# trên VM:
sudo apt-get update && sudo apt-get install -y apache2 php
sudo systemctl restart apache2
curl -sSO https://dl.google.com/cloudagents/add-google-cloud-ops-agent-repo.sh
sudo bash add-google-cloud-ops-agent-repo.sh --also-install

# Uptime: console Monitoring → Uptime checks → Create
# Title: Lamp Uptime Check | HTTP | URL = External IP | 1 minute

# Alert: Alerting → Create Policy
# metric: Network traffic (agent.googleapis.com/interface/traffic)
# Above threshold 500 | retest 1 min | Name: Inbound Traffic Alert
```

### 🎉 Woohoo! You Did It! 🎉

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
