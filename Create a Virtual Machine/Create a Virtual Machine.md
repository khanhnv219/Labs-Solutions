# Create a Virtual Machine || [GSP001](https://www.skills.google/focuses/3563?parent=catalog) ||

> Lab: 2 VMs `gcelab` + `gcelab2` (e2-medium) + NGINX

## Checkpoints

| # | Checkpoint | Script |
|---|------------|--------|
| 1 | Create VM with Cloud console (`gcelab`) | auto — e2-medium, Debian 12, 10GB, tag `http-server` |
| 2 | Install NGINX (`gcelab`) | `apt-get install nginx` + local 200 |
| 3 | Create a new instance with gcloud (`gcelab2`) | `gcloud compute instances create` |

## 🔑 Solution [here](https://youtu.be/VVCadu58wxk)

### ⚙️ Execute in Cloud Shell

```
# Optional: export ZONE=<lab-zone>   (else auto from metadata)

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Create%20a%20Virtual%20Machine/gsp001.sh

sudo chmod +x gsp001.sh

./gsp001.sh
```

Script tự:

1. Tạo **`gcelab`** (idempotent, retry zone nếu `ZONE_RESOURCE_POOL_EXHAUSTED`)
2. Firewall HTTP + SSH install **nginx**
3. Tạo **`gcelab2`** bằng gcloud
4. In table VMs + status 3 checkpoint

**Check my progress:** gcelab → nginx → gcelab2.

### Manual

```
export ZONE=<lab-zone>
gcloud compute instances create gcelab --zone=$ZONE \
  --machine-type=e2-medium --image-family=debian-12 --image-project=debian-cloud \
  --tags=http-server --boot-disk-size=10GB --metadata=enable-oslogin=TRUE

gcloud compute ssh gcelab --zone=$ZONE
# sudo apt-get update && sudo apt-get install -y nginx

gcloud compute instances create gcelab2 --machine-type e2-medium --zone=$ZONE
```

# 🎉 Woohoo! You Did It! 🎉

### 💬 Stay Connected with Our Community!

💚 [WhatsApp Community](https://chat.whatsapp.com/ECJ9h8GA3CA1ksaI9m5NrX)  📢 [Telegram Channel](https://t.me/cloudwalabanda)
👥 [Discussion Group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
