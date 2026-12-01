# Create and Manage Cloud SQL for PostgreSQL Instances: Challenge Lab || [GSP355](https://www.skills.google/focuses/23465?parent=catalog) ||

### Run the following Commands in CloudShell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Create%20and%20Manage%20Cloud%20SQL%20for%20PostgreSQL%20Instances%20Challenge%20Lab/gsp355.sh

sudo chmod +x gsp355.sh

./gsp355.sh
```

### Hybrid flow

**Phase 1 (automatic)** — Task 1:
- Enable APIs, SSH into `postgres-vm`
- Install `pglogical`, edit `postgresql.conf` / `pg_hba.conf`
- Create migration users (`import_admin` + `migration_admin`), grants, ensure PKs on all tables

**Then do Task 2 & 3 in the Cloud Console (manual):**
1. Database Migration > Connection profile (Source: PostgreSQL, host = internal IP shown by script, password `DMS_1s_cool!`)
2. Create continuous migration job → destination Cloud SQL per your lab sheet
3. Connectivity: VPC peering > `default` > Test > Create & start
4. Wait for phase **CDC** → **Promote**
5. Click **Check my progress** for Tasks 1–3
6. Press **Enter** in the terminal to continue

**Phase 2 (automatic with defaults)** — Tasks 4 & 5:
- Prompt instance ID / student email / table / retention days (auto-detected defaults — just press Enter)
- Patch: IAM DB auth + authorized network + PITR (6 days)
- Create Cloud IAM user, `GRANT SELECT`, test query
- Capture timestamp → insert row → clone `postgres-orders-pitr`

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
