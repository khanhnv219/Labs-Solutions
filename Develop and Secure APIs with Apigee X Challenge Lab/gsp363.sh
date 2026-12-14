#!/usr/bin/env bash
# GSP363 Develop and Secure APIs with Apigee X: Challenge Lab (course 714)
# SCRIPT_MARKER=fix2-2026-12-14
set -u
MARKER="fix2-2026-12-14"
echo "=== GSP363 marker=$MARKER ==="

# ---------- helpers ----------
classify_http() { # $1=code $2=body ; echoes PASS/RETRY/IAM/APP404/FAIL
  local code="$1" body="$2"
  case "$code" in
    200) echo PASS ;;
    401|403) echo IAM ;;
    404) if echo "$body" | grep -qi "Cannot GET\|Cannot POST"; then echo APP404; else echo RETRY; fi ;;
    502|503|504|000) echo RETRY ;;
    *) echo FAIL ;;
  esac
}
api() { # method path [data] [content-type]
  local method="$1" path="$2" data="${3:-}" ct="${4:-application/json}"
  local tok; tok=$(gcloud auth print-access-token)
  if [ -n "$data" ]; then
    curl -s -X "$method" -H "Authorization: Bearer $tok" -H "Content-Type: $ct" --data-binary "$data" "https://apigee.googleapis.com/v1$path"
  else
    curl -s -X "$method" -H "Authorization: Bearer $tok" "https://apigee.googleapis.com/v1$path"
  fi
}
check_api() { # service
  if gcloud services list --enabled --format="value(config.name)" 2>/dev/null | grep -qx "$1"; then
    echo "API $1 already enabled"
  else
    echo "WARN: API $1 not listed enabled; trying enable (student may lack permission, will warn-continue)"
    gcloud services enable "$1" 2>&1 | tail -2 || echo "WARN: enable $1 failed (permission?) - continuing, runtime calls will tell"
  fi
}
# IAM grant with --condition=None first (required in non-interactive mode
# when the target policy already contains conditional bindings); if the
# installed gcloud rejects that flag, retry once without it. Real stderr
# is captured and printed per failed attempt; prints which route succeeded.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    echo "$label: granted (--condition=None route)."
    return 0
  fi
  if echo "$grant_err" | grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)'; then
    echo "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      echo "$label: granted (fallback route without --condition)."
      return 0
    fi
  fi
  echo "$label: grant FAILED. gcloud stderr:" >&2
  echo "$grant_err" >&2
  return 1
}

# ---------- project (auto-detect, print) ----------
PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  while :; do read -p "Project ID not auto-detected. Copy PROJECT_ID from lab panel: " PROJECT_ID
    echo "$PROJECT_ID" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' && break; echo "Invalid format, retry"; done
fi
export PROJECT_ID GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
echo "PROJECT_ID=$PROJECT_ID"
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format="value(projectNumber)")
echo "PROJECT_NUMBER=$PROJECT_NUMBER"

# CLI capability check: gcloud apigee may be absent -> we use REST and say so
if gcloud apigee --help >/dev/null 2>&1; then echo "gcloud apigee present; still using Apigee REST (route printed)"; else echo "gcloud apigee subcommands MISSING -> REST fallback: https://apigee.googleapis.com/v1"; fi

for s in translate.googleapis.com apigee.googleapis.com logging.googleapis.com compute.googleapis.com; do check_api "$s"; done

# ---------- Task 1a: service account + IAM ----------
SA="apigee-proxy@${PROJECT_ID}.iam.gserviceaccount.com"
echo "Validating pre-created service account $SA (runtime list)..."
if gcloud iam service-accounts list --format="value(email)" | grep -qx "$SA"; then echo "SA exists"; else
  echo "SA missing in runtime list; creating apigee-proxy (resume-safe)"
  gcloud iam service-accounts create apigee-proxy --display-name="Apigee Proxy" || true
