/* =====================================================================
   DVD Rental - Store Category Revenue and Late-Return Report
   Target : PostgreSQL 16 (tested on 16.15), database "dvdrental"
   Run    : psql -d dvdrental -v ON_ERROR_STOP=1 -f sql/category_revenue_report.sql

   Business question:
     For each store, which film categories bring in the most rental
     revenue, and how often are rentals in those categories returned
     late or not returned at all?

   All report objects live in the separate schema "report".
   Source tables in schema "public" are only read, never changed.
   Sections run in dependency order:
     0  Schema setup
     B  Transformation function
     C  Report tables
     D  Extraction query (saved as a view so section F reuses it)
     E  Trigger function and trigger
     F  Refresh stored procedure
     G  Initial load and report output
     T  Tests T1-T7 (run in the same session)
   ===================================================================== */

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------
-- 0. Schema setup (rebuilds only the report schema; public is untouched)
-- ---------------------------------------------------------------------
DROP SCHEMA IF EXISTS report CASCADE;
CREATE SCHEMA report;

-- Fingerprint of the source tables, taken before any report work,
-- so test T6 can prove the source data was not modified. Stored in
-- the report schema so the check also works across psql sessions.
CREATE TABLE report.test_source_fingerprint AS
SELECT 'rental'        AS table_name, count(*) AS row_count,
       md5(string_agg(r::text, '|' ORDER BY r.rental_id))   AS content_md5 FROM public.rental r
UNION ALL
SELECT 'payment',       count(*), md5(string_agg(p::text, '|' ORDER BY p.payment_id))  FROM public.payment p
UNION ALL
SELECT 'inventory',     count(*), md5(string_agg(i::text, '|' ORDER BY i.inventory_id)) FROM public.inventory i
UNION ALL
SELECT 'film',          count(*), md5(string_agg(f.film_id || ':' || f.title || ':' || f.rental_duration, '|' ORDER BY f.film_id)) FROM public.film f
UNION ALL
SELECT 'film_category', count(*), md5(string_agg(fc::text, '|' ORDER BY fc.film_id)) FROM public.film_category fc
UNION ALL
SELECT 'category',      count(*), md5(string_agg(c::text, '|' ORDER BY c.category_id)) FROM public.category c;

-- ---------------------------------------------------------------------
-- B. Transformation function
--    Turns two raw timestamps plus the film's allowed rental period
--    into a plain-language return status used by managers.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION report.classify_return_status(
    p_rental_date  timestamp,
    p_return_date  timestamp,
    p_allowed_days integer
)
RETURNS varchar(12)
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
    IF p_return_date IS NULL THEN
        RETURN 'Not Returned';
    ELSIF p_return_date > p_rental_date + make_interval(days => p_allowed_days) THEN
        RETURN 'Late';
    ELSE
        RETURN 'On Time';
    END IF;
END;
$$;

-- ---------------------------------------------------------------------
-- C. Report tables
-- ---------------------------------------------------------------------
-- Detailed section: one row per rental transaction.
CREATE TABLE report.rental_category_detail (
    rental_id            integer       PRIMARY KEY,
    store_id             smallint      NOT NULL,
    category_name        varchar(25)   NOT NULL,
    film_title           varchar(255)  NOT NULL,
    rental_date          timestamp     NOT NULL,
    return_date          timestamp,
    allowed_rental_days  smallint      NOT NULL CHECK (allowed_rental_days > 0),
    return_status        varchar(12)   NOT NULL
                         CHECK (return_status IN ('On Time', 'Late', 'Not Returned')),
    amount_paid          numeric(7,2)  NOT NULL DEFAULT 0 CHECK (amount_paid >= 0)
);

-- Supports drill-down from a summary row to its detail rows.
CREATE INDEX idx_rcd_store_category
    ON report.rental_category_detail (store_id, category_name);

-- Summary section: one row per store and film category.
CREATE TABLE report.category_summary (
    store_id             smallint      NOT NULL,
    category_name        varchar(25)   NOT NULL,
    rental_count         integer       NOT NULL DEFAULT 0,
    total_revenue        numeric(10,2) NOT NULL DEFAULT 0,
    late_return_count    integer       NOT NULL DEFAULT 0,
    not_returned_count   integer       NOT NULL DEFAULT 0,
    late_return_pct      numeric(5,2)  NOT NULL DEFAULT 0,
    last_updated         timestamp     NOT NULL DEFAULT now(),
    PRIMARY KEY (store_id, category_name)
);

