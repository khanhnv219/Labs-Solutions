# Deploy a Python App to App Engine Flexible Environment || [GSP023](https://www.skills.google/focuses/3339?parent=catalog) ||

## Solution [here](https://youtu.be/a0OuDLEgVic)

### Run the following Commands in CloudShell

```
export AE_REGION=
```
```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20a%20Python%20App%20to%20App%20Engine%20Flexible%20Environment/gsp023.sh

chmod +x gsp023.sh

./gsp023.sh
```
* Download Image from [here](https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20a%20Python%20App%20to%20App%20Engine%20Flexible%20Environment/Sundar.jpg)

### Lab tasks (auto-handled by script)
1. **Get sample** — `gcloud storage cp gs://spls/gsp023/flex_and_vision/`
2. **Authenticate** — key cho SA pre-provisioned `qwiklab@...` (không tạo SA mới nếu lab đã có), `GOOGLE_APPLICATION_CREDENTIALS`
3. **App Engine + bucket** — `gcloud app create --region=$AE_REGION` (nếu chưa có), bucket `gs://$PROJECT_ID`
4. **Run app** — start `python main.py`, smoke test `:8080`, stop
5. **Deploy** — `app.yaml` đúng lab mới: `runtime_version: "3.12"`, `operating_system: "ubuntu22"`, `entrypoint gunicorn -b :$PORT`, `manual_scaling: instances: 1`, `gcloud app deploy --quiet`

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
