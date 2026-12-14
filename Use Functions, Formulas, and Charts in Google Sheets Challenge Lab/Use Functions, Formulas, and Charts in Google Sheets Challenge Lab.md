# Use Functions, Formulas, and Charts in Google Sheets: Challenge Lab || GSP379 ||

> **Manual GUI lab — no script.** Everything happens in Google Drive / Sheets / Slides with the student account.
> Marker: `fix1-2026-12-14` · Estimated time: **20–30 min** · Credits: No cost
> Lab page: https://www.skills.google/focuses/47355?parent=catalog (Manual Last Updated February 23, 2024)
> Scenario: On the Rise Bakery. Files are pre-created in the student Drive: **On the Rise Bakery Business Challenge** (spreadsheet).

## Before you start

1. Open the lab in an **Incognito** window, click **Start Lab**.
2. Right-click **Open Google Drive** → open in a new tab; sign in with the student credentials from the Lab Details pane.
3. Open the **On the Rise Bakery Business Challenge** spreadsheet. Sheets used: **Staff Directory** and **Customer Rating**.
4. First, READ the header row of Staff Directory in YOUR instance and note which columns hold: first names (task says column B), emails (column E), birthdays (column G), training dates (column I), and the staff **role/title** column (needed in Task 2 — copy its letter from your instance). Column letters below follow the task text; the role column letter is the one value you must confirm on screen.
5. Checkpoint order: Task 1 → 2 → 3 → 4 → 5. Click **Check my progress** after each task.

## Task 1. Clean and validate data (~10 min)

### 1a. Capitalize first names in column B (PROPER)

Column B first names have wrong capitalization. Fix them with `PROPER` (capitalizes only the first letter of each word):

1. Pick a free helper column (e.g., column K, or the first empty column — check your headers first). In the first data row (row 2) type:
   ```
   =PROPER(B2)
   ```
2. Fill the formula down to the last data row (select the cell, double-click the fill handle, or copy/paste down).
3. Select the helper results → **Copy** → select B2 → **Edit → Paste special → Values only**. Column B now holds properly capitalized names as values.
4. Delete the helper column contents (select it → Delete) so the sheet is clean.

### 1b. Validate emails in column E — two methods, both required

**Method 1 — ISEMAIL function:**
1. In a free column (e.g., the first empty column), header it e.g. `Email Valid` (if the checker is picky, a clear header is fine).
2. In row 2:
   ```
   =ISEMAIL(E2)
   ```
3. Fill down to the last data row. TRUE = valid email.

**Method 2 — Data validation rule:**
1. Select the email range, e.g. `E2:E101` (adjust the last row to your data).
2. **Data → Data validation → Add rule**.
3. Criteria: **Custom formula is** →
   ```
   =ISEMAIL(E2)
   ```
   (use the first cell of your selected range).
4. Set the rule to reject/show warning on invalid data, click **Done**.

5. Click **Check my progress** — "Clean and validate data".

**Pitfalls:** Both methods are checked — the ISEMAIL function AND the validation rule. Do not overwrite column E itself with formulas; E must keep the email addresses. `PROPER` in column B must end as pasted **values** (a self-referencing `=PROPER(B2)` inside B2 is a circular reference error).

## Task 2. Organize and find data (~5–10 min)

Do these three sub-steps **in this order** (sort first, lookup last, so references stay stable):

### 2a. Sort Staff Directory by birthdays (column G)

1. Click any cell in the data → select the whole table (click the top-left corner cell above row 1 / left of column A, or Ctrl+A).
2. **Data → Sort range → Advanced range sorting options**.
3. Tick **Data has header row**. Sort by: column **G** (birthdays), **A → Z** (ascending).
4. Click **Sort**. If Sheets asks whether to expand the selection, choose to sort the **entire range** — never sort column G alone (that scrambles rows).

### 2b. Reschedule the food handling training: October 5 → October 10 (column I)

1. In column I, find the food handling training date(s) showing October 5.
2. Change each to October 10, keeping the same year and cell format (edit the cell value; if cells are real dates, change the day from 5 to 10).
3. Tip: **Edit → Find and replace** (Ctrl+H) scoped to the sheet works if the text form matches; verify visually afterwards that no October 5 training date remains in column I.

### 2c. Manager email in cell A18 (lookup function)