-- ---------------------------------------------------------------------
-- D. Raw-data extraction query for the detailed section
--    Saved as a view so the refresh procedure (F) runs the same logic.
--    Payments are summed per rental first, so a rental with several
--    payments still yields exactly one row; unpaid rentals get 0.00.
-- ---------------------------------------------------------------------
CREATE VIEW report.v_rental_category_extract AS
SELECT r.rental_id,
       i.store_id,
       c.name                                         AS category_name,
       f.title                                        AS film_title,
       r.rental_date,
       r.return_date,
       f.rental_duration                              AS allowed_rental_days,
       report.classify_return_status(r.rental_date,
                                     r.return_date,
                                     f.rental_duration) AS return_status,
       COALESCE(p.amount_paid, 0)::numeric(7,2)       AS amount_paid
FROM public.rental        r
JOIN public.inventory     i  ON i.inventory_id = r.inventory_id
JOIN public.film          f  ON f.film_id      = i.film_id
JOIN public.film_category fc ON fc.film_id     = f.film_id
JOIN public.category      c  ON c.category_id  = fc.category_id
LEFT JOIN (
        SELECT rental_id, SUM(amount) AS amount_paid
        FROM public.payment
        GROUP BY rental_id
     ) p ON p.rental_id = r.rental_id;

-- ---------------------------------------------------------------------
-- E. Trigger: keep the summary current as each detail row is inserted
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION report.trg_detail_to_summary()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO report.category_summary AS s
           (store_id, category_name, rental_count, total_revenue,
            late_return_count, not_returned_count, late_return_pct, last_updated)
    VALUES (NEW.store_id,
            NEW.category_name,
            1,
            NEW.amount_paid,
            CASE WHEN NEW.return_status = 'Late'         THEN 1 ELSE 0 END,
            CASE WHEN NEW.return_status = 'Not Returned' THEN 1 ELSE 0 END,
            CASE WHEN NEW.return_status = 'Late'         THEN 100 ELSE 0 END,
            now())
    ON CONFLICT (store_id, category_name) DO UPDATE
       SET rental_count       = s.rental_count + 1,
           total_revenue      = s.total_revenue + EXCLUDED.total_revenue,
           late_return_count  = s.late_return_count + EXCLUDED.late_return_count,
           not_returned_count = s.not_returned_count + EXCLUDED.not_returned_count,
           late_return_pct    = round(100.0 * (s.late_return_count + EXCLUDED.late_return_count)
                                      / (s.rental_count + 1), 2),
           last_updated       = now();
    RETURN NULL;  -- AFTER trigger: return value is ignored
END;
$$;

CREATE TRIGGER detail_insert_updates_summary
AFTER INSERT ON report.rental_category_detail
FOR EACH ROW
EXECUTE FUNCTION report.trg_detail_to_summary();

-- ---------------------------------------------------------------------
-- F. Stored procedure: clear both tables and reload them
--    * TRUNCATE empties detail and summary together, so the summary
--      never keeps stale totals and never double counts.
--    * The INSERT uses the view from D; the trigger from E rebuilds
--      the summary row by row as the detail rows arrive.
--    * The whole call is one transaction. If the reconciliation check
--      fails, the exception rolls everything back to the prior state.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE report.refresh_category_report()
LANGUAGE plpgsql
AS $$
DECLARE
    v_detail_rows   integer;
    v_summary_rows  integer;
    v_summary_count bigint;
    v_detail_rev    numeric;
    v_summary_rev   numeric;
