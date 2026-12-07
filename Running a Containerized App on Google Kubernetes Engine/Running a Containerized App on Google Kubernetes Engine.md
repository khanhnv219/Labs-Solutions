# Running a Containerized App on Google Kubernetes Engine || [GSP015](https://www.skills.google/focuses/5982?parent=catalog) ||

### Run the following Commands in CloudShell

```
export ZONE=
```
```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Running%20a%20Containerized%20App%20on%20Google%20Kubernetes%20Engine/gsp015.sh

chmod +x gsp015.sh

./gsp015.sh
```

### Lab tasks (auto-handled by script)
1. **Set compute zone** — from `ZONE` env or auto-detect; enable GKE + Compute APIs
2. **Create cluster** — `hello-world` (3× e2-medium) + `get-credentials`
3. **Build & publish** — clone `kubernetes-engine-samples`, `docker build/push` `gcr.io/$PROJECT_ID/hello-app:1.0` (uses `gcloud auth configure-docker` since `gcloud docker -- push` was removed)
4. **Deploy** — Deployment `hello-app` + Service LoadBalancer `:80→8080`, wait for external IP

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
