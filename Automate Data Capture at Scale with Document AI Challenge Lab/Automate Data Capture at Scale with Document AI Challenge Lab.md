# Automate Data Capture at Scale with Document AI: Challenge Lab || [GSP367](https://www.skills.google/focuses/34185?parent=catalog) ||

Course 674. Manual last updated 2026-11-17, lab last tested 2026-11-21 (verified 2026-12-14).
Solution version marker: `fix2-2026-12-15`

## What the script does

Runs Tasks 1–5 straight through and is resume-safe (re-running skips finished work):

1. Checks/enables APIs (warn-and-continue on permission errors) and copies `gs://spls/gsp367/*` to `~/document-ai-challenge`, then validates the source layout (`scripts/cloud-functions/process-invoices`, `scripts/table-schema/doc_ai_extracted_entities.json`, `invoices/`).
2. Creates or reuses the Document AI **Form Parser** processor `form-processor` in `us` via the Document AI REST API and polls its state until `ENABLED`. The processor ID is read from the API response — no manual copy step.
3. Creates buckets `<PROJECT_ID>-input-invoices`, `<PROJECT_ID>-output-invoices`, `<PROJECT_ID>-archived-invoices` (Standard, uniform bucket-level access, lab region), BigQuery dataset `invoice_parser_results` (US) and table `doc_ai_extracted_entities` from the provided schema.
4. Grants `roles/eventarc.eventReceiver` to the Compute Engine service account and `roles/pubsub.publisher` to the Cloud Storage service agent (with `--condition=None`), creates the Cloud Functions service identity, then deploys the Gen2 function `process-invoices` (`python313`, entry point `process_invoice`, timeout 400, max-instances 4, `PARSER_LOCATION=us`, trigger `google.storage.object.finalize` on the input bucket). Deploy retries on IAM-propagation permission errors and polls until `ACTIVE`.
5. Uploads `~/document-ai-challenge/invoices/*` to the input bucket and polls BigQuery until extracted rows appear (diagnostics — bucket listings, function logs, processor state — print automatically on timeout).

`PROJECT_ID` and `REGION` are auto-detected from `gcloud config` and printed. The script only prompts if region auto-detection fails (copy the panel's default region).

## Run in Cloud Shell

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/83229c4d933af8026964c7c6d8c211715d0aedc8/Automate%20Data%20Capture%20at%20Scale%20with%20Document%20AI%20Challenge%20Lab/gsp367.sh"
grep -m1 "fix2-2026-12-15" gsp367.sh   # must print the marker; if not, you have a stale copy
chmod +x gsp367.sh
./gsp367.sh
```

Then click **Check my progress** for each task. The script prints a `>>> Task N ready` line at each checkpoint.

## Notes / unverified in this update

- Processor creation uses the Document AI REST API (`FORM_PARSER_PROCESSOR`); if the lab account blocks it, create the processor in the console (Task 2: Form Parser, name `form-processor`, region US) and re-run — the script reuses it.
- Bucket names follow `<PROJECT_ID>-<input|output|archived>-invoices`, matching the Task 4 trigger (`gs://${PROJECT_ID}-input-invoices`); bucket location uses the lab default region.
- End-to-end row counts depend on the lab's sample invoices; the script polls for `COUNT(*) > 0` and prints diagnostics instead of failing silently.