BEGIN
    TRUNCATE TABLE report.rental_category_detail, report.category_summary;

    INSERT INTO report.rental_category_detail
           (rental_id, store_id, category_name, film_title, rental_date,
            return_date, allowed_rental_days, return_status, amount_paid)
    SELECT rental_id, store_id, category_name, film_title, rental_date,
           return_date, allowed_rental_days, return_status, amount_paid
    FROM report.v_rental_category_extract;

    SELECT count(*), COALESCE(sum(amount_paid), 0)
      INTO v_detail_rows, v_detail_rev
      FROM report.rental_category_detail;

    SELECT count(*), COALESCE(sum(rental_count), 0), COALESCE(sum(total_revenue), 0)
      INTO v_summary_rows, v_summary_count, v_summary_rev
      FROM report.category_summary;

    IF v_detail_rows <> v_summary_count OR v_detail_rev <> v_summary_rev THEN
        RAISE EXCEPTION 'Refresh rolled back: detail (% rows, $%) does not match summary (% rentals, $%)',
                        v_detail_rows, v_detail_rev, v_summary_count, v_summary_rev;
    END IF;

    RAISE NOTICE 'Refresh complete: % detail rows, % summary rows, revenue $%',
                 v_detail_rows, v_summary_rows, v_detail_rev;
END;
$$;

-- ---------------------------------------------------------------------
-- G. Initial load and report output
-- ---------------------------------------------------------------------
CALL report.refresh_category_report();

-- Summary report: categories ranked by revenue within each store.
SELECT store_id,
       RANK() OVER (PARTITION BY store_id ORDER BY total_revenue DESC) AS revenue_rank,
       category_name, rental_count, total_revenue,
       late_return_count, not_returned_count, late_return_pct
FROM report.category_summary
ORDER BY store_id, revenue_rank, category_name;

-- Detailed report sample: most recent rentals.
SELECT * FROM report.rental_category_detail
ORDER BY rental_date DESC, rental_id
LIMIT 10;

-- =====================================================================
-- T. Tests (read-only against public; report changes in T3 roll back)
-- =====================================================================

-- T1. Transformation function: all three outcomes and the boundary.
SELECT 'T1' AS test, label, result, expected,
       CASE WHEN result = expected THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM (VALUES
  ('Not returned',          report.classify_return_status('2005-06-01 10:00', NULL, 3),                  'Not Returned'),
  ('Returned early',        report.classify_return_status('2005-06-01 10:00', '2005-06-02 09:00', 3),    'On Time'),
  ('Exactly at limit',      report.classify_return_status('2005-06-01 10:00', '2005-06-04 10:00', 3),    'On Time'),
  ('One second past limit', report.classify_return_status('2005-06-01 10:00', '2005-06-04 10:00:01', 3), 'Late')
) AS t(label, result, expected);

-- T2. Extraction: one detail row per source rental, no orphans, no duplicates,
--     revenue equals the payment table total.
SELECT 'T2' AS test,
       (SELECT count(*) FROM public.rental)                         AS source_rentals,
       (SELECT count(*) FROM report.rental_category_detail)         AS detail_rows,
       (SELECT count(DISTINCT rental_id) FROM report.rental_category_detail) AS distinct_rentals,
       (SELECT sum(amount) FROM public.payment)                     AS source_payment_total,
       (SELECT sum(amount_paid) FROM report.rental_category_detail) AS detail_revenue,
       CASE WHEN (SELECT count(*) FROM public.rental) = (SELECT count(*) FROM report.rental_category_detail)
             AND (SELECT count(*) FROM report.rental_category_detail)
                 = (SELECT count(DISTINCT rental_id) FROM report.rental_category_detail)
             AND (SELECT sum(amount) FROM public.payment) = (SELECT sum(amount_paid) FROM report.rental_category_detail)
            THEN 'PASS' ELSE 'FAIL' END AS outcome;

SELECT 'T2b' AS test, return_status, count(*) AS rentals
FROM report.rental_category_detail
GROUP BY return_status ORDER BY return_status;

-- T3. Trigger: insert test detail rows inside a transaction, check the
--     summary moved by exactly those amounts, then roll back.
BEGIN;
CREATE TEMP TABLE summary_before ON COMMIT DROP AS
SELECT * FROM report.category_summary WHERE store_id = 1 AND category_name = 'Action';

INSERT INTO report.rental_category_detail
       (rental_id, store_id, category_name, film_title, rental_date,
        return_date, allowed_rental_days, return_status, amount_paid)
