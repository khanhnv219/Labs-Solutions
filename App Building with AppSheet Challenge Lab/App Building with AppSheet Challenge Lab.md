# App Building with AppSheet: Challenge Lab || ARC105 ||

> **Manual GUI lab — no script.** AppSheet has no CLI path; you drive the web UI yourself.
> Marker: `fix1-2026-12-14` · Estimated time: **30–45 min** · Credits: No cost
> Lab page: https://www.skills.google/focuses/61472?parent=catalog (Manual Last Updated February 6, 2026)

## Before you start

1. Open the lab in an **Incognito** window, click **Start Lab**, and sign in with the **student account** from the Lab Details pane only.
2. Checkpoint order is strict: Task 1 → 2 → 3 → 4. Click **Check my progress** after each task and do not move on until it turns green (Tasks 3–4 have known grader flakiness — see pitfalls).

## Task 1. Create a new AppSheet app (~10 min)

1. In the lab instructions, click the **companies** sheet link. It opens in Google Sheets signed in as the student account.
2. If Sheets shows a banner/button to make a copy, make the copy and work in **your copy** (the app must point at a sheet your student account can edit). Confirm the sheet tab is named `companies`.
3. In Sheets, go to **Extensions → AppSheet → Create an app**. AppSheet opens and builds an app from the sheet.
   - Alternative route: go to appsheet.com → **Create → App → Start with existing data** → Google Sheets → pick the companies sheet.
4. In AppSheet, click the app name (top-left) / **Info → Properties** and set **App name** to exactly:
   - `Company Details`
5. Click **Save** (top-right) and wait until saving finishes.
6. Click **Check my progress** (Task 1).

**Pitfalls:** App name must be exactly `Company Details` (case-sensitive). If AppSheet created the app from the original template sheet instead of your copy, Task 2 writes will fail — check **Data → companies → Source** points at your copied spreadsheet; if not, delete the app and recreate it from your copy.

## Task 2. Add a new company (~5 min)

1. In AppSheet, use the **preview pane** on the right side of the editor.
2. Click the **+** (Add) button in the preview.
3. Fill the form exactly:
   | Attribute | Value |
   |---|---|
   | ID | `11` |
   | Company Name | `Cymbal Austin` |
   | Business Address | `500 W 2nd St, Austin, TX 78701` |
   Leave every other attribute blank.
4. Click **Save** in the form. Wait for the sync indicator to finish.
5. Verify: open the companies sheet — a new row with ID 11 must be there.
6. Click **Check my progress** (Task 2).

**Pitfalls:** Add the row through the app preview, not by typing into the sheet (the checker wants the app-driven write path to work). If the row appears in the preview but not the sheet, wait 1–2 minutes for sync, then refresh the sheet.

## Task 3. Update and regenerate your app's data structure (~10 min)

> ⚠️ Known grader flakiness: many learners report Task 3 failing even when everything looks right. Follow the order below exactly, and use the retry ladder before assuming you did something wrong.

1. Open the **companies** Google Sheet (your copy — the one the app uses).
2. Click cell **G1** and type the header exactly:
   - `Website`
   No trailing spaces. Do not add values in column G yet.
3. Return to AppSheet → **Data** (left nav) → table **companies**.
4. Regenerate the structure: click the **⋮ (three-dot) menu** on the companies table (or the **Regenerate** button shown when AppSheet detects the schema change) → **Regenerate Structure** → confirm.
5. After regeneration, find the new **Website** column in the column list and set its **Type** to:
   - `Url`
6. Click **Save** (top-right) and wait for saving + sync to complete.
7. Verify: the companies table now shows **8 columns**, and Website has type `Url`.
8. Click **Check my progress** (Task 3).

**Retry ladder if Task 3 stays red:**
1. Wait 2 minutes and click **Check my progress** again (checker lag is common).
2. Refresh the AppSheet editor tab, confirm Website still shows type `Url`, click **Save** again, re-check.
3. Regenerate the structure **again** (Data → companies → ⋮ → Regenerate Structure), re-set type `Url` if it reset, Save, re-check.
4. Confirm you edited the **copied** sheet the app points to (Data → companies → Source), not the original template. Editing the wrong sheet is the #1 silent failure.
5. Confirm G1 is exactly `Website` — no extra spaces, correct sheet tab (`companies`).
6. If still red after two regenerations, finish Task 4 anyway, then come back and re-check Task 3 (deploying sometimes flushes the state the checker reads). If it never turns green, end the lab and restart fresh — a restarted instance usually passes; budget a second 30 min.

## Task 4. Deploy and test your app (~10 min)

1. In AppSheet, click **Manage** (left nav) → **Deploy** tab.
2. Run the deployment check if offered (**Run deployment check**), fix anything it flags as an error, then click **Move app to deployed state** (deploy the app).
3. Open the **deployed** app in the browser: use the browser link shown on the Deploy/Share page (or **Share → copy the app link** and open it in a new tab). You must test in the deployed browser app, **not** the editor preview.
4. In the deployed app, click **+** (Add) and enter exactly:
   | Attribute | Value |
   |---|---|
   | ID | `12` |
   | Company Name | `Cymbal Houston` |
   | Business Address | `3663 Washington Ave, Houston, TX 77007` |
   | Website | `cymbal-houston.com` |
   Leave every other attribute blank.
5. Click **Save**, wait for sync.
6. Verify: the companies sheet now has the ID 12 row with the Website value in column G.
7. Click **Check my progress** (Task 4).

**Pitfalls:** Adding ID 12 in the editor preview instead of the deployed browser app is the most common Task 4 failure. If the Website field does not appear in the deployed form, Task 3's regeneration did not propagate — go back, regenerate, Save, redeploy, then add the row. If Task 4 stays red: confirm the app status shows **Deployed**, confirm the ID 12 row is in the sheet, wait 2 minutes, re-check; if needed, delete the ID 12 row in the app and re-add it in the deployed app.

## Finish

All four checkpoints green = 100%. End the lab. Badge confirmation follows the usual rule: profile/mail, not just the lab score screen.
