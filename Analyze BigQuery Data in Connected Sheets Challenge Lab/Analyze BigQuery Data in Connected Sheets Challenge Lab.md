# Analyze BigQuery Data in Connected Sheets: Challenge Lab || ARC103 ||

> **Manual GUI lab — no script.** Everything happens in the Google Sheets / Connected Sheets web UI.
> Marker: `fix1-2026-12-14` · Estimated time: **30–45 min** · Credits: No cost
> Lab page: https://www.skills.google/focuses/60443?parent=catalog (Manual Last Updated March 14, 2024)

## Before you start

1. Open the lab in an **Incognito** window, click **Start Lab**.
2. From the Lab Details pane, copy your **student username/password** and note the **Project ID** (it looks like `qwiklabs-gcp-00-xxxxxxxxxxxx` — copy YOUR instance value from the panel; do not reuse anyone else's).
3. Checkpoint order: Task 1 → 2 → 3 → 4 → 5. Click **Check my progress** after each task.

## Task 1. Open Google Sheets and connect to a BigQuery dataset (~5 min)

1. Open Google Sheets (sheets.google.com) signed in with the student account, and create a **Blank** spreadsheet.
2. In the blank sheet: **Data → Data connectors → Connect to BigQuery** (in some UIs: **Data → Data connectors → BigQuery**).
3. Choose your lab project (the Project ID from the panel) → **Public datasets** → **new_york_taxi_trips** → table **tlc_yellow_trips_2022**.
4. Click **Connect**. A Connected Sheets tab named `tlc_yellow_trips_2022` appears with a preview of the BigQuery data.
5. (No separate checkpoint button for Task 1 on some versions — the connection is verified through Task 2's check.)

**Pitfalls:** If the project list is empty, you are signed in with the wrong account — switch to the student account. Connected Sheets previews only ~500 rows; that is normal, formulas still run against the full BigQuery table.

## Task 2. Use a formula to count rows that meet a specific criteria (~5 min)

Count taxi trips that include an airport fee (column `airport_fee` greater than 0).

1. Click an empty cell **outside** the connected preview area (e.g., in a new sheet tab, or the formula area Sheets offers below the connected data). Connected Sheets formulas reference the connected sheet by name.
2. Type exactly:
   ```
   =COUNTIF(tlc_yellow_trips_2022!airport_fee,">0")
   ```
3. Press **Enter** and wait for the result to calculate (it queries BigQuery; give it up to a minute).
4. Click **Check my progress** — "Use formulas in Connected Sheets".

**Pitfalls:** The column name is `airport_fee` (check the connected sheet header row if the formula errors — copy the header spelling from YOUR instance). Do not count with `COUNT` over the preview rows; the checker looks for a Connected Sheets formula over the BigQuery column. If Sheets rewrites the reference, accept the rewrite but keep `">0"` as the criterion.

## Task 3. Create charts to visualize BigQuery data (~10 min)

Create a **pie chart** of payment types. Payment type codes: 1 Credit Card, 2 Cash, 3 No charge, 4 Dispute, 5 Unknown, 6 Voided trip.

1. Click on the connected sheet tab `tlc_yellow_trips_2022`.
2. **Insert → Chart**. Sheets opens the Chart editor for the connected data.
3. In the Chart editor:
   - Chart type: **Pie chart**.
   - Dimension / label: `payment_type`.
   - Value / metric: `fare_amount` aggregated (or record count if offered) — the chart must break down by `payment_type` so each slice is one payment type's share.
4. Wait for the chart to render with slices for the payment types.
5. Click **Check my progress** — "Use charts in Connected Sheets".

**Pitfalls:** Build the chart from the **connected sheet** (Insert → Chart while the connected tab is active), not from a manually copied range — the checker inspects the Connected Sheets chart. If the chart shows one giant slice, the dimension is wrong: it must be `payment_type`, not a date or amount column. Percentages in slice labels are fine either way; the dimension is what matters.

## Task 4. Extract data from BigQuery to Connected Sheets (~10 min)

Extract **10,000 rows** with columns `pickup_datetime`, `dropoff_datetime`, `trip_distance`, `fare_amount`, ordered by **longest trip first** (trip_distance descending).

1. On the connected sheet, click **Extract** (button in the Connected Sheets toolbar area above the preview; alternatively **Data → Data connectors → Extract**).
2. In the Extract editor:
   - Columns: add exactly these four, in this order: `pickup_datetime`, `dropoff_datetime`, `trip_distance`, `fare_amount`. Remove any other pre-selected columns.
   - Sort: `trip_distance`, **Descending** (longest trip first).
   - Row limit: `10000`.
3. Click **Apply / Extract**. A new extract sheet is created with the 10,000 rows.
4. Verify: first rows have the largest `trip_distance` values, and only the 4 columns are present.
5. Click **Check my progress** — "Extract BigQuery data in Connected Sheets".

**Pitfalls:** Exactly 4 columns — an extra column (e.g., a default `vendor_id`) fails the check. Sort must be on `trip_distance` descending, applied **inside the Extract editor** before extracting (sorting the extract afterwards with Data → Sort does not count the same way). If the row limit field defaults lower, set it to 10000 explicitly.

## Task 5. Calculate new columns to transform existing column data (~5–10 min)

Create a calculated column: percentage of each fare amount used to pay toll fees, based on `tolls_amount`.

1. Go back to the **connected sheet** tab `tlc_yellow_trips_2022` (calculated columns live on the connected sheet, not the extract).
2. Click **Add calculated column** (in the Connected Sheets toolbar / column menu).
3. Name it clearly, e.g. `toll_percentage` (any clear name; if the lab panel specifies a name, copy YOUR instance's name).
4. Formula:
   ```
   =IF(fare_amount>0,tolls_amount/fare_amount*100,0)
   ```
   The `IF` guard avoids divide-by-zero rows. If your instance's task text asks for a fraction instead of a percentage, drop the `*100` — follow the panel wording.
5. Click **Apply / Preview** then **Apply**. Wait for the new column to populate.
6. Click **Check my progress** — "Calculate columns in Connected Sheets".

**Pitfalls:** Use the raw column names (`tolls_amount`, `fare_amount`) inside the calculated-column formula — no sheet prefix, no cell references like `C2`. Adding the column to the extract sheet instead of the connected sheet fails the check. If the preview errors, check the header spellings in your instance and copy them exactly.

## Finish

All checkpoints green = 100%. End the lab. If a checkpoint stays red, wait 1–2 minutes and re-check before changing anything — Connected Sheets checks can lag while BigQuery jobs finish.