VALUES (-1, 1, 'Action',       'TEST FILM', '2006-03-01 10:00', '2006-03-09 10:00', 3,
        report.classify_return_status('2006-03-01 10:00', '2006-03-09 10:00', 3), 4.99),
       (-2, 1, 'Test Category','TEST FILM', '2006-03-01 10:00', NULL, 3,
        report.classify_return_status('2006-03-01 10:00', NULL, 3), 0.00);

SELECT 'T3' AS test, 'existing key' AS check_type,
       b.rental_count AS count_before, a.rental_count AS count_after,
       b.total_revenue AS revenue_before, a.total_revenue AS revenue_after,
       b.late_return_count AS late_before, a.late_return_count AS late_after,
       CASE WHEN a.rental_count = b.rental_count + 1
             AND a.total_revenue = b.total_revenue + 4.99
             AND a.late_return_count = b.late_return_count + 1
             AND a.late_return_pct = round(100.0 * a.late_return_count / a.rental_count, 2)
            THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM summary_before b
JOIN report.category_summary a USING (store_id, category_name);

SELECT 'T3b' AS test, 'new key' AS check_type, store_id, category_name, rental_count,
       not_returned_count,
       CASE WHEN rental_count = 1 AND not_returned_count = 1 THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM report.category_summary
WHERE category_name = 'Test Category';
ROLLBACK;

SELECT 'T3c' AS test, 'rollback removed test rows' AS check_type,
       (SELECT count(*) FROM report.rental_category_detail WHERE rental_id < 0) AS test_rows_left,
       (SELECT count(*) FROM report.category_summary WHERE category_name = 'Test Category') AS test_summary_left,
       CASE WHEN NOT EXISTS (SELECT 1 FROM report.rental_category_detail WHERE rental_id < 0)
             AND NOT EXISTS (SELECT 1 FROM report.category_summary WHERE category_name = 'Test Category')
            THEN 'PASS' ELSE 'FAIL' END AS outcome;

-- T4. Summary reconciliation: trigger-built summary must equal a fresh
--     GROUP BY of the detail table (both directions of EXCEPT empty).
WITH recomputed AS (
    SELECT store_id, category_name,
           count(*)::integer                                          AS rental_count,
           sum(amount_paid)::numeric(10,2)                            AS total_revenue,
           count(*) FILTER (WHERE return_status = 'Late')::integer         AS late_return_count,
           count(*) FILTER (WHERE return_status = 'Not Returned')::integer AS not_returned_count,
           round(100.0 * count(*) FILTER (WHERE return_status = 'Late') / count(*), 2)::numeric(5,2) AS late_return_pct
    FROM report.rental_category_detail
    GROUP BY store_id, category_name
), stored AS (
    SELECT store_id, category_name, rental_count, total_revenue,
           late_return_count, not_returned_count, late_return_pct
    FROM report.category_summary
)
SELECT 'T4' AS test,
       (SELECT count(*) FROM stored)     AS summary_rows,
       (SELECT count(*) FROM recomputed) AS recomputed_rows,
       (SELECT count(*) FROM (SELECT * FROM stored EXCEPT SELECT * FROM recomputed) x) AS stored_not_in_recomputed,
       (SELECT count(*) FROM (SELECT * FROM recomputed EXCEPT SELECT * FROM stored) x) AS recomputed_not_in_stored,
       CASE WHEN NOT EXISTS (SELECT * FROM stored EXCEPT SELECT * FROM recomputed)
             AND NOT EXISTS (SELECT * FROM recomputed EXCEPT SELECT * FROM stored)
            THEN 'PASS' ELSE 'FAIL' END AS outcome;

-- T5. Full refresh: run the procedure twice more; totals must be identical
--     each time (no duplicates, no stale aggregates).
CREATE TEMP TABLE refresh_runs (run_no int, detail_rows bigint, summary_rows bigint,
                                summary_rentals bigint, summary_revenue numeric);
INSERT INTO refresh_runs
SELECT 1, (SELECT count(*) FROM report.rental_category_detail), count(*), sum(rental_count), sum(total_revenue)
FROM report.category_summary;
CALL report.refresh_category_report();
INSERT INTO refresh_runs
SELECT 2, (SELECT count(*) FROM report.rental_category_detail), count(*), sum(rental_count), sum(total_revenue)
FROM report.category_summary;
CALL report.refresh_category_report();
INSERT INTO refresh_runs
SELECT 3, (SELECT count(*) FROM report.rental_category_detail), count(*), sum(rental_count), sum(total_revenue)
FROM report.category_summary;

