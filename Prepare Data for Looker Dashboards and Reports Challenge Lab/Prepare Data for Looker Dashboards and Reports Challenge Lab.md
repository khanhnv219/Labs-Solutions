# Prepare Data for Looker Dashboards and Reports: Challenge Lab || GSP346

Lab: https://www.skills.google/course_templates/628/labs/693310
(focuses/18116, course template 628). Manual last updated 2025-12-10.

> **fix2-2026-12-12** — Look #4: exact field path for the single
> **Flights → Dimensions → Origin and Destination** dimension, plus a
> warning not to substitute Flights Details Origin + Destination codes.
>
> **fix1-2026-12-12** — previous version left `YOUR LIMIT` / `NAME YOUR
> LOOK` / `YOUR DASHBOARD NAME` unresolved and had a wrong Task 3 flow.
> Those values are **randomised per lab instance** (public lab text shows
> them blank; one public instance used top 10 / top 10 / top 9 and
> dashboard `Plane and Helicopter Rental Hub Details`, other instances
> report e.g. top 7 or top 10 for Look #4 and `...Hub Data`). Always read
> the numbers/name off **your** lab page after Start Lab.
>
> This is a **Looker-UI-only** lab — no GCP project, no Cloud Shell,
> nothing for `gcloud` to create. `gsp346.sh` in this folder is an
> interactive checklist helper (run it in any terminal beside Looker):
> it prompts for your instance's top-N values + dashboard name, prints
> the exact Look titles, then walks each task with pauses. It never asks
> for your Looker password.

## Setup

1. **Start Lab** → **Open Looker**.
2. Log in with the Lab Details **Username / Password** in the
   **Email / Password** fields. Do not use your Skills/Google account.
3. Note from your lab page: Look #1 top-N, Look #2 top-N, Look #4 row
   limit, and the Task 2 dashboard name. Titles follow the pattern:
   - `Top <N1> Cities With Most Heliports`
   - `Facility Type Breakdown for Top <N2> States`
   - `Top <N4> Airports With Smallest Average Distance`
   - Dashboard e.g. `Plane and Helicopter Rental Hub Details`

Run the helper (optional but recommended):

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Prepare%20Data%20for%20Looker%20Dashboards%20and%20Reports%20Challenge%20Lab/gsp346.sh
grep -m1 "fix2-2026-12-12" gsp346.sh   # verify new version (raw cache!)
chmod +x gsp346.sh && ./gsp346.sh
```

## Task 1. Create Looks

### Look #1: Most heliports by state — `Top <N1> Cities With Most Heliports`

1. **Explore** → **FAA** → **Airports**.
2. Dimensions: **City**, **State**. Measures: **Count**.
3. Filter button next to **Facility Type** → is equal to `HELIPORT`
   (filter only — Facility Type must not be a column).
4. Row limit = `<N1>`, **Run**.
5. Click **Airports Count** header until **descending** (largest first;
   clicking cycles asc/desc/none — verify visually).
6. Visualization = **Table**, Run. Gear (next to Run) → **Save → As a
   Look**, exact title above, save to My folder.

### Look #2: Facility type breakdown — `Facility Type Breakdown for Top <N2> States`

1. Fresh **Explore** → **FAA** → **Airports**.
2. Dimensions: **State**. Measures: **Count**.
3. **Pivot** button next to **Facility Type** (pivot, not filter).
4. Row limit = `<N2>`, Run.
5. Sort **Airports Count descending** (click a count header under a
   facility-type pivot column; confirm biggest counts in first row).
6. Visualization = **Table**, Run. Gear → Save → As a Look, exact title.

### Look #3: Percentage cancelled — `States and Cities with Highest Percentage of Cancellations: Flights over 10,000`

1. **Explore** → **FAA** → **Flights**.
2. **Aircraft Origin** dimensions: **City**, **State**.
3. **Flights Details** measures: **Cancelled Count**; **Flights**
   measures: **Count**.
4. Filter on **Flights Count** → is greater than `10000`. Run.
5. **Custom Fields → + Add → Table Calculation**:
   - Expression: `${flights.cancelled_count}/${flights.count}`
   - Name: `Percentage of Flights Cancelled`
   - Formatting: **Percent (3)** (required for grading)
6. Sort **Percentage of Flights Cancelled descending**.
7. Hide both helpers: hover **Flights Count** header → gear → **Hide
   from Visualization**; same for **Cancelled Count**. Exactly 3 visible
   columns remain.
8. Visualization = **Table**, Run. Gear → Save → As a Look, exact title.

### Look #4: Smallest average distance — `Top <N4> Airports With Smallest Average Distance`

1. **Explore** → **FAA** → **Flights**.
2. In the **All Fields** panel, open the **Flights** group →
   **Dimensions** → **Origin and Destination**. This is a *single*
   dimension that shows full route names, e.g.
   `SPOKANE INTL to FAIRCHILD AFB`. If you cannot see it, search
   `Origin and Destination` in the field picker and pick the result
   under the **Flights** group.
   - ⚠️ Do **NOT** use **Flights Details → Origin** plus
     **Flights Details → Destination** instead. Those two separate
     dimensions show airport codes (e.g. `GEG` / `SKA`), and the
     grader checks the query fields — the Look fails even when the
     Average Distance values happen to match.
3. **Custom Fields → + Add → Custom Measure**:
   - Field to measure: **Distance** (select the field; don't type
     "Average Distance" as free text)
   - Type: **Average**, Name: `Average Distance (Miles)` → Save.
4. Filter **Average Distance (Miles)** is greater than `0`.
5. Sort it **ascending** (smallest first). Row limit = `<N4>` from
   *your* instance title (e.g. `Top 8 ...` → row limit `8`). The lab's
   sample image may show 10 rows because it came from a Top 10
   instance — your row limit follows your instance's N, not the image.
6. Visualization = **Table**, Run (2 visible columns:
   **Origin and Destination** | **Average Distance (Miles)**). Gear →
   Save → As a Look, exact title. Keep only **one** Look with this
   title: overwrite/re-save the existing one, and delete any older
   duplicate (especially a wrong one built from Flights Details
   Origin/Destination codes).

**▶ Check my progress: Create Looks**

## Task 2. Merge results — `Busiest, Major Joint-Use Airports with Control Towers`

Primary query:

1. **Explore** → **FAA** → **Flights**.
2. **Aircraft Origin**: **City**, **State**, **Code**; **Flights**
   measures: **Count**. Row limit `10`, sort **Flights Count
   descending**, Run.

Merge:

3. Gear/settings (top-right of Explore) → **Merge Results** → choose
   **Airports**; add **City**, **State**, **Code**.
4. Three filters in this Airports source query, all **Yes**:
   **Control Tower (Yes / No)**, **Is Major (Yes / No)**,
   **Joint Use (Yes / No)**.
5. Run source query → **Save** (merge). Verify merge keys:
   Aircraft Origin City↔Airports City, State↔State, Code↔Code.
6. Run merged results, Visualization = **Bar**, Run.
7. Gear → **Save to Dashboard**: Title
   `Busiest, Major Joint-Use Airports with Control Towers`, **New
   Dashboard** named exactly as on your lab page (e.g.
   `Plane and Helicopter Rental Hub Details`) → Save to Dashboard.

**▶ Check my progress: Merge Results**

## Task 3. Save looks to a dashboard

For **each** of the four Looks: **Folders → My folder** → open the Look
→ gear → **Save → To an existing dashboard** → select your Task 2
dashboard → **Add Look to Dashboard**.

Then open the dashboard and verify **5 tiles**: the 4 Looks + the merged
bar chart, exactly one of each (remove duplicate tiles in Edit mode if
you added one twice — duplicates can fail the grader).

**▶ Check my progress: Save Looks to a Dashboard**

## Troubleshooting (grader is picky; reviews report false failures)

- Exact titles incl. your instance's N; no extra spaces.
- Sort direction actually applied before saving (re-open the Look and
  check first row), row limits set, Table viz for Looks, Bar for merged.
- Look #2: Facility Type is a **pivot**; Look #1: it is only a filter.
- Look #3: Percent (3), both count columns hidden, filter `>10000`.
- Look #4: dimension is the single **Flights → Origin and
  Destination** (full names), *not* Flights Details Origin +
  Destination (codes); custom measure is **Average of Distance**,
  named `Average Distance (Miles)`, filter `>0`, ascending, row
  limit = your instance's N.
- If a Look already exists with the right title, edit/re-save it instead
  of creating a second copy.
