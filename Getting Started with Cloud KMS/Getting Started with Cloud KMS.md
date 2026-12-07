# Getting Started with Cloud KMS || [GSP079](https://www.skills.google/focuses/1713?parent=catalog) ||

## Solution [here](https://youtu.be/Dme5IzY4dHk)

### Run the following Commands in CloudShell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Getting%20Started%20with%20Cloud%20KMS/gsp079.sh

chmod +x gsp079.sh

./gsp079.sh
```

### Lab tasks (auto-handled by script)
1. **Bucket** — `gs://${PROJECT_ID}-kms_lab` (lab mới, không còn `-enron_corpus`)
2. **Data** — `gs://${PROJECT_ID}-kms-lab-data/finance-dept/inbox/1.txt` (không còn `gs://enron_emails`)
3. **KeyRing/CryptoKey** — `labkey` / `qwiklab` global (idempotent; cũ là keyring `test`)
4. **Encrypt 1 file** — base64 → KMS encrypt → decrypt verify → upload `1.encrypted`
5. **IAM** — `cloudkms.admin` + `cloudkms.cryptoKeyEncrypterDecrypter` cho user hiện tại
6. **Encrypt nhiều file** — `finance-dept/**` → upload `gs://.../finance-dept/inbox/`

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
