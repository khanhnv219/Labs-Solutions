# Develop and Secure APIs with Apigee X: Challenge Lab || GSP363 (course 714)

Marker: `fix1-2026-12-14` · Script commit: `6f712dffbc1692a830f53aabb9e1bc9371a98479`

## Run (Cloud Shell)

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/6f712dffbc1692a830f53aabb9e1bc9371a98479/Develop%20and%20Secure%20APIs%20with%20Apigee%20X%20Challenge%20Lab/gsp363.sh
grep -q 'SCRIPT_MARKER=fix1-2026-12-14' gsp363.sh && echo MARKER_OK || { echo STALE_STOP; exit 1; }
chmod +x gsp363.sh
./gsp363.sh
```

No panel values to copy in the normal path: Project ID auto-detected and printed; Apigee instance name validated from the REST instance list (never the guide example); test VM zone discovered at runtime. Prompt only if Project ID auto-detection fails (validated). Script prints `KEY=<consumer key>` — copy it if you re-run the lab's curl tests manually.

## What the script does (REST, `apigee.googleapis.com/v1`)

- API check-first warn-continue (translate, apigee, logging, compute); prints whether `gcloud apigee` exists — REST is used either way and the route is printed.
- Task 1: validates pre-created `apigee-proxy` SA from runtime list (creates only if absent), grants `roles/logging.logWriter` (`--condition=None`, read-back printed) and `roles/iam.serviceAccountTokenCreator` to the Apigee Service Agent `service-<PROJECT_NUMBER>@gcp-sa-apigee.iam.gserviceaccount.com`. Polls instance `state=ACTIVE` (bounded 30 min, elapsed printed) then `eval` attachment (bounded 15 min). Builds + imports `translate-v1` bundle (base path `/translate/v1`, target `https://translation.googleapis.com/language/translate/v2`, GoogleAccessToken scope `https://www.googleapis.com/auth/cloud-translation`), deploys to `eval` with the SA, polls deployment READY (bounded 10 min).
- Task 2: `language.properties` (`output=es`, `caller=en`); flows `translate` (POST `/`) and `getLanguages` (path-only `/languages`); `AM-BuildTranslateRequest` (jsonPath `text`, `firstnonnull(request.queryparam.lang,propertyset.language.output)`), `AM-BuildTranslateResponse` (`$.data.translations[0].translatedText`, createNew), `AM-BuildLanguagesRequest` (POST, target from `propertyset.language.caller`), `JS-BuildLanguagesResponse` (JSON.parse → `data.languages` → JSON.stringify).
- Task 3: product `translate-product` (public, auto-approve, eval, operation `/` GET+POST, quota 10/1 minute — set at both operation and operationConfig level), developer `joe@example.com`, app `translate-app`; `VA-VerifyKey` (Key header) + `Q-EnforceQuota` (calendar, `UseQuotaConfigInAPIProduct` stepName VA-VerifyKey, default 5/1 hour, Distributed+Synchronous true) in proxy PreFlow.
- Task 4: `ML-LogTranslation` after `AM-BuildTranslateResponse` in `translate` flow; CloudLogging LogName `projects/{organization.name}/logs/translate`, message `{language}|{text}|{translated}` text/plain.
- Task 5: TargetEndpoint FaultRules → `AM-BuildErrorResponse` on `fault.name = "ErrorResponseCode"`, payload `{ "error": "Invalid request. Verify the lang query parameter." }`.
- Tests from `apigeex-test-vm` (IAP SSH): polls real route `POST /translate/v1?lang=de` with valid Key (bounded 10 min). Classification: 200=PASS, 401/403=API key/IAM block (not app down), app 404 (`Cannot GET/POST`)=serving but wrong path, 502/503=retry (deployment propagation). Then no-key (expect 401), languages array, default `es`, invalid lang rewritten error, and a Logging read (`logName : "translate"`; short delay possible).
- Resume-safe: if the latest revision already has all 8 policies and is deployed READY in eval, import/deploy is skipped; product/developer/app are get-or-create/update.

## Manual steps

None expected. If the IAP SSH to `apigeex-test-vm` asks to Authorize in Cloud Shell, click Authorize once and re-run (resume-safe). After the script prints DONE, click **Check my progress** for Tasks 1–5.

## Diff vs previous repo solution

Old script only created the SA/product/developer, trusted `eval-instance` with an unbounded poll, omitted the tokenCreator binding, and sent you to the console + an external bundle download to build the proxy manually. This version builds/deploys the full proxy and all Task 2–5 policies via REST.

## Unverified (not run in a live lab)

- Live checker acceptance of bundle XML details (message-template `firstnonnull`/`jsonPath` forms, Quota `DefaultConfig` shape, product quota placement) — validated only by XML parsing + docs-shaped examples.
- Whether the checker expects the Task 1 check to pass before Task 3 policies exist (script deploys all tasks at once; final state satisfies every task text).
- `eval.example.com` reachability and log ingestion delay in the live session.
- Lab manual last updated 2026-12-04 / last tested 2026-08-12 (focuses/32171, read 2026-12-14).
