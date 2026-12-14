# Manage Data Models in Looker: Challenge Lab || GSP365 ||

> **Manual GUI lab — no script.** You edit LookML in the Looker web IDE and paste the ready-made blocks below.
> Marker: `fix1-2026-12-14` · Estimated time: **45–90 min** · Credits: No cost
> Lab page: https://www.skills.google/focuses/33370?parent=catalog (Manual Last Updated April 23, 2024)

## ⚠️ Randomised names — copy from YOUR lab panel first

This lab randomises several names per instance. Before editing anything, read your lab instructions and write down YOUR values for:

| Placeholder in this guide | Where it appears |
|---|---|
| `<DATAGROUP_NAME>` | Task 1 datagroup name |
| `<LOOK_NAME>` | Task 2 saved Look name |
| `<PII_VIEW_NAME>` | Task 3 new PII view name |
| `<GROUP_1_NAME>` | Task 4 group for users (age/city/country/state) |
| `<GROUP_2_NAME>` | Task 4 group for products (brand/category/department/name) |

Never reuse names from another learner's writeup — the checker compares against your instance's names.

## Golden rules (read before Task 1)

1. After EVERY task: **Validate LookML → Commit Changes and Push → Deploy to Production**, THEN click **Check my progress**. The checker reads **production** code; dev-mode-only edits fail silently. This is the #1 failure mode in this lab.
2. Work in **Development Mode** (toggle top-right of Looker). Project: the training e-commerce project (model file `training_ecommerce.model`, views in the `views` folder).
3. Make **targeted inserts**, not whole-file replacements — your instance's files may differ slightly from any writeup. Paste blocks at the locations described.
4. Checkpoint order: Task 1 → 2 (includes the visualization check) → 3 → 4.

## Setup (~5 min)

1. Incognito window → **Start Lab** → **Open Looker**.
2. Sign in with the **Looker Username/Password from the Lab Details pane** (not your Google Skills credentials).
3. **Develop** (left nav) → open the e-commerce LookML project. Turn on **Development Mode**.
4. Optional but recommended: use **SQL Runner** to glance at the `products` vs `order_items` tables (Task 1 needs `products.cost`).

## Task 1. Create LookML objects (~15 min)

### 1a. `profit` dimension + `total_profit` measure in `order_items` view

Open `views/order_items.view`. Inside `view: order_items { … }`, after the existing `total_revenue` measure, paste:

```lookml
  dimension: profit {
    label: "Profit"
    description: "Profit per order item: sale price minus product cost"
    type: number
    sql: ${sale_price} - ${products.cost} ;;
    value_format_name: usd
  }

  measure: total_profit {
    label: "Total Profit"
    description: "Total profit: sum of profit across order items"
    type: sum
    sql: ${profit} ;;
    value_format_name: usd
  }
```

Requirements check: names `profit` / `total_profit` ✓ · `total_profit` built from `profit` ✓ · `value_format_name: usd` on both ✓ · label + description on both ✓.

### 1b. Datagroup in `training_ecommerce.model`

Open `training_ecommerce.model`. Add (replace `<DATAGROUP_NAME>` with your instance name):

```lookml
datagroup: <DATAGROUP_NAME> {
  max_cache_age: "168 hours"
}

persist_with: <DATAGROUP_NAME>
```

- `max_cache_age: "168 hours"` = one week ✓
- No `sql_trigger` needed; ignore the warning about the missing trigger.
- `persist_with` at model level applies the caching policy to **all Explores** in the model ✓. If a `persist_with:` line already exists pointing at the default datagroup, replace its value with `<DATAGROUP_NAME>` instead of adding a second one.

### 1c. Validate, commit, deploy

