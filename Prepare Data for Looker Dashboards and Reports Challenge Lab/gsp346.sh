#!/bin/bash
# GSP346 - Prepare Data for Looker Dashboards and Reports: Challenge Lab
# fix2-2026-12-12 (fix1 + Look #4 exact Origin and Destination field path)
#
# This is a Looker-UI-only lab: there is no GCP project / Cloud Shell and
# no gcloud API that creates Looks, so this script cannot (and must not)
# automate the lab or ask for your Looker password. It is an interactive
# checklist helper: it asks for the values that are RANDOMISED per lab
# instance (the "top N" row limits / Look titles and the dashboard name,
# which are blank in the public lab text), validates them, then walks you
# through every click task by task with the exact titles to paste.
# Safe to re-run: it changes nothing in Looker. If a Look/dashboard with
# the same title already exists, edit/re-save that one instead of
# creating a duplicate (duplicates confuse the grader).
set -Eeuo pipefail
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

echo "=== GSP346 solution fix2-2026-12-12 ==="
echo "Looker UI lab - run this in any terminal next to the Looker tab."
echo "First: Start Lab -> Open Looker -> log in with the Lab Details"
echo "Username/Password (Email/Password fields). Never type that password here."
echo
echo "IMPORTANT: the top-N numbers and dashboard name differ per instance."
echo "Read them off YOUR lab page (Task 1 Look #1/#2/#4 and Task 2) and"
echo "enter them below. Defaults [10/10/9, ...Hub Details] are only the"
echo "values seen in one public instance - press Enter ONLY if yours match."
echo

step() { echo; echo ">>> $1"; echo; }
pause() { read -rp "--- $1 Press Enter to continue... " _ || true; }
check_marker() { echo; echo ">>> Check my progress: $1 <<<"; echo; }

ask_num() { # $1=prompt $2=default -> echoes validated positive integer
  local val=""
  while true; do
    read -rp "$1 [$2]: " val || true
    val="${val:-$2}"
    if printf '%s' "$val" | grep -Eq '^[0-9]+$' && [ "$val" -gt 0 ]; then
      printf '%s' "$val"; return 0
    fi
    echo "  Please enter a positive whole number (got: '$val')." >&2
  done
}

N1="$(ask_num 'Look #1: limit rows to top ? states (lab page Task 1)' 10)"
N2="$(ask_num 'Look #2: limit rows to top ? states (lab page Task 1)' 10)"
N4="$(ask_num 'Look #4: limit rows to ? (lab page Task 1)' 9)"
read -rp "Dashboard name from lab page Task 2 [Plane and Helicopter Rental Hub Details]: " DASH || true
DASH="${DASH:-Plane and Helicopter Rental Hub Details}"

LOOK1="Top $N1 Cities With Most Heliports"
LOOK2="Facility Type Breakdown for Top $N2 States"
LOOK3="States and Cities with Highest Percentage of Cancellations: Flights over 10,000"
LOOK4="Top $N4 Airports With Smallest Average Distance"
MERGED="Busiest, Major Joint-Use Airports with Control Towers"

step "Exact titles for YOUR instance (copy/paste these, character for character)"
printf 'Look #1 : %s   (row limit %s)\n' "$LOOK1" "$N1"
printf 'Look #2 : %s   (row limit %s)\n' "$LOOK2" "$N2"
printf 'Look #3 : %s\n' "$LOOK3"
printf 'Look #4 : %s   (row limit %s)\n' "$LOOK4" "$N4"
printf 'Merged  : %s   (row limit 10)\n' "$MERGED"
printf 'Dashboard: %s\n' "$DASH"
pause "Titles noted?"

# ---------------- Task 1 ----------------
step "Task 1, Look #1: $LOOK1"
cat <<EOF
1. Explore menu -> FAA -> Airports.
2. Airports > Dimensions: click City, then State.
3. Airports > Measures: click Count.
4. Filter button next to Facility Type -> is equal to: HELIPORT
   (Facility Type is a filter only; do NOT add it as a column.)
5. Row limit = $N1. Click Run.
6. Click the Airports Count header until sorted DESCENDING (arrow down).
   Clicking cycles asc/desc/none - verify the largest count is first.
7. Visualization type = Table. Run again.
8. Gear icon (next to Run) -> Save -> As a Look -> title exactly:
   $LOOK1
   Save to your personal folder (My folder).
EOF
pause "Look #1 saved?"

step "Task 1, Look #2: $LOOK2"
cat <<EOF
1. Explore -> FAA -> Airports (start a fresh Explore).
2. Dimensions: State.  Measures: Count.
3. Pivot button next to Facility Type (pivot, NOT filter, NOT plain column).
4. Row limit = $N2. Click Run.
5. Sort by Airports Count DESCENDING: click the count header (under a
   facility-type pivot column) until largest first. This is the fiddly
   step - re-check the first row has the biggest counts before saving.
6. Visualization type = Table. Run again.
7. Gear -> Save -> As a Look -> title exactly:
   $LOOK2
EOF
pause "Look #2 saved?"

