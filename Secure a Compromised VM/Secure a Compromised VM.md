# Secure a Compromised VM || [GSP612](https://www.skills.google/focuses/156813?parent=catalog) ||

## Solution [here](https://youtu.be/)

### Run the following Commands in Cloud Shell

```
# Optional: export REGION=<lab region> BASTION_IP=<bastion external IP>
# Script auto-detects bastion-host IP when possible.

curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Secure%20a%20Compromised%20VM/gsp612.sh

sudo chmod +x gsp612.sh

./gsp612.sh
```

Script tạo `critical-fw-rule`, `bastion-fw-rule`, `allow-ssh-from-bastion` trên `client-vpc` và bật VPC Flow Logs cho `my-subnet`.

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)