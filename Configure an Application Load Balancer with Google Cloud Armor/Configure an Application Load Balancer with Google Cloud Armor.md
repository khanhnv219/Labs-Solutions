# Configure an Application Load Balancer with Google Cloud Armor || [GSP215](https://www.skills.google/focuses/1232?parent=catalog) ||

## 🔑 Solution [here](https://youtu.be/Y7ssd5eBjHQ)

### ⚙️ Execute the Following Commands in Cloud Shell

```
# Nếu Check task 3 lỗi backend: set đúng 2 region backend từ panel lab (REGION + REGION 3):
# export REGION_1=<region-backend-1>
# export REGION_2=<region-backend-2>
# export ZONE=<zone-siege>

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Configure%20an%20Application%20Load%20Balancer%20with%20Google%20Cloud%20Armor/gsp215.sh

sudo chmod +x gsp215.sh

./gsp215.sh
```

Script tự sửa `http-backend` (EXTERNAL_MANAGED, `port-name=http`, MIG1 **RATE** 50, MIG2 **UTILIZATION** 0.8) nếu lần chạy trước thiếu backend hoặc còn cấu hình LB cũ.

**Chỉ sửa task 3** (2 MIG chưa gắn vào `http-backend`):

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Configure%20an%20Application%20Load%20Balancer%20with%20Google%20Cloud%20Armor/gsp215-fix-backend.sh
chmod +x gsp215-fix-backend.sh
./gsp215-fix-backend.sh
```

# 🎉 Woohoo! You Did It! 🎉

Your hard work and determination paid off! 💻
You've successfully completed the lab. **Way to go!** 🚀

### 💬 Stay Connected with Our Community!

👉 Join the conversation and never miss an update:

📢 [Telegram Channel](https://t.me/cloudwalabanda)
👥 [Discussion Group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)