1. **Validate LookML** → fix any errors it names (usually a brace or a typo'd placeholder).
2. **Commit Changes and Push** → **Deploy to Production**.
3. Click **Check my progress** — "Create LookML objects".

**Pitfalls:** `${products.cost}` works because `order_items` Explore already joins `products` (via `inventory_items`). If validation complains about `products.cost`, confirm you pasted inside the `order_items` view (not another view file) and that the existing joins in the model are untouched.

## Task 2. Create and fix a refinement with an aggregate table (~20 min)

### 2a. Paste the broken refinement, then fix it

1. In `training_ecommerce.model`, find the **events** explore. **Below** it, paste the (intentionally broken) refinement from your lab instructions — it looks like:
   ```lookml
   explore: +order_items {
     label: ""
     aggregate_table: weekly_aggregate_revenue_profit {
       query: {
         dimensions: []
         measures: []
       }
       materialization: {
         datagroup_trigger: weekly_datagroup
         increment_key: ""
       }
     }
   }
   ```
2. **Save Changes → Validate LookML** and read the errors (expected — this is the troubleshooting step).
3. Replace the broken block with the fixed version:

```lookml
explore: +order_items {
  label: "Order Items - Aggregate Profit and Revenue"
  aggregate_table: weekly_aggregate_revenue_profit {
    query: {
      dimensions: [order_items.created_date]
      measures: [order_items.total_revenue, order_items.total_profit]
    }
    materialization: {
      datagroup_trigger: <DATAGROUP_NAME>
      increment_key: "created_date"
    }
  }
}
```

Requirements check: label exactly `Order Items - Aggregate Profit and Revenue` ✓ · dimensions `created_date` + measures `total_revenue`, `total_profit` ✓ · `datagroup_trigger` references YOUR Task 1 datagroup (replace the placeholder; the broken code's `weekly_datagroup` is wrong unless that is your instance name) ✓ · `increment_key: "created_date"` gives the time increment ✓.

4. **Validate LookML** (must be clean) → **Commit Changes and Push** → **Deploy to Production**.

### 2b. Create the visualization and save the Look

1. Go to **Explore** → open **Order Items - Aggregate Profit and Revenue**.
2. Select fields: **Order Items → Created Date → Month**, **Total Revenue**, **Total Profit**.
3. Sort **Created Month** in **Ascending** order. Click **Run**.
4. Visualization: choose **Line** chart (two trending lines, Jan–Jul shape).
5. Save as a Look: gear/save menu → **Save** → name it exactly `<LOOK_NAME>` (your instance name) → Save.
6. Click **Check my progress** — "Create a visualization".

**Pitfalls:** The Explore only appears after **Deploy to Production**. If Created Month is missing, you picked `created_date` raw instead of the Month timeframe. The Look name must match your panel exactly.

## Task 3. Extend a view (~15 min)

Create a PII view that `users` extends, and hide the PII dimensions in `users`.

### 3a. Create the PII view

1. In the IDE file browser, right-click the **views** folder → **Create View** → name it `<PII_VIEW_NAME>` (your instance name). It creates `<PII_VIEW_NAME>.view`.
2. Delete all placeholder code and paste:

```lookml
view: <PII_VIEW_NAME> {
  extension: required

  dimension: id {
    primary_key: yes
    type: number
    sql: ${TABLE}.id ;;
  }

  dimension: first_name {
    type: string
    sql: ${TABLE}.first_name ;;
  }

  dimension: last_name {
    type: string
    sql: ${TABLE}.last_name ;;
  }

  dimension: email {
    type: string
    sql: ${TABLE}.email ;;
  }

  dimension: latitude {
    type: number
    sql: ${TABLE}.latitude ;;
  }

  dimension: longitude {
    type: number
    sql: ${TABLE}.longitude ;;
  }
}
```

Requirements check: `extension: required` (require-extension parameter) ✓ · `id` is `primary_key: yes` ✓ · dimensions `first_name, last_name, email, id, latitude, longitude` ✓. No `sql_table_name` — an extension-required view inherits the extending view's table.

### 3b. Extend it from `users` and hide the PII dims there

1. Open `views/users.view`. At the top of `view: users { … }` add:
   ```lookml
  extends: [<PII_VIEW_NAME>]
   ```
2. In the same file, add `hidden: yes` to each of these existing dimensions: `first_name`, `last_name`, `email`, `latitude`, `longitude`. Example:
   ```lookml
  dimension: email {
    type: string
    hidden: yes
    sql: ${TABLE}.email ;;
  }
   ```
   Do NOT hide `id` (it stays the primary key reference; hide only the five PII dimensions listed — if your instance's `id` in users is already `hidden: yes`, leave it as is).
3. **Validate LookML** → **Commit Changes and Push** → **Deploy to Production**.
4. Test: open an Explore with Users fields and run a query using e.g. First Name / Email — values must return (now served via the extended PII view).
5. Click **Check my progress** — "Extend the view".

**Pitfalls:** Forgetting `extension: required` or the `extends:` line are the two classic misses. If validation says the PII dimensions conflict, you left duplicate definitions visible in `users` without `hidden: yes` — hiding them resolves the conflict while the extended view supplies them.

## Task 4. Group similar fields in views (~10 min)

Use `group_label` (the grouping parameter).

### 4a. Users group

In `views/users.view`, add `group_label: "<GROUP_1_NAME>"` to dimensions **age**, **city**, **country**, **state**. Example:

```lookml
  dimension: age {
    type: number
    group_label: "<GROUP_1_NAME>"
    sql: ${TABLE}.age ;;
  }
```

Repeat for `city`, `country`, `state` (keep their existing parameters like `map_layer_name`).

### 4b. Products group

In `views/products.view`, add `group_label: "<GROUP_2_NAME>"` to dimensions **brand**, **category**, **department**, **name**.

### 4c. Verify, validate, deploy

1. **Validate LookML** → **Commit Changes and Push** → **Deploy to Production**.
2. Verify in Explore: run one query using the four grouped Users dimensions (they should appear under `<GROUP_1_NAME>`), and one query using the four grouped Products dimensions (under `<GROUP_2_NAME>`).
3. Click **Check my progress** — "Group similar fields in views".

**Pitfalls:** `group_label` values must match your instance's group names character-for-character (including spaces/case). Group only the listed dimensions — adding extra fields to the group can fail the check.

## Finish

All checkpoints green = 100%. If a checkpoint stays red: confirm you clicked **Deploy to Production** after the last commit, re-validate, and re-check your five randomised names against the lab panel before changing any logic.
