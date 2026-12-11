# Rent-a-VM to Process Earthquake Data || [GSP008](https://www.skills.google/focuses/1846?parent=catalog) ||

> VM (full Cloud API scope) → venv + `requirements.txt` → `lab2b` ingest/transform → bucket `earthquakes/` → public `earthquakes.htm` + `earthquakes.png`.

### Run in Cloud Shell

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Rent-a-VM%20to%20Process%20Earthquake%20Data/gsp008.sh

sudo chmod +x gsp008.sh

./gsp008.sh
```

Prompts: **ZONE**, **REGION** (bucket location), **BUCKET_NAME** (same name you use when creating the bucket in the lab). Optional: `export VM_NAME=...` if your instance name differs.

**Tip:** Create the bucket in the console first if a checkpoint requires it; the script can also create `gs://BUCKET_NAME` when it does not exist.

### Congratulations 🎉 for completing the Lab !

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)