fi
grant_with_condition_fallback "logWriter grant" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$SA" --role="roles/logging.logWriter" && echo "logWriter granted (read-back next)" || echo "WARN: logWriter grant failed (stderr above); continuing to read-back" >&2
gcloud projects get-iam-policy "$PROJECT_ID" --format=json | python3 -c "import json,sys; p=json.load(sys.stdin); print('logWriter members:', [b['members'] for b in p.get('bindings',[]) if b['role']=='roles/logging.logWriter'])"
# The TokenCreator grantee is the Apigee service agent; ensure its service
# identity exists first so the grant cannot fail on a missing member
# (warn-and-continue: the read-back below is the real verification).
echo "Ensuring the Apigee service identity exists..."
if identity_out="$(gcloud services identity create --service=apigee.googleapis.com --project "$PROJECT_ID" 2>&1)"; then
  echo "$identity_out"
else
  echo "WARN: Apigee identity create failed; continuing to the grant (identity may already exist): $identity_out" >&2
fi
grant_with_condition_fallback "Apigee Service Agent tokenCreator grant" gcloud iam service-accounts add-iam-policy-binding "$SA" --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-apigee.iam.gserviceaccount.com" --role="roles/iam.serviceAccountTokenCreator" && echo "Apigee Service Agent tokenCreator granted" || echo "WARN: tokenCreator grant failed (stderr above); deployment will surface any real error" >&2
gcloud iam service-accounts get-iam-policy "$SA" --format=json 2>/dev/null | python3 -c "import json,sys; p=json.load(sys.stdin); print('tokenCreator members:', [b['members'] for b in p.get('bindings',[]) if b['role']=='roles/iam.serviceAccountTokenCreator'])" || echo "WARN: could not read back SA IAM policy" >&2

