# Develop GenAI Apps with Gemini and Streamlit: Challenge Lab || GSP517 ||

Updated 2026-12-11 for the current lab version:
`gemini-3.8-flash` via the `google-genai` client at location `global`
(the model is not served from a single lab region), env vars accepted
under every name the lab has used (`GCP_PROJECT`/`PROJECT`,
`GCP_REGION`/`REGION`). Script variables are asked with `read -p`
at runtime - nothing to edit before running.

## Task 1 - cURL prompt test (Vertex AI Workbench)

Open Workbench, open JupyterLab, then in the JupyterLab terminal:

```
rm -f prompt-v1.0.0.ipynb
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20GenAI%20Apps%20with%20Gemini%20and%20Streamlit%20Challenge%20Lab/prompt-v1.0.0.ipynb
```

Open `prompt-v1.0.0.ipynb`, run all cells (cell 3 auto-detects the
project ID and asks for project/region only if detection is empty),
save the notebook, then **Check my progress** for Task 1.
If JupyterLab shows no files, reset the Workbench instance first
(checkbox next to the instance, **Reset**, wait, then Open JupyterLab).

## Tasks 2-5 - chef.py, test, Artifact Registry, Cloud Run (Cloud Shell)

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20GenAI%20Apps%20with%20Gemini%20and%20Streamlit%20Challenge%20Lab/gsp517.sh
chmod +x gsp517.sh
./gsp517.sh
```

The script works in the correct lab app directory
`~/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun`
(created with `mkdir -p` if missing - no full clone of the huge
generative-ai repo), and downloads `chef.py` / `Dockerfile` /
`requirements.txt` into that exact directory before test/build/push.

Enter Project ID and Region when prompted (press Enter to accept the
detected defaults). The script prints a `>>> Check my progress <<<`
marker after Task 2 (chef.py uploaded to
`gs://<PROJECT_ID>-generative-ai/`), Task 3 (Streamlit responding on
localhost:8080), Task 4 (image pushed to Artifact Registry
`chef-repo`) and Task 5 (Cloud Run service `chef-streamlit-app`).
Open the printed Cloud Run URL and generate a recipe once before the
final check.

## Task 3 manual test (if you run the app yourself)

Do **NOT** run `python3 chef.py`: that is Streamlit bare mode, it prints
`missing ScriptRunContext!` warnings and exits immediately. Run it with
`streamlit run`, and in Cloud Shell the CORS/XSRF flags are required -
Web Preview proxies port 8080 from a `*.cloudshell.dev` origin, otherwise
Streamlit logs `Rejecting WebSocket connection with disallowed Origin or
Host header` and the page never loads:

```
cd ~/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun
export GCP_PROJECT=<PROJECT_ID>
export GCP_REGION=<REGION>
streamlit run chef.py --server.port=8080 --server.address=0.0.0.0 --server.headless=true --server.enableCORS=false --server.enableXsrfProtection=false
```

Then **Web Preview > Preview on port 8080**, generate a recipe once,
back in the terminal press **Ctrl+C**, and **Check my progress** Task 3.

## Task 4 manual rebuild/push (if Task 4 is 15/20)

Work in the exact lab directory, refresh the Dockerfile there, rebuild
and push, then wait a few minutes before re-checking Task 4 (the lab
checker lags):

```
mkdir -p ~/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun
cd ~/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun
# download chef.py / requirements.txt here too if they are missing
cat Dockerfile
gcloud builds submit --tag "<REGION>-docker.pkg.dev/<PROJECT_ID>/chef-repo/chef-streamlit-app:latest"
```
