# Prepare Data for ML APIs on Google Cloud: Challenge Lab || [GSP323](https://www.skills.google/focuses/11044?parent=catalog) ||

Version: `fix11-2026-12-18` — aligned with the current lab text (Manual Last Updated August 17, 2026): inputs under `gs://spls/gsp323`, Managed Apache Spark `SparkPageRank`, Speech-to-Text `task3.flac`, Natural Language Odin sentence.

## Panel values (script prompts for the randomised ones)

Project ID and region are auto-detected and printed. The script then prompts (validated, no defaults) for the values your lab instance assigns — copy each one from your task text:

| Prompt | Copy from |
|---|---|
| BigQuery dataset name | Task 1: "Create a BigQuery dataset called …" |
| BigQuery table name | Task 1: "with a table called …" |
| Cloud Storage bucket name | Task 1: "Create a Cloud Storage Bucket called …" (name only, no `gs://`) |
| Spark cluster name | Task 2 if your text names one; otherwise type `gsp323-cluster` |
| Task 3 upload destination | Task 3: "upload the resulting file to: …" (full `gs://…` URI) |
| Task 4 upload destination | Task 4: "upload the resulting file to: …" (full `gs://…` URI) |

Fixed values hardcoded from the lab text: `gs://spls/gsp323/lab.csv`, `lab.schema`, `lab.js` (UDF `transform`), worker `e2-standard-2`, Spark class `org.apache.spark.examples.SparkPageRank`, jar `file:///usr/lib/spark/examples/jars/spark-examples.jar`, argument `/data.txt`, `gs://spls/gsp323/task3.flac`, the Odin sentence.

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Prepare%20Data%20for%20ML%20APIs%20on%20Google%20Cloud%20Challenge%20Lab/gsp323.sh" -o gsp323.sh
grep -q "fix11-2026-12-18" gsp323.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp323.sh
./gsp323.sh
```

## Task mapping

| Lab task | Script behaviour |
|---|---|
| Setup | Check-first APIs (warn-continue), verifies/adds `storage.admin` on the compute SA |
| 1. Dataflow | Creates dataset/table (schema file used exactly as downloaded from `gs://spls/gsp323/lab.schema`) and bucket if absent; launches `GCS_Text_to_BigQuery` with the lab parameters (CLI checked at runtime, REST `templates:launch` fallback), bounded poll to `JOB_STATE_DONE` with diagnostics, verifies table rows > 0; skips on rerun when a DONE job + rows already exist |
| 2. Managed Spark | Lists clusters first, creates `n2d-standard-2` master/workers (2 workers, 100 GB, external IPs allowed), polls RUNNING, SSHes to the runtime-discovered master for `hdfs dfs -cp gs://spls/gsp323/data.txt /data.txt` (bounded retries), submits `SparkPageRank` (max-failures flag when the CLI supports it), polls to `DONE` |
| 3. Speech-to-Text | Creates/reuses an API key (CLI or REST, key never printed), `speech:recognize` on `task3.flac` (FLAC, en-US), verifies a transcript exists, uploads with `Content-Type: application/json` and reads the content type back |
| 4. Natural Language | `analyze-entities` on the Odin sentence (`gcloud ml language --format=json`, REST fallback), verifies the `Odin` entity, uploads with `Content-Type: application/json` and reads it back |

## Pause / manual steps

- No pauses. The only manual input is the six panel prompts at the start.
- Resume-safe: rerunning skips finished Dataflow/Spark jobs and reuses dataset/table/bucket/cluster/API key.

## Unverified (needs a live lab session)

- Exact panel wording for dataset/table/bucket/cluster/upload values in your instance (public page templates them out; script prompts with copy-from-task instructions).
- Dataflow template path `gs://dataflow-templates-$REGION/latest/GCS_Text_to_BigQuery` and `--format='value(job.id)'` in the lab CLI version (job state is polled and printed either way).
- Whether the checker requires the Spark cluster name from the panel or accepts any name (script prompts so a panel name can be entered).
- `gcloud ml language` availability (REST fallback covers its absence); SSH reachability of the Spark master (script retries, then prints the manual HDFS command).

## fix11-2026-12-18 notes (live lab text)

- The lab names NO Dataproc cluster: Task 2's hint uses the `$DATAPROC_CLUSTER`
  placeholder. Use `gsp323-cluster` (script default) or any valid name.
- Task 3/4 upload destinations end in `.result` and must be used verbatim;
  fix4 wrongly appended `/speech-result.json`. fix5 uses the URI as given
  and repairs a mis-normalised saved value.
- Cluster create flags aligned to the lab hint: image 2.2-debian12,
  pd-standard boot disks, num-masters=1, max-idle=15m.

## fix11-2026-12-18 notes (live error)

- `lab.schema` wraps the field list as `{"BigQuery Schema": [...]}` (the
  Dataflow template's JSONPath format). `bq mk` rejects the wrapper
  ("Table schemas must be specified as JSON lists"), so the script unwraps
  a bare list into `table-schema.json` for table creation and keeps the
  original file for the Dataflow job. The schema-verify parser reads the
  same wrapper key.

## fix11-2026-12-18 notes (live)

- The lab hint's Edit-as-text schema (16 fields) differs from `lab.schema`
  (12 fields, firstname/surname, registered TIMESTAMP). The Dataflow
  template loads with `lab.schema`, so the table must carry its 12 fields.
  fix7 drops and recreates an EMPTY mismatched table; a non-empty mismatch
  still stops for a manual decision.

## fix11-2026-12-18 notes

- Cluster idle flag gated by CLI help (`--delete-max-idle` on current
  gcloud, `--max-idle` on older builds); cluster ensure loop handles
  DELETING/STOPPED/ERROR and wrong-shape clusters; Speech call retries
  while the API key propagates; Dataflow resubmit gate reads ERROR
  messages; diagnostics filter warning noise (err_tail).

## fix11-2026-12-18 notes (live hang)

- First `gcloud compute ssh` from a fresh Cloud Shell blocks on interactive
  SSH key generation prompts (create ~/.ssh? passphrase?) and hangs a
  script silently. The HDFS copy now runs `gcloud --quiet` with
  BatchMode/ConnectTimeout/StrictHostKeyChecking=no and a 240s timeout
  per attempt.

## fix11-2026-12-18 notes (live)

- Current gcloud refuses unrestricted API keys; the key is now created
  with `--api-target` restrictions for speech.googleapis.com and
  language.googleapis.com (REST fallback carries the same restrictions).

## fix11-2026-12-18 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix11-2026-12-18`) is the version guard.
