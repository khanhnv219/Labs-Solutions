# Measuring and Improving Speech Accuracy || [GSP758](https://www.cloudskillsboost.google/focuses/13597?parent=catalog) ||

> Lab title on Skills: **Measuring Speech-to-Text Accuracy** (updated Dec 2026).
> Instance name must be **`lab-workbench`** (not `awesome-jupyter`).

## Checkpoints (4 × 25)

| # | Checkpoint | How |
|---|------------|-----|
| 1 | Create Workbench instance | Cloud Shell script |
| 2 | Gather Audio Files and Ground Truth | Notebook section |
| 3 | Get the Machine Transcript | Notebook section |
| 4 | Compute the WER | Notebook section |

## Solution [here](https://youtu.be/43eQTPQD6uY)

### Run in Cloud Shell

```
export ZONE=<lab-zone>
```
```
curl -LO raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Measuring%20and%20Improving%20Speech%20Accuracy/gsp758.sh

sudo chmod +x gsp758.sh

./gsp758.sh
```

Creates **`lab-workbench`** (`gcloud workbench instances create`), enables Notebooks / Vertex AI / Speech APIs, waits until **ACTIVE**.

### After instance is ACTIVE

1. Open [Workbench instances](https://console.cloud.google.com/vertex-ai/workbench/instances?project=$DEVSHELL_PROJECT_ID)
2. Click **Open JupyterLab** → **Terminal**
3. Copy notebooks (lab uses `gcloud storage cp`):

```
gcloud storage cp gs://spls/gsp758/notebook/measuring-accuracy.ipynb .
gcloud storage cp gs://spls/gsp758/notebook/simple_wer_v2.py .
```

4. Open **`measuring-accuracy.ipynb`** → run sections in order (or Run All):
   - **Gather Audio Files and Ground Truth** → Check my progress
   - **Get the Machine Transcript** → Check my progress
   - **Compute the WER** → Check my progress

> Optional for playing audio in Incognito: allow third-party cookies for `*.notebooks.googleusercontent.com` (lab Task 1).

### Congratulations 🎉 for Completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*

#### Don't Forget to Join the [Telegram Channel](https://t.me/cloudwalabanda) & [Discussion group](https://t.me/cloudwalabandachats)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)