SELECT 'T5' AS test, r.*,
       CASE WHEN (SELECT count(DISTINCT (detail_rows, summary_rows, summary_rentals, summary_revenue))
                  FROM refresh_runs) = 1
            THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM refresh_runs r ORDER BY run_no;

-- T6. Source tables unchanged: compare fingerprints from section 0.
WITH after AS (
SELECT 'rental'        AS table_name, count(*) AS row_count,
       md5(string_agg(r::text, '|' ORDER BY r.rental_id))   AS content_md5 FROM public.rental r
UNION ALL
SELECT 'payment',       count(*), md5(string_agg(p::text, '|' ORDER BY p.payment_id))  FROM public.payment p
UNION ALL
SELECT 'inventory',     count(*), md5(string_agg(i::text, '|' ORDER BY i.inventory_id)) FROM public.inventory i
UNION ALL
SELECT 'film',          count(*), md5(string_agg(f.film_id || ':' || f.title || ':' || f.rental_duration, '|' ORDER BY f.film_id)) FROM public.film f
UNION ALL
SELECT 'film_category', count(*), md5(string_agg(fc::text, '|' ORDER BY fc.film_id)) FROM public.film_category fc
UNION ALL
SELECT 'category',      count(*), md5(string_agg(c::text, '|' ORDER BY c.category_id)) FROM public.category c
)
SELECT 'T6' AS test, b.table_name, b.row_count AS rows_before, a.row_count AS rows_after,
       CASE WHEN a.row_count = b.row_count AND a.content_md5 = b.content_md5
            THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM report.test_source_fingerprint b
JOIN after a USING (table_name)
ORDER BY b.table_name;

-- T7. Failure safety: make the refresh fail on purpose and prove both
--     tables keep their previous contents. The trigger is disabled inside
--     a transaction, so the summary stays empty and the procedure's
--     reconciliation check raises an exception. ROLLBACK re-enables it.
CREATE TEMP TABLE t7_before AS
SELECT (SELECT count(*) FROM report.rental_category_detail) AS detail_rows,
       (SELECT count(*) FROM report.category_summary)       AS summary_rows,
       (SELECT sum(total_revenue) FROM report.category_summary) AS summary_revenue;

BEGIN;
ALTER TABLE report.rental_category_detail DISABLE TRIGGER detail_insert_updates_summary;
DO $$
BEGIN
    CALL report.refresh_category_report();
    RAISE NOTICE 'T7: refresh unexpectedly succeeded';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'T7: refresh failed as intended -> %', SQLERRM;
END;
$$;
SELECT 'T7' AS test, b.detail_rows AS detail_before,
       (SELECT count(*) FROM report.rental_category_detail) AS detail_after,
       b.summary_rows AS summary_before,
       (SELECT count(*) FROM report.category_summary) AS summary_after,
       CASE WHEN b.detail_rows  = (SELECT count(*) FROM report.rental_category_detail)
             AND b.summary_rows = (SELECT count(*) FROM report.category_summary)
             AND b.summary_revenue = (SELECT sum(total_revenue) FROM report.category_summary)
            THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM t7_before b;
ROLLBACK;

SELECT 'T7b' AS test, tgname, tgenabled,
       CASE WHEN tgenabled = 'O' THEN 'PASS' ELSE 'FAIL' END AS outcome
FROM pg_trigger WHERE tgname = 'detail_insert_updates_summary';

/* ---------------------------------------------------------------------
   F1. Scheduler (pg_cron). Requires in postgresql.conf:
         shared_preload_libraries = 'pg_cron'
         cron.database_name       = 'dvdrental'
       then, once, as a superuser in dvdrental:
         CREATE EXTENSION IF NOT EXISTS pg_cron;
         SELECT cron.schedule('refresh-category-report', '0 2 * * 1',
                              'CALL report.refresh_category_report()');
       Runs every Monday at 02:00 server time. Review runs with:
         SELECT * FROM cron.job_run_details ORDER BY start_time DESC;
   --------------------------------------------------------------------- */
