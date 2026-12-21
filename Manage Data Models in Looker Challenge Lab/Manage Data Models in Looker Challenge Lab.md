# GSP365 — Manage Data Models in Looker: Challenge Lab (course 651)

Manual GUI lab in the Looker IDE. Enable **Development Mode** first.
After every file: Save → Validate LookML → Commit Changes & Push →
Deploy to Production → Check my progress for that task.

Randomised names come from your lab panel (shown as `___` before the lab
starts): the datagroup name (Task 1), the Look name (Task 2), the new
view name (Task 3), and the two group names (Task 4). Copy them exactly.

## Task 1 — Create LookML objects

In the `order_items` view, add a profit dimension and a total profit
measure (total_profit must use profit; both need a label, a description,
and `value_format_name: usd`):

```lookml
dimension: profit {
  label: "Profit"
  description: "Sale price minus product cost"
  type: number
  sql: ${sale_price} - ${products.cost} ;;
  value_format_name: usd
}
measure: total_profit {
  label: "Total Profit"
  description: "Sum of profit"
  type: sum
  sql: ${profit} ;;
  value_format_name: usd
}
```

In `training_ecommerce.model`, add the datagroup named in your lab text
with a one-week cache age (no sql_trigger needed; ignore the warning),
and set it as the model's caching policy with `persist_with`:

```lookml
datagroup: <DATAGROUP_NAME> {
  max_cache_age: "168 hours"
}
persist_with: <DATAGROUP_NAME>
```

Validate → Commit → Deploy → Check Task 1.

## Task 2 — Fix the refinement with an aggregate table

Paste the lab's refinement code under the Events explore, validate to
see the errors, then fix it to:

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

Commit → Deploy. Then in the **Order Items - Aggregate Profit and
Revenue** explore select Created Month (ascending), Total Revenue and
Total Profit, switch to a Line visualization, and save it as a Look
named exactly as your lab text states. Check Task 2.

## Task 3 — Extend a view

Create the new view named in your lab text in the views folder. It
holds the PII dimensions, requires extension, and uses `id` as the
primary key:

```lookml
view: <VIEW_NAME> {
  extension: required
  dimension: id {
    primary_key: yes
    type: number
    sql: ${TABLE}.id ;;
  }
  dimension: email { type: string sql: ${TABLE}.email ;; }
  dimension: first_name { type: string sql: ${TABLE}.first_name ;; }
  dimension: last_name { type: string sql: ${TABLE}.last_name ;; }
  dimension: latitude { type: number sql: ${TABLE}.latitude ;; }
  dimension: longitude { type: number sql: ${TABLE}.longitude ;; }
}
```

In `users.view`, extend it and hide the same PII dimensions there:

```lookml
view: users {
  extends: [<VIEW_NAME>]
  # add `hidden: yes` to id, email, first_name, last_name,
  # latitude and longitude dimensions
}
```

Run an Explore query using those dimensions to confirm they resolve
through the extension. Validate → Commit → Deploy → Check Task 3.

## Task 4 — Group similar fields

Add `group_label: "<GROUP_NAME_1>"` (name from your lab text) to the
`age`, `city`, `country` and `state` dimensions in `users.view`, and
`group_label: "<GROUP_NAME_2>"` to `brand`, `category`, `department`
and `name` in `products.view`. Run one Explore query per view using
the grouped dimensions. Validate → Commit → Deploy → Check Task 4.
