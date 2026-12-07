# Implement VPC Networking Fundamentals || [GSP016](https://www.skills.google/focuses/1743?parent=catalog) ||

## Solution [here](https://youtu.be/0S2CMfzfxoA)

### Run the following Commands in CloudShell

```
export REGION_1=
export REGION_2=
export REGION_3=
```
```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20VPC%20Networking%20Fundamentals/gsp016.sh

chmod +x gsp016.sh

./gsp016.sh
```

### Lab tasks (auto-handled by script)
1. **Create custom network** — `taw-custom-network` (subnet-mode custom)
2. **Create 3 subnets** — `subnet-$REGION_1/2/3` với ranges `10.0.0.0/16`, `10.1.0.0/16`, `10.2.0.0/16`
3. **Create 5 firewall rules** — `nw101-allow-http` (tag `http`, tcp:80), `nw101-allow-icmp` (tag `rules`), `nw101-allow-internal` (toàn bộ CIDR nội bộ), `nw101-allow-ssh` (tag `ssh`, tcp:22), `nw101-allow-rdp` (tcp:3389)

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
