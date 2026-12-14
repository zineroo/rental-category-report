# Rental Category Revenue & Late-Return Report

An automated business report in **PostgreSQL** built on the classic DVD Rental sample database. It answers one question for store managers:

> **For each store, which film categories bring in the most rental revenue, and how often are rentals in those categories returned late or not returned at all?**

It builds a detailed table (one row per rental) and a summary table (one row per store and category). A trigger keeps the summary in sync, a stored procedure rebuilds everything safely, and a scheduler refreshes it every week. Seven automated tests prove it works.

**Demo video:** _[add your video link here]_

---

## Results

Measured on PostgreSQL 16.15 against the full sample database:

| Metric | Value |
|---|---|
| Rentals analyzed | **16,044** (one row per source rental) |
| Revenue | **$61,312.04** (matches the payment table to the cent) |
| Summary rows | **32** (2 stores × 16 categories) |
| Top category, store 1 | **Drama**: $2,301.85 |
| Top category, store 2 | **Sports**: $2,604.26 |
| Returned late | **8,121** rentals (50.62%) |
| Never returned | **183** rentals |
| Full refresh time | about **0.5 s** |

Sports runs above a 54% late-return rate at both stores, while Travel has the lowest at store 1 (39.24%). That's the kind of signal that tells a manager where return reminders or late fees are worth the effort.

---

## How it works

```mermaid
flowchart LR
    subgraph public["public schema (read only)"]
        R[rental] --- I[inventory] --- F[film] --- FC[film_category] --- C[category]
        P[payment]
    end
    public --> V["v_rental_category_extract<br/>(view + classify_return_status())"]
    V -->|refresh_category_report| D[rental_category_detail]
    D -->|AFTER INSERT trigger| S[category_summary]
    CRON["pg_cron<br/>Mondays 02:00"] -.-> V
```

| Piece | Object | What it does |
|---|---|---|
| Transformation function | `report.classify_return_status()` | Turns rental date, return date and the film's allowed days into a plain label: **On Time**, **Late** or **Not Returned** |
| Extraction | `report.v_rental_category_extract` | Joins six source tables into one row per rental. Saved as a view so the refresh uses the exact same logic |
| Detailed table | `report.rental_category_detail` | One row per rental: store, category, title, dates, status, amount paid |
| Summary table | `report.category_summary` | One row per store and category: rentals, revenue, late and not-returned counts, late % |
| Trigger | `detail_insert_updates_summary` | On every new detail row, upserts the matching summary row (`INSERT … ON CONFLICT DO UPDATE`) |
| Refresh procedure | `report.refresh_category_report()` | Truncates both tables, reloads from the view, then **reconciles** detail against summary, and rolls everything back if they don't match |
| Scheduler | `pg_cron` | Runs the refresh every Monday at 02:00 |

All report objects live in their own `report` schema. The source data in `public` is never modified, and a test proves it.

---

## Design decisions

- **Payments are summed per rental before joining.** In this dataset, 1,452 rentals have no payment and one rental has five. Summing first and using a `LEFT JOIN` keeps exactly one row per rental while still matching the payment total to the cent.
- **Activity is timed by rental date, not payment date.** Payments in the sample are dated 2007 while rentals run 2005–2006, so payments are linked by `rental_id`, not by date.
- **"Late" is defined in one place.** The allowed period differs by film (3–7 days), so the rule lives in one `IMMUTABLE` function used by the view, the tests and any future query. A return exactly at the limit counts as on time.
- **Exact money types.** `numeric(7,2)` and `numeric(10,2)` instead of floats, so totals never drift.
- **Constraints guard the data.** `rental_id` is the primary key (no double loads), `return_status` is limited to its three values with a `CHECK`, and amounts can't be negative.
- **A failed refresh changes nothing.** The procedure checks that detail and summary agree on row count and revenue. If they don't, it raises an exception and the whole refresh rolls back to the previous state.

---

## Tests

The script runs seven tests at the end. All pass:

| Test | Checks | Result |
|---|---|---|
| T1 | Function returns the right label for not returned, early, exactly at the limit, and one second past | 4 / 4 cases correct |
| T2 | One detail row per source rental, no duplicates, revenue matches payments | 16,044 = 16,044; $61,312.04 = $61,312.04 |
| T3 | Trigger updates an existing summary row and creates a new one (inside a rolled-back transaction) | Counts and revenue moved by exactly the test row; 0 rows left after rollback |
| T4 | Trigger-built summary equals a fresh `GROUP BY` of the detail table | 32 rows, 0 differences in either direction |
| T5 | Running the refresh three times gives identical totals | Same counts and revenue every run |
| T6 | Source tables are unchanged (row count and MD5 fingerprint before vs. after) | All six tables identical |
| T7 | A forced failure leaves both tables untouched | Exception raised, both tables kept their rows, trigger re-enabled |

---

## Run it yourself

**Requirements:** PostgreSQL 16 and the DVD Rental sample database.

1. Download the sample database ([dvdrental.zip](https://neon.com/postgresqltutorial/dvdrental.zip), from the [PostgreSQL Tutorial sample database page](https://neon.com/postgresql/getting-started/sample-database)), unzip it to get `dvdrental.tar`, and restore it:
   ```bash
   unzip dvdrental.zip
   createdb dvdrental
   pg_restore -d dvdrental dvdrental.tar
   ```
2. Run the report script. It builds everything, loads the data, prints the report and runs the tests:
   ```bash
   psql -d dvdrental -v ON_ERROR_STOP=1 -f sql/category_revenue_report.sql
   ```
3. Refresh any time:
   ```sql
   CALL report.refresh_category_report();
   ```

### Optional: weekly refresh with pg_cron

```ini
# postgresql.conf (restart required)
shared_preload_libraries = 'pg_cron'
cron.database_name = 'dvdrental'
cron.timezone = 'America/New_York'
```

```sql
CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('refresh-category-report', '0 2 * * 1',
                     'CALL report.refresh_category_report()');

-- check the run history
SELECT * FROM cron.job_run_details ORDER BY start_time DESC;
```

---

## Repo layout

```
.
├── README.md
├── LICENSE
└── sql/
    └── category_revenue_report.sql   # full build, load, report and tests
```

## Credits

- DVD Rental sample database: PostgreSQL Tutorial / Neon.
- [PostgreSQL docs: `INSERT … ON CONFLICT`](https://www.postgresql.org/docs/current/sql-insert.html) and [pg_cron](https://github.com/citusdata/pg_cron).

## How it was built

Built with AI assistance (Claude), which drafted the SQL and ran it and the tests in a local PostgreSQL environment. I reviewed the code and the results.

## Author

Jawad Ahmad, [@zineroo](https://github.com/zineroo)

## License

MIT © 2026 Jawad Ahmad (@zineroo). See [LICENSE](LICENSE).
