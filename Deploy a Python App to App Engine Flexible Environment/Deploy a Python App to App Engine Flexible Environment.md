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
4. **Run the Application** — start `python main.py`, **auto-upload ảnh mặt** (`curl -F file=@Sundar.jpg .../upload_photo`), verify homepage, stop
5. **Deploy** — `app.yaml` đúng lab mới: `runtime_version: "3.12"`, `operating_system: "ubuntu22"`, `entrypoint gunicorn -b :$PORT`, `manual_scaling: instances: 1`, `gcloud app deploy --quiet`

### Manual: Run the Application + upload ảnh (nếu script không auto)

Checkpoint **Run the Application** cần app chạy local **và upload 1 ảnh có khuôn mặt** (Vision + GCS + Datastore):

1. Script đang chạy → nếu app chưa chết, hoặc chạy lại tay:
   ```bash
   cd ~/flex_and_vision
   export PROJECT_ID=$(gcloud config get-value project)
   export GOOGLE_APPLICATION_CREDENTIALS="/home/${USER}/key.json"
   export CLOUD_STORAGE_BUCKET=${PROJECT_ID}
   python3 -m pip install -q -r requirements.txt
   python main.py
   ```
2. Cloud Shell toolbar → **Web Preview** → **Preview on port 8080**
3. Trang app → **Choose File** → chọn ảnh mặt (vd [Sundar.jpg](https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20a%20Python%20App%20to%20App%20Engine%20Flexible%20Environment/Sundar.jpg)) → **Submit**
4. Thấy dòng **Joy Likelihood for Face: ...** = OK → quay lại terminal, `Ctrl+C` stop app
5. Bấm **Check my progress** cho *Run the Application* → rồi chạy tiếp script/deploy

Hoặc upload bằng curl (không cần Web Preview), khi app đang chạy ở terminal khác:
```bash
curl -F "file=@/path/to/face.jpg;type=image/jpeg" -F "submit=Submit" http://127.0.0.1:8080/upload_photo
```

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