1. Click cell **A18** (on the Staff Directory sheet, per task text).
2. Enter a lookup that returns a manager's email. Using the role column letter you noted at the start (example uses D — replace D with YOUR role column):
   ```
   =INDEX($E:$E,MATCH("*Manager*",$D:$D,0))
   ```
   - `MATCH("*Manager*",…)` finds the first row whose role contains "Manager" (covers "Manager", "Store Manager", etc.).
   - `INDEX($E:$E,…)` returns that row's email from column E.
   - If your role column contains exactly `Manager`, `=VLOOKUP("Manager",D:E,2,FALSE)` also works (adjust range so the role column is first and email second).
3. Verify A18 shows an email address.
4. Click **Check my progress** — "Organize and find data".

**Pitfalls:** Sorting only column G (without expanding) destroys row integrity and fails everything downstream — always sort the full range with header row ticked. If A18 returns #N/A, your role column letter is wrong or the role text differs — read the actual role values in your instance and match them (wildcards `*Manager*` handle prefixes/suffixes).

## Task 3. Create a chart + Slides presentation "Staff Roles" (~10 min)

### 3a. Chart of staff roles in Sheets

1. Build a small role-count summary the chart can use (skip if your sheet already has one):
   - List each distinct role from the role column in a free area, with counts:
     ```
     =COUNTIF($D:$D,"Manager")
     ```
     (one row per role; replace D with your role column, one COUNTIF per distinct role value in your instance).
   - A pivot table (Insert → Pivot table, Rows = role, Values = COUNTA of role) works too.
2. Select the role labels + counts → **Insert → Chart**.
3. Choose a **Column chart** or **Pie chart** showing roles of staff members. Give it a clear title, e.g. `Staff Roles`.

### 3b. Google Slides presentation with the embedded chart

1. In Drive, create a new **Google Slides** presentation and name the file exactly:
   - `Staff Roles`
2. In Slides: **Insert → Chart → From Sheets**.
3. Select **On the Rise Bakery Business Challenge** → select the chart you just created → **Insert** (keep it linked to the spreadsheet when asked).
4. Resize the chart so it is clearly visible on the slide.
5. Click **Check my progress** — "Create a chart".

**Pitfalls:** The chart must be inserted **From Sheets** (a pasted screenshot/image does not count). The Slides filename must be exactly `Staff Roles`. The chart's data must come from the Staff Directory roles — a chart over birthdays or emails fails.

## Task 4. Calculate descriptive statistics (~5 min)

On the **Customer Rating** sheet, data is in `C2:C101`. Complete the statistics table spanning `E3:F8`: read each label in column E of YOUR instance and put the matching formula in column F:

| Statistic (label) | Formula |
|---|---|
| Average / Mean | `=AVERAGE(C2:C101)` |
| Median | `=MEDIAN(C2:C101)` |
| Range | `=MAX(C2:C101)-MIN(C2:C101)` |
| Standard deviation | `=STDEV(C2:C101)` |
| (if present) Maximum | `=MAX(C2:C101)` |
| (if present) Minimum | `=MIN(C2:C101)` |
| (if present) Count | `=COUNT(C2:C101)` |

1. Enter each formula in the F cell next to its label. Use formulas, not typed numbers (the checker inspects formulas/values derived from C2:C101).
2. Click **Check my progress** — "Calculate descriptive statistics".

**Pitfalls:** Range is MAX−MIN (there is no RANGE function). Standard deviation: `STDEV` (sample) is the expected form. Keep the range exactly `C2:C101`.

## Task 5. Create a pivot table (~5 min)

Show **Average Customer Rating for each Item**:

1. On the **Customer Rating** sheet, select the data range including headers (click a cell in the data, Ctrl+A).
2. **Insert → Pivot table**. In the dialog, **Insert to: New Sheet** → **Create**.
3. In the Pivot table editor:
   - **Rows:** `Item` (the item/product column — copy the exact header from your instance).
   - **Values:** `Customer Rating` (the rating column, column C) → **Summarize by: AVERAGE**.
4. Verify the pivot shows one row per item with average ratings.
5. Click **Check my progress** — "Create a pivot table".

**Pitfalls:** Summarize by must be **AVERAGE**, not SUM or COUNT. Insert to **New Sheet** (per task note). If the editor offers suggested pivots, build it manually to control Rows/Values.

## Finish

All five checkpoints green = 100%. End the lab.