# ---------- Task 1b: poll Apigee org/instance ACTIVE (runtime-validated names) ----------
echo "Listing Apigee instances via REST (never trust guide example names)..."
INST_JSON=$(api GET "/organizations/$PROJECT_ID/instances")
echo "$INST_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); [print(' instance:',i.get('name'),i.get('state')) for i in d.get('instances',[])]" || { echo "ERROR: cannot list instances: $INST_JSON"; exit 1; }
INSTANCE_NAME=$(echo "$INST_JSON" | python3 -c "
import json,sys; d=json.load(sys.stdin); names=[i['name'] for i in d.get('instances',[])]
print('eval-instance' if 'eval-instance' in names else (names[0] if names else ''))")
[ -z "$INSTANCE_NAME" ] && { echo "ERROR: no Apigee instance provisioned yet for org $PROJECT_ID. Wait and rerun (resume-safe)."; exit 1; }
echo "INSTANCE_NAME=$INSTANCE_NAME (from REST list)"
START=$(date +%s); TIMEOUT=1800
while :; do
  STATE=$(api GET "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME" | python3 -c "import json,sys; print(json.load(sys.stdin).get('state','UNKNOWN'))" 2>/dev/null || echo UNKNOWN)
  ELAPSED=$(( $(date +%s)-START )); echo " instance state=$STATE elapsed=${ELAPSED}s"
  [ "$STATE" = "ACTIVE" ] && break
  [ "$ELAPSED" -ge "$TIMEOUT" ] && { echo "TIMEOUT waiting ACTIVE after ${TIMEOUT}s; diagnostics:"; api GET "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME"; exit 1; }
  sleep 15
done
ENVS=$(api GET "/organizations/$PROJECT_ID/environments" | python3 -c "import json,sys; print(' '.join(json.load(sys.stdin)))" 2>/dev/null)
echo "Environments (REST): $ENVS"
echo "$ENVS" | grep -qw eval || { echo "ERROR: eval environment not found in REST list"; exit 1; }
ENV_NAME=eval
START=$(date +%s)
while :; do
  ATT=$(api GET "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME/attachments" | python3 -c "import json,sys; d=json.load(sys.stdin); print(' '.join(a.get('environment','') for a in d.get('attachments',[])))" 2>/dev/null)
  ELAPSED=$(( $(date +%s)-START )); echo " attachments=[$ATT] elapsed=${ELAPSED}s"
  echo "$ATT" | grep -qw "$ENV_NAME" && break
  [ "$ELAPSED" -ge 900 ] && { echo "TIMEOUT env attachment"; exit 1; }
  sleep 10
done
echo "***ORG IS READY TO USE***"

# ---------- Build proxy bundle (Tasks 1-5 policies) ----------
WORK=$(mktemp -d); echo "Bundle workdir: $WORK"
mkdir -p "$WORK/apiproxy/proxies" "$WORK/apiproxy/targets" "$WORK/apiproxy/policies" "$WORK/apiproxy/resources/properties" "$WORK/apiproxy/resources/jsc"
cat > "$WORK/apiproxy/translate-v1.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<APIProxy name="translate-v1"><Policies><Policy>AM-BuildTranslateRequest</Policy><Policy>AM-BuildTranslateResponse</Policy><Policy>AM-BuildLanguagesRequest</Policy><Policy>JS-BuildLanguagesResponse</Policy><Policy>VA-VerifyKey</Policy><Policy>Q-EnforceQuota</Policy><Policy>ML-LogTranslation</Policy><Policy>AM-BuildErrorResponse</Policy></Policies><ProxyEndpoints><ProxyEndpoint>default</ProxyEndpoint></ProxyEndpoints><Resources><Resource>properties://language.properties</Resource><Resource>jsc://JS-BuildLanguagesResponse.js</Resource></Resources><TargetEndpoints><TargetEndpoint>default</TargetEndpoint></TargetEndpoints></APIProxy>
XML
cat > "$WORK/apiproxy/proxies/default.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<ProxyEndpoint name="default">
  <PreFlow name="PreFlow"><Request><Step><Name>VA-VerifyKey</Name></Step><Step><Name>Q-EnforceQuota</Name></Step></Request><Response/></PreFlow>
  <Flows>
    <Flow name="translate">
      <Request><Step><Name>AM-BuildTranslateRequest</Name></Step></Request>
      <Response><Step><Name>AM-BuildTranslateResponse</Name></Step><Step><Name>ML-LogTranslation</Name></Step></Response>
      <Condition>(proxy.pathsuffix MatchesPath "/") and (request.verb = "POST")</Condition>
    </Flow>
    <Flow name="getLanguages">
      <Request><Step><Name>AM-BuildLanguagesRequest</Name></Step></Request>
      <Response><Step><Name>JS-BuildLanguagesResponse</Name></Step></Response>
      <Condition>(proxy.pathsuffix MatchesPath "/languages")</Condition>
    </Flow>
  </Flows>
  <PostFlow name="PostFlow"><Request/><Response/></PostFlow>
  <HTTPProxyConnection><BasePath>/translate/v1</BasePath></HTTPProxyConnection>
  <RouteRule name="default"><TargetEndpoint>default</TargetEndpoint></RouteRule>
</ProxyEndpoint>
XML
cat > "$WORK/apiproxy/targets/default.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<TargetEndpoint name="default">
  <FaultRules>
    <FaultRule name="BuildErrorResponse">
      <Step><Name>AM-BuildErrorResponse</Name></Step>
      <Condition>(fault.name = "ErrorResponseCode")</Condition>
    </FaultRule>
  </FaultRules>
  <PreFlow name="PreFlow"><Request/><Response/></PreFlow>
  <Flows/>
  <PostFlow name="PostFlow"><Request/><Response/></PostFlow>
  <HTTPTargetConnection>
    <URL>https://translation.googleapis.com/language/translate/v2</URL>
    <Authentication><GoogleAccessToken><Scope>https://www.googleapis.com/auth/cloud-translation</Scope></GoogleAccessToken></Authentication>
  </HTTPTargetConnection>
</TargetEndpoint>
XML
printf 'output=es\ncaller=en\n' > "$WORK/apiproxy/resources/properties/language.properties"
cat > "$WORK/apiproxy/resources/jsc/JS-BuildLanguagesResponse.js" <<'JS'
var payload = context.getVariable('response.content');
var payloadObj = JSON.parse(payload);
var newPayload = JSON.stringify(payloadObj.data.languages);
context.setVariable('response.content', newPayload);
JS
cat > "$WORK/apiproxy/policies/AM-BuildTranslateRequest.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage name="AM-BuildTranslateRequest">
  <AssignVariable><Name>text</Name><Template>{jsonPath('$.text',request.content)}</Template></AssignVariable>
  <AssignVariable><Name>language</Name><Template>{firstnonnull(request.queryparam.lang,propertyset.language.output)}</Template></AssignVariable>
  <Set><Payload contentType="application/json">{"q":"{text}","target":"{language}"}</Payload></Set>
  <AssignTo createNew="false" type="request"/>
</AssignMessage>
XML
cat > "$WORK/apiproxy/policies/AM-BuildTranslateResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage name="AM-BuildTranslateResponse">
  <AssignVariable><Name>translated</Name><Template>{jsonPath('$.data.translations[0].translatedText',response.content)}</Template></AssignVariable>
  <Set><Payload contentType="application/json">{"translated":"{translated}"}</Payload></Set>
  <AssignTo createNew="true" type="response"/>
</AssignMessage>
XML
cat > "$WORK/apiproxy/policies/AM-BuildLanguagesRequest.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage name="AM-BuildLanguagesRequest">
  <Set>
    <Verb>POST</Verb>
    <Headers><Header name="Content-Type">application/json</Header></Headers>
    <Payload contentType="application/json">{"target":"{propertyset.language.caller}"}</Payload>
  </Set>
  <AssignTo createNew="true" type="request"/>
</AssignMessage>
XML
cat > "$WORK/apiproxy/policies/JS-BuildLanguagesResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Javascript name="JS-BuildLanguagesResponse"><ResourceURL>jsc://JS-BuildLanguagesResponse.js</ResourceURL></Javascript>
XML
cat > "$WORK/apiproxy/policies/VA-VerifyKey.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<VerifyAPIKey name="VA-VerifyKey"><APIKey ref="request.header.Key"/></VerifyAPIKey>
XML
cat > "$WORK/apiproxy/policies/Q-EnforceQuota.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Quota name="Q-EnforceQuota" type="calendar">
  <Identifier ref="verifyapikey.VA-VerifyKey.client_id"/>
  <UseQuotaConfigInAPIProduct stepName="VA-VerifyKey"><DefaultConfig><Allow>5</Allow><Interval>1</Interval><TimeUnit>hour</TimeUnit></DefaultConfig></UseQuotaConfigInAPIProduct>
  <Distributed>true</Distributed>
  <Synchronous>true</Synchronous>
  <StartTime>2026-01-01 00:00:00</StartTime>
</Quota>
XML
cat > "$WORK/apiproxy/policies/ML-LogTranslation.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<MessageLogging name="ML-LogTranslation">
  <CloudLogging>
    <LogName>projects/{organization.name}/logs/translate</LogName>
    <Message contentType="text/plain">{language}|{text}|{translated}</Message>
  </CloudLogging>
</MessageLogging>
XML
cat > "$WORK/apiproxy/policies/AM-BuildErrorResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage name="AM-BuildErrorResponse">
  <Set><Payload contentType="application/json">{ "error": "Invalid request. Verify the lang query parameter." }</Payload></Set>
  <AssignTo createNew="true" type="response"/>
</AssignMessage>
XML

# ---------- Resume check / import + deploy ----------
NEED_POLICIES="AM-BuildTranslateRequest AM-BuildTranslateResponse AM-BuildLanguagesRequest JS-BuildLanguagesResponse VA-VerifyKey Q-EnforceQuota ML-LogTranslation AM-BuildErrorResponse"
SKIP_DEPLOY=0
LATEST=$(api GET "/organizations/$PROJECT_ID/apis/translate-v1" | python3 -c "import json,sys; d=json.load(sys.stdin); r=d.get('revision',[]); print(r[-1] if r else '')" 2>/dev/null)
if [ -n "$LATEST" ]; then
  HAVE=$(api GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$LATEST/policies" | python3 -c "import json,sys; print(' '.join(json.load(sys.stdin)))" 2>/dev/null)
  DEP=$(api GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/deployments" | python3 -c "import json,sys; d=json.load(sys.stdin); print(' '.join(x.get('revision','')+':'+x.get('state','') for x in d.get('deployments',[])))" 2>/dev/null)
  echo "Existing revision=$LATEST policies=[$HAVE] deployments=[$DEP]"
  OK=1; for p in $NEED_POLICIES; do echo "$HAVE" | grep -qw "$p" || OK=0; done
  if [ "$OK" = 1 ] && echo "$DEP" | grep -q "$LATEST:READY"; then echo "RESUME: revision $LATEST already deployed READY with all policies; skipping import/deploy"; SKIP_DEPLOY=1; REV=$LATEST; fi
fi
if [ "$SKIP_DEPLOY" = 0 ]; then
  (cd "$WORK" && zip -qr bundle.zip apiproxy)
  echo "Importing translate-v1 bundle via REST..."
  IMP=$(curl -s -X POST -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/zip" --data-binary @"$WORK/bundle.zip" "https://apigee.googleapis.com/v1/organizations/$PROJECT_ID/apis?action=import&name=translate-v1")
  REV=$(echo "$IMP" | python3 -c "import json,sys; print(json.load(sys.stdin).get('revision',''))" 2>/dev/null)
  [ -z "$REV" ] && { echo "IMPORT FAILED: $IMP"; exit 1; }
  echo "Imported revision=$REV"
  echo "Deploying to $ENV_NAME with service account $SA ..."
  DEPOUT=$(api POST "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments?override=true" "{\"serviceAccount\":\"$SA\"}")
  echo "$DEPOUT" | head -c 500; echo
  START=$(date +%s)
  while :; do
    ST=$(api GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments" | python3 -c "import json,sys; d=json.load(sys.stdin); print(' '.join(x.get('state','') for x in d.get('deployments',[])))" 2>/dev/null)
    ELAPSED=$(( $(date +%s)-START )); echo " deployment state=[$ST] elapsed=${ELAPSED}s"
    echo "$ST" | grep -qw READY && break
    [ "$ELAPSED" -ge 600 ] && { echo "TIMEOUT deployment; diagnostics:"; api GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments"; exit 1; }
    sleep 10
  done
fi

# ---------- Task 3: product / developer / app ----------
PROD_JSON='{"name":"translate-product","displayName":"translate-product","approvalType":"auto","attributes":[{"name":"access","value":"public"}],"environments":["eval"],"operationGroup":{"operationConfigType":"proxy","operationConfigs":[{"apiSource":"translate-v1","operations":[{"resource":"/","methods":["GET","POST"],"quota":{"limit":"10","interval":"1","timeUnit":"minute"}}],"quota":{"limit":"10","interval":"1","timeUnit":"minute"}}]},"quotaCounterScope":"PROXY"}'
if api GET "/organizations/$PROJECT_ID/apiproducts/translate-product" | grep -q '"name": "translate-product"'; then
  echo "translate-product exists; updating"; api PUT "/organizations/$PROJECT_ID/apiproducts/translate-product" "$PROD_JSON" >/dev/null
else
  api POST "/organizations/$PROJECT_ID/apiproducts" "$PROD_JSON" >/dev/null && echo "translate-product created"
fi
api GET "/organizations/$PROJECT_ID/apiproducts/translate-product" | python3 -c "import json,sys; d=json.load(sys.stdin); print('product read-back:', d.get('name'), d.get('environments'), d.get('operationGroup'))"
DEV_JSON='{"email":"joe@example.com","firstName":"Joe","lastName":"Example","userName":"joeexample"}'
api POST "/organizations/$PROJECT_ID/developers" "$DEV_JSON" | grep -qi "already exists\|joe@example.com" && echo "developer joe@example.com ready"
APP_JSON='{"name":"translate-app","apiProducts":["translate-product"]}'
APPOUT=$(api POST "/organizations/$PROJECT_ID/developers/joe@example.com/apps" "$APP_JSON")
KEY=$(api GET "/organizations/$PROJECT_ID/developers/joe@example.com/apps/translate-app" | python3 -c "
import json,sys; d=json.load(sys.stdin)
for c in d.get('credentials',[]):
    if 'translate-product' in [p.get('apiproduct') for p in c.get('apiProducts',[])]: print(c['consumerKey']); break
else:
    print(d.get('credentials',[{}])[0].get('consumerKey',''))" 2>/dev/null)
[ -z "$KEY" ] && { echo "ERROR: no API key for translate-app. App response: $APPOUT"; exit 1; }
echo "KEY=$KEY  (copy this; panel value for tests)"

# ---------- Test via apigeex-test-vm (runtime zone) ----------
TEST_ZONE=$(gcloud compute instances list --filter="name=('apigeex-test-vm')" --format="value(zone)")
[ -z "$TEST_ZONE" ] && { echo "ERROR: apigeex-test-vm not found in runtime instance list"; gcloud compute instances list; exit 1; }
echo "TEST_VM_ZONE=$TEST_ZONE"
vm_curl() { # $1 = remote curl args string
  gcloud compute ssh apigeex-test-vm --zone="$TEST_ZONE" --tunnel-through-iap --force-key-file-overwrite --command="curl -s -k -w '\nHTTP:%{http_code}' $1" 2>/dev/null
}
echo "Polling real route POST /translate/v1?lang=de with valid Key (bounded 10m; 502=retry, 401/403=key/IAM, app404=serving wrong path)..."
START=$(date +%s)
while :; do
  OUT=$(vm_curl "-X POST 'https://eval.example.com/translate/v1?lang=de' -H 'Content-Type: application/json' -H 'Key: $KEY' -d '{\"text\":\"Hello world!\"}'")
  CODE=$(echo "$OUT" | sed -n 's/.*HTTP://p' | tail -1); BODY=$(echo "$OUT" | sed '$d')
  CLS=$(classify_http "${CODE:-000}" "$BODY"); ELAPSED=$(( $(date +%s)-START ))
  echo " code=${CODE:-000} class=$CLS elapsed=${ELAPSED}s body=$(echo "$BODY"|head -c 160)"
  [ "$CLS" = PASS ] && break
  if [ "$CLS" = IAM ]; then echo "DIAGNOSTIC: 401/403 = API key/IAM block, not app down. Check KEY/product association above."; fi
  [ "$ELAPSED" -ge 600 ] && { echo "TIMEOUT readiness. Last body: $BODY"; echo "Deployments:"; api GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/deployments"; exit 1; }
  sleep 15
done
echo "--- Negative/positive checks ---"
echo "No key (expect 401):"; vm_curl "-X POST 'https://eval.example.com/translate/v1?lang=de' -H 'Content-Type: application/json' -d '{\"text\":\"Hello world!\"}'" | tail -3
echo "Languages (expect JSON array):"; vm_curl "-X GET 'https://eval.example.com/translate/v1/languages' -H 'Key: $KEY'" | head -c 400; echo
echo "Default lang es:"; vm_curl "-X POST 'https://eval.example.com/translate/v1' -H 'Content-Type: application/json' -H 'Key: $KEY' -d '{\"text\":\"Hello world!\"}'" | tail -3
echo "Invalid lang (expect rewritten error):"; vm_curl "-X POST 'https://eval.example.com/translate/v1?lang=invalid' -H 'Content-Type: application/json' -H 'Key: $KEY' -d '{\"text\":\"Hello world!\"}'" | tail -3
echo "Log check (delay possible): gcloud logging read 'logName : \"translate\"' --limit=5"
gcloud logging read 'logName : "translate"' --limit=5 --format="value(textPayload)" 2>/dev/null | head -5 || echo "WARN: log not visible yet (short delay); rerun logging read in a minute"
echo "=== DONE marker=$MARKER revision=$REV KEY=$KEY ==="
echo "Now click Check my progress for Tasks 1-5."