step "Task 1, Look #3: $LOOK3"
cat <<EOF
1. Explore -> FAA -> Flights.
2. Aircraft Origin > Dimensions: City, then State.
3. Flights Details > Measures: Cancelled Count.
   Flights > Measures: Count.
4. Filter button next to Flights Count -> is greater than: 10000
5. Run. Then Custom Fields -> + Add -> Table Calculation:
     Expression: \${flights.cancelled_count}/\${flights.count}
     Name:       Percentage of Flights Cancelled
     Formatting: Percent (3)   <-- required for grading
6. Sort Percentage of Flights Cancelled DESCENDING.
7. Hide BOTH helper columns: hover Flights Count header -> gear ->
   Hide from Visualization; same for Cancelled Count.
   Final visible columns: Aircraft Origin City | Aircraft Origin State |
   Percentage of Flights Cancelled  (exactly 3).
8. Visualization type = Table. Run again.
9. Gear -> Save -> As a Look -> title exactly:
   $LOOK3
EOF
pause "Look #3 saved?"

step "Task 1, Look #4: $LOOK4"
cat <<EOF
1. Explore -> FAA -> Flights.
2. All Fields panel -> Flights group -> Dimensions ->
   Origin and Destination. This is ONE dimension showing full route
   names (e.g. SPOKANE INTL to FAIRCHILD AFB). If hidden, search
   "Origin and Destination" in the field picker and pick the result
   under the Flights group.
   WARNING: do NOT use Flights Details > Origin plus
   Flights Details > Destination instead - those show airport codes
   (GEG / SKA) and the grader checks the query fields, so the Look
   fails even if the Average Distance values match.
3. Custom Fields -> + Add -> Custom Measure:
     Field to measure: Distance   (search/select the Distance field)
     Measure type:     Average
     Name:             Average Distance (Miles)
   Save the custom measure. (Do not type "Average Distance" as a
   free-text field name; it must be an Average of the Distance field.)
4. Filter on Average Distance (Miles): is greater than 0
   (hover its column header -> gear -> Filter, or filter button).
5. Sort Average Distance (Miles) ASCENDING (smallest first, >0).
6. Row limit = $N4 (follows YOUR instance title, e.g. Top 8 -> 8;
   the lab sample image may show 10 rows from a Top 10 instance -
   ignore the image count). Visualization type = Table. Run.
   Visible columns: Origin and Destination | Average Distance (Miles).
7. Gear -> Save -> As a Look -> title exactly:
   $LOOK4
   Keep only ONE Look with this title: overwrite/re-save it and
   delete any older duplicate (especially a wrong one built from
   Flights Details Origin/Destination codes).
EOF
check_marker "Create Looks"
pause "Clicked Check my progress for Task 1? (If it fails, see guide troubleshooting; do not redo saved Looks blindly.)"

# ---------------- Task 2 ----------------
step "Task 2, Merge results: $MERGED  -> new dashboard '$DASH'"
cat <<EOF
Primary query:
1. Explore -> FAA -> Flights.
2. Aircraft Origin > Dimensions: City, State, Code.
3. Flights > Measures: Count. Row limit = 10.
4. Sort Flights Count DESCENDING (busiest first), then Run.
Merge:
5. Gear/settings in top-right of the Explore -> Merge Results.
6. Choose Explore: Airports. Add City, State, Code.
7. Filters (all three, in this Airports source query):
     Control Tower (Yes / No) is Yes
     Is Major (Yes / No)      is Yes
     Joint Use (Yes / No)     is Yes
8. Run the source query, then Save (merge into primary).
9. Verify merge keys: Aircraft Origin City<->Airports City,
   Aircraft Origin State<->Airports State,
   Aircraft Origin Code<->Airports Code. Fix any wrong pairing.
10. Run merged results. Visualization type = Bar. Run again.
11. Gear -> Save to Dashboard:
      Title: $MERGED
      New Dashboard -> name exactly: $DASH
    Save to Dashboard.
EOF
check_marker "Merge Results"
pause "Clicked Check my progress for Task 2?"

# ---------------- Task 3 ----------------
step "Task 3: add all 4 Looks to dashboard '$DASH'"
cat <<EOF
For EACH of the four Looks (Folders -> My folder -> open the Look):
  gear icon -> Save -> To an existing dashboard -> select:
  $DASH
  -> Add Look to Dashboard.
Looks to add:
  1. $LOOK1
  2. $LOOK2
  3. $LOOK3
  4. $LOOK4
Then open '$DASH' and verify 5 tiles total: the 4 Looks above plus
'$MERGED'. If a tile is duplicated, remove the duplicate tile
(dashboard Edit mode) - keep exactly one of each.
EOF
check_marker "Save Looks to a Dashboard"
echo "Done. If a check fails, re-open that Look and verify: exact title,"
echo "row limit, sort direction, hidden columns (Look #3), pivot (Look #2),"
echo "Percent (3) formatting (Look #3), custom measure = Average of"
echo "Distance named 'Average Distance (Miles)' (Look #4)."
