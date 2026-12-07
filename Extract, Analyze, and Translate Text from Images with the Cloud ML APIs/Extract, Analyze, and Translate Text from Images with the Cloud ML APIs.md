# Extract, Analyze, and Translate Text from Images with the Cloud ML APIs || [GSP075](https://www.skills.google/focuses/1836?parent=catalog) ||

## Solution [here](https://youtu.be/kkWNyq0fr9o)

### Run the following Commands in CloudShell

```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/gsp075.sh

chmod +x gsp075.sh

./gsp075.sh
```

### Lab tasks (auto-handled by script)
1. **API key** — `gcloud services api-keys create` (idempotent) + export `API_KEY`
2. **Bucket + image** — `gs://${PROJECT_ID}-bucket` (fine-grained), upload `sign.jpg`, grant `allUsers` objectViewer
3. **Vision OCR** — `ocr-request.json` → `images:annotate` → `ocr-response.json`
4. **Translation** — chèn text OCR vào `q` (dùng Python escape, bug cũ: placeholder sai nên sed không khớp) → `translate/v2`
5. **Natural Language** — `analyzeEntities` trên translated text → verify `.entities`

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
