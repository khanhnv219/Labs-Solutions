# Rent-a-VM to Process Earthquake Data || [GSP008](https://www.skills.google/focuses/1846?parent=catalog) ||

> VM (full Cloud API scope) → venv + `requirements.txt` → `lab2b` ingest/transform → bucket `earthquakes/` → public `earthquakes.htm` + `earthquakes.png`.

### Run in Cloud Shell

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Rent-a-VM%20to%20Process%20Earthquake%20Data/gsp008.sh

sudo chmod +x gsp008.sh

./gsp008.sh
```

Uses project **default ZONE / REGION** (lab Task 1). Bucket: `gs://${PROJECT_ID}-earthquake-gsp008` (regional, same region as the VM) unless you `export BUCKET_NAME=...` to match a name you created in the console.

Optional: `export VM_NAME=...`, `export ZONE=...`, `export REGION=...`.

### Congratulations 🎉 for completing the Lab !

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)