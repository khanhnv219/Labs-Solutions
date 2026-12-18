# Develop and Secure APIs with Apigee X: Challenge Lab || GSP363 (course 714)

Marker: `fix4-2026-12-17` · Script commit: `83229c4d933af8026964c7c6d8c211715d0aedc8`

## Run (Cloud Shell)

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Develop%20and%20Secure%20APIs%20with%20Apigee%20X%20Challenge%20Lab/gsp363.sh
grep -q 'SCRIPT_MARKER=fix4-2026-12-17' gsp363.sh && echo MARKER_OK || { echo STALE_STOP; exit 1; }
chmod +x gsp363.sh
./gsp363.sh
```

No panel values to copy in the normal path: Project ID auto-detected and printed; the real Apigee instance name, `eval` environment state, envgroup hostname and test-VM zone are all discovered from runtime REST/gcloud lists (guide example names like `eval-instance` are never trusted). Prompt only if Project ID auto-detection fails (validated; EOF stops the script instead of looping). Script prints `KEY=<consumer key>` — copy it if you re-run the lab's curl tests manually.

## What the script does (REST, `apigee.googleapis.com/v1`)

- API check-first warn-continue (translate, apigee, logging, compute) with stderr captured and a read-back after enable; prints whether `gcloud apigee` exists — REST is used either way and the route is printed. Apigee service identity ensured early (beta → alpha → GA, ALREADY_EXISTS = success, working track printed).
- Task 1: validates pre-created `apigee-proxy` SA from the runtime list (creates only if absent; ALREADY_EXISTS = resume; describe read-back gate), grants `roles/logging.logWriter` and `roles/iam.serviceAccountTokenCreator` (to `service-<PROJECT_NUMBER>@gcp-sa-apigee.iam.gserviceaccount.com`) with `--condition=None` first and an enforced 120 s read-back poll per grant (re-grant once at 60 s; absent binding stops the script). Discovers the real instance via `GET /organizations/{org}/instances` (prefers ACTIVE, then an `eval`-named instance; polls up to 30 min while the org provisions, elapsed printed), polls instance `state=ACTIVE`, `eval` environment `state=ACTIVE`, env attachment, and the envgroup (hostname discovered at runtime, `eval.example.com` preferred; state ACTIVE). Builds + validates the `translate-v1` bundle (XML well-formed, JS `node --check` when node exists, no placeholder tokens, zip built with python zipfile), imports via REST (HTTP status + error body checked; `application/octet-stream` retry once; imported revision read back with all 8 policies before deploy), deploys to `eval` with the SA (encoder-built JSON; a failed deploy POST stops the script instead of polling), polls the aggregated deployment verdict READY (any ERROR entry fails fast).
- Task 2: `language.properties` (`output=es`, `caller=en`); flows `translate` (POST `/`) and `getLanguages` (path-only `/languages`); `AM-BuildTranslateRequest` (jsonPath `text`, `firstnonnull(request.queryparam.lang,propertyset.language.output)`), `AM-BuildTranslateResponse` (`$.data.translations[0].translatedText`, createNew), `AM-BuildLanguagesRequest` (POST, target from `propertyset.language.caller`), `JS-BuildLanguagesResponse` (JSON.parse → `data.languages` → JSON.stringify, defensive against a missing `data` object).
- Task 3: product `translate-product` (public, auto-approve, eval, operations `/` GET+POST and `/languages` GET, quota 10/1 minute at operation and operationConfig level, `quotaCounterScope: PROXY`) via get-or-create/PUT with an enforced read-back verdict; developer `joe@example.com` (409 = resume; fields read back); app `translate-app` with a strict approved-credential key extraction (PUT repair at 60 s, 180 s deadline); `VA-VerifyKey` (Key header) + `Q-EnforceQuota` (calendar, `UseQuotaConfigInAPIProduct` stepName VA-VerifyKey, default 5/1 hour, Distributed+Synchronous true) in proxy PreFlow.
- Task 4: `ML-LogTranslation` after `AM-BuildTranslateResponse` in `translate` flow; CloudLogging LogName `projects/{organization.name}/logs/translate`, message `{language}|{text}|{translated}` text/plain. The script polls Cloud Logging for a real `|Hello world!|` entry (180 s cap, one corrective re-invoke at 90 s); no visible entry stops the script with a resume-safe rerun instruction instead of a false DONE.
- Task 5: TargetEndpoint FaultRules → `AM-BuildErrorResponse` on `fault.name = "ErrorResponseCode"`, payload `{ "error": "Invalid request. Verify the lang query parameter." }`.
- Tests from `apigeex-test-vm` (runtime zone by exact short name, started if TERMINATED; IAP SSH flags whole-token verified against `gcloud compute ssh --help`, ssh stderr captured and printed): polls the real route `POST /translate/v1?lang=de` with a valid Key on the discovered hostname (300 s cap, 15 s interval). Classification: 200=PASS, 401/403=key/IAM block (credential re-read corrective; persistent 180 s stops), Apigee fault 404 / app 404 = config error (stops fast), 502/503/429=retry. Then enforced checks (each stops the script on failure): de translation present, no-key → 401, languages JSON array of `{language,name}`, default `es` translation, invalid lang → rewritten error body.
- Resume-safe: the latest revision is reused only when every policy carries its content markers, the jsc resource and both endpoints match, and the deployment verdict is READY (presence alone never skips a redeploy); product/developer/app are get-or-create/update with read-back gates.

## Manual steps

None expected. If the IAP SSH to `apigeex-test-vm` asks to Authorize in Cloud Shell, click Authorize once and re-run (resume-safe). After the script prints DONE, click **Check my progress** for Tasks 1–5.

## Diff vs previous repo solution (fix2)

fix2 trusted REST calls without checking HTTP status or error bodies (curl exits 0 on HTTP 400, so a rejected create polled as phantom success), printed IAM/product read-backs without enforcing them, passed deployment on any single READY entry, exited immediately when no instance was listed yet, swallowed ssh/poll stderr (bare `Unknown`, 600 s blind polls), never validated the envgroup hostname, and printed DONE even when the no-key/languages/invalid-lang checks failed. fix3 checks status+body on every REST call with read-back gates, enforces every checker attribute, aggregates deployment states, polls provisioning with elapsed prints, discovers instance/env/envgroup/VM at runtime, builds all JSON with a real encoder, and enforces the Task 2/3/4/5 behaviours before DONE.

## Unverified (not run in a live lab)

- Live checker acceptance of bundle XML details (message-template `firstnonnull`/`jsonPath` forms, Quota `DefaultConfig` shape, product quota placement, the extra `/languages` product operation beside the lab's `/` operation) — validated only by XML parsing + docs-shaped examples.
- Whether the checker expects the Task 1 check to pass before Task 3 policies exist (script deploys all tasks at once; final state satisfies every task text).
- Import content type (`application/zip` first, `application/octet-stream` retry), discovered-hostname reachability, and log ingestion delay in the live session.
- Lab manual last updated 2026-12-04 / last tested 2026-08-12 (focuses/32171, read 2026-12-14).

## fix4-2026-12-17 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix4-2026-12-17`) is the version guard.
