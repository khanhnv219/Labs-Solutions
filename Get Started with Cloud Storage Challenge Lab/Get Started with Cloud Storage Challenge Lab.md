# Implement Cloud Storage and Data Protection Solutions: Challenge Lab || [ARC111](https://www.skills.google/focuses/62706?parent=catalog) ||

Version marker: `fix1-2026-12-14` (gsutil migrated to `gcloud storage`, with a Cloud Storage REST API fallback when the installed gcloud lacks a needed flag).

## Before you run: copy these from your lab panel

The script prompts for each value below (no defaults). Project ID and region are auto-detected from `gcloud config` and printed; the student email (Form 2 only) is auto-detected from the gcloud account.

1. **Form number** — from the **Form ID** in the lab instructions (`form-1`, `form-2` or `form-3` → enter `1`, `2` or `3`).
2. **Bucket1, Bucket2, Bucket3** — the three bucket names shown on the left side of the lab instructions.
3. **Task 1 storage class** — the exact class word in Task 1 (Coldline, Nearline, Standard or Archive). Older lab versions assigned different classes per form, so the script asks instead of assuming.

You can also preset the buckets instead of typing them:

```
export BUCKET_1=
export BUCKET_2=
export BUCKET_3=
```

## Run the following commands in CloudShell

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/4b8ac007c0de16f94fb3b5206a4a716369fa4e60/Get%20Started%20with%20Cloud%20Storage%20Challenge%20Lab/arc111.sh
grep -n "fix1-2026-12-14" arc111.sh
chmod +x arc111.sh
./arc111.sh
```

The `grep` must print the `fix1-2026-12-14` marker lines before you run the script. If it prints nothing, you downloaded a stale copy — delete `arc111.sh` and repeat the `curl`.

## What the script does (per form)

The script lists the buckets in the project first, validates the pre-created Bucket2/Bucket3 at runtime (waiting up to ~2 minutes while lab provisioning catches up), reads back every setting it changes, and runs straight through with **no pauses**. Reruns are resume-safe: steps already in their finished state are detected and skipped.

| Form | Task 1 | Task 2 | Task 3 |
| --- | --- | --- | --- |
| form-1 | Create Bucket1 with the Task 1 storage class (Coldline in the current lab text) | Add a 30-second retention policy to pre-created Bucket2 | Upload `sample.txt` ("Awesome Lab") to pre-created Bucket3 |
| form-2 | Create Bucket1 with the Task 1 storage class | On pre-created Bucket2: disable uniform bucket-level access, grant your student account bucket ACL OWNER, replace `sample.txt` with "Awesome Lab" and grant allUsers READER on the object | Add label `key=value` to pre-created Bucket3 |
| form-3 | Create Bucket1 with the Task 1 storage class | Write the edited sample content into pre-created Bucket2 (`sample.txt`) | Set the default storage class of pre-created Bucket3 to ARCHIVE |

Notes on variants: this lab randomises tasks by Form ID, and older versions assigned different Task 1 storage classes to the same form number. The script therefore prompts for the Task 1 class word from your own task text and supports all three forms side by side; new variants should be added alongside, not replace these.

The Form 2 `sample.txt` delete is part of Task 2 itself and the file is re-uploaded immediately, so the script does not pause before it. If the replaced, public `sample.txt` is already in place, a rerun skips the delete/re-upload entirely.

## After the script finishes

Click **Check my progress** for Tasks 1–3. If a task stays red:

- Rerun `./arc111.sh` with the same answers (resume-safe; finished steps are skipped and every setting is read back).
- If the script reports a pre-created bucket was not found, the lab resources were still provisioning: refresh the lab page, wait a few minutes, confirm the bucket names in the left panel, then rerun.
- If a public-access grant fails in Form 2, the script relaxes public access prevention on Bucket2 once and retries; check the read-back lines in the output before reporting an issue.
- Report issues with your **Form ID** and **Task Number**, plus the script output.

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*
