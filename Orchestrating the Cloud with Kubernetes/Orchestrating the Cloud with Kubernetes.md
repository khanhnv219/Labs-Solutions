# Orchestrating the Cloud with Kubernetes || [GSP021](https://www.skills.google/focuses/557?parent=catalog) ||

## Solution [here](https://youtu.be/exRI9MwthuM)

### Run the following Commands in CloudShell
```
export ZONE=
```
```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Orchestrating%20the%20Cloud%20with%20Kubernetes/gsp021.sh

chmod +x gsp021.sh

./gsp021.sh
```

### Lab tasks (auto-handled by script)
1. **Cluster + nginx** — tạo cluster `io`, nginx `1.27.0` (theo lab mới), expose LoadBalancer
2. **Sample code** — `gcloud storage cp gs://spls/gsp021/*`
3. **fortune-app** — pod `fortune-app`, secret TLS, configmap, pod `secure-fortune`, service `fortune-app` NodePort 31000
4. **Firewall** — `allow-fortune-nodeport` tcp:31000
5. **Labels** — `secure=enabled` trên `secure-fortune`
6. **Deployments** — `auth`, `fortune-service`, `frontend` (+ `hello` nếu manifest còn trong sample)

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
