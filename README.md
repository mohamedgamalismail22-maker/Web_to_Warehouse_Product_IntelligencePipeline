# Appliance Retail Data Warehouse (`appliance_dw`)

A PostgreSQL 16 data warehouse that combines

* the **MySQL ERP** `appliance_erp` (all 24 tables), and
* the **scraped web catalog** `all_scraped_data.csv` (every SKU, including products the ERP does not carry),

loaded every day by a Python ETL (pandas, SQLAlchemy, PyMySQL, psycopg2) that is safe to rerun.

---

## Contents

1. [Architecture at a glance](#1-architecture-at-a-glance)
2. [Project structure](#2-project-structure)
3. [Requirements](#3-requirements)
4. [Setup on Windows, step by step](#4-setup-on-windows-step-by-step)
5. [Initial load](#5-initial-load)
6. [Scheduling the daily job (Task Scheduler)](#6-scheduling-the-daily-job-task-scheduler)
7. [What one run does](#7-what-one-run-does)
8. [Reruns and idempotency](#8-reruns-and-idempotency)
9. [Seed files maintained by the purchasing team](#9-seed-files-maintained-by-the-purchasing-team)
10. [Data model](#10-data-model)
11. [Monitoring and data quality](#11-monitoring-and-data-quality)
12. [Read access for analysts and BI tools](#12-read-access-for-analysts-and-bi-tools)
13. [Command reference and exit codes](#13-command-reference-and-exit-codes)
14. [Troubleshooting](#14-troubleshooting)
15. [Tests](#15-tests)
16. [Implementation decisions, deviations and open points](#16-implementation-decisions-deviations-and-open-points)

---

## 1. Architecture at a glance

```
 MySQL appliance_erp (24 tables) --- full extract in one consistent snapshot --+
 all_scraped_data.csv ------------- read, sha256, header check, raw archive ---+
 seed/web_category_map.csv  ------- maintained by purchasing ------------------+
 seed/product_match_override.csv -- maintained by purchasing ------------------+
                                                                               |
                                                                               v
  PostgreSQL 16 database appliance_dw
  +--------+------------------------------------------------------------------+
  | stg    | 24 ERP mirrors + raw CSV rows (reloaded every run)               |
  | int    | cleaned web listings, parsed specs, permanent raw CSV archive,   |
  |        | seed files, resolved web-category map, ERP SKU keys              |
  | dw     | 16 dimensions, 15 facts, 1 bridge (star schema, SCD Type 2)      |
  | rpt    | 12 reporting views (the layer analysts and BI tools use)         |
  | etl    | batch log, step log, data-quality results and row-level issues   |
  +--------+------------------------------------------------------------------+
```

Key ideas:

* **ERP products and web products are separate dimensions.** `dw.dim_product` holds ERP products (SCD2);
  `dw.dim_market_product` holds *every* scraped SKU, including web-only ones. They are linked by
  `dw.bridge_product_match`, which records how each link was made (manual, exact SKU, SKU ignoring
  punctuation, variant family) and keeps its history.
* **Existence and availability are different things.** "Is it in the ERP?" is `erp_presence_status`;
  "can we sell it today?" is `availability_status` in the coverage snapshot (in stock, out of stock,
  not ranged in any store, inactive in the ERP, variant only, not in the ERP).
* **Nothing is thrown away.** Every CSV row is archived, every SKU gets a market-product row, facts that
  disappear from the ERP are flagged instead of deleted, and every decision keeps its lineage.

---

## 2. Project structure

```
appliance_dw/
  main.py                 command line: run, verify, init-db, check, export-category-keys
  config.py               settings from .env / environment variables, validated
  db.py                   connections, COPY loader, SQL-file runner (named steps + :parameters)
  etl_log.py              logging, batch/step bookkeeping, advisory lock, DQ recording
  extract_mysql.py        ERP extract (24 tables, consistent snapshot, streamed in chunks)
  extract_csv.py          scraped CSV reader (sha256, header check, scrape date)
  load_staging.py         staging loads, raw CSV archive, seed-file validation
  sku_rules.py            text cleaning, SKU normalisation, variant families, brand names
  spec_parser.py          specification parsing and typed attributes (capacity, size, weight ...)
  transform.py            CSV cleaning, de-duplication, categories, display names, CSV DQ checks
  load_dimensions.py      runs sql/load/10-19 (dimensions) in one transaction
  market_products.py      runs sql/load/30-33 (market products, matching, category map)
  load_facts.py           runs sql/load/40-47 (facts), one transaction per file
  verify.py               reconciliation report (sql/checks/reconciliation.sql)
  run_etl.bat             wrapper for Windows Task Scheduler
  requirements.txt        Python packages
  .env.example            settings template (copy to .env)
  .gitignore              keeps .env, logs and caches out of version control
  data/                   the scraped CSV (CSV_PATH points here by default)
  seed/                   web_category_map.csv, product_match_override.csv
  sql/
    00_create_database.sql     roles + database (run once with psql as superuser)
    01_schemas_and_roles.sql   schemas and grants
    02_etl_control.sql         etl.* tables, helper functions, batch overview view
    03_staging_tables.sql      stg.* (24 ERP mirrors + raw CSV)
    04_integration_tables.sql  int.* (web listings, specs, archive, seeds, category map)
    05_dimensions.sql          16 dimensions
    06_facts_and_bridge.sql    15 facts + bridge_product_match
    07_indexes.sql             secondary indexes
    08_seed_date_time_unknown.sql  dim_date function, dim_time, Unknown / N/A members
    09_reporting_views.sql     12 rpt views
    load/                      10-19 dimensions, 30-33 market products, 40-47 facts
    checks/                    ERP source checks and reconciliation checks
  tests/                  pytest suite (no database needed)
  logs/                   created at run time (etl_YYYYMMDD.log, scheduler_stdout.log)
  reports/                created by export-category-keys
```

---

## 3. Requirements

| Component | Version | Notes |
|---|---|---|
| PostgreSQL | 16 | target warehouse |
| MySQL | 8.0 | source ERP; a read-only user is enough |
| Python | 3.10 or newer (3.12 recommended), 64-bit | pandas 3 needs 3.11+; on 3.10 pip installs pandas 2.x, which is also supported and tested |
| Disk | grows mainly with the inventory snapshot (stores x products x days) | |

The SQL scripts use plain ASCII, so they run from any Windows console code page.

---

## 4. Setup on Windows, step by step

The examples assume the project is unzipped to `C:\appliance_dw`. Use a normal **Command Prompt**
(`cmd.exe`); PowerShell works too.

### 4.1 Install PostgreSQL 16

1. Download the PostgreSQL 16 installer for Windows (EDB) from <https://www.postgresql.org/download/windows/>.
2. Run it. Keep the components *PostgreSQL Server*, *pgAdmin 4* and *Command Line Tools*.
   Keep port **5432**. Write down the password you choose for the `postgres` superuser.
3. Add the tools to `PATH`: *System Properties > Environment Variables > Path > New* and enter
   `C:\Program Files\PostgreSQL\16\bin`.
4. Open a **new** Command Prompt and check:
   ```
   psql --version
   ```

If PostgreSQL runs on another server, allow the ETL machine in that server's `pg_hba.conf`
(`host appliance_dw dw_etl <etl-machine-ip>/32 scram-sha-256`) and reload PostgreSQL.

### 4.2 Create the database and the ETL role

```
cd /d C:\appliance_dw
psql -U postgres -h localhost -v etl_password="Choose-A-Strong-Password" -f sql\00_create_database.sql
```

This creates:

* `dw_etl` - login role used by the ETL; it owns every warehouse object,
* `dw_reader` - group role (no login) for analysts and BI tools,
* database `appliance_dw` (UTF8).

The script is safe to rerun. It does **not** change the password of an existing `dw_etl` role; to change it later:
`psql -U postgres -c "ALTER ROLE dw_etl PASSWORD 'New-Password'"`.
In `cmd.exe`, avoid `"` and `%` inside the password on the command line.

### 4.3 Create a read-only MySQL user for the ETL

Run this in MySQL as an administrator. Replace `%` by the ETL machine's host name or IP if you want to
restrict where it can connect from:

```sql
CREATE USER 'dw_reader'@'%' IDENTIFIED BY 'Another-Strong-Password';
GRANT SELECT ON appliance_erp.* TO 'dw_reader'@'%';
```

The extract reads all tables inside `START TRANSACTION WITH CONSISTENT SNAPSHOT` (InnoDB), so the
24 tables are mutually consistent even while the ERP is in use. No other privilege is needed.

### 4.4 Install Python and the packages

1. Install Python 3.12 (64-bit) from <https://www.python.org/downloads/windows/> and tick
   **Add python.exe to PATH**.
2. Create a virtual environment inside the project and install the packages:
   ```
   cd /d C:\appliance_dw
   py -3.12 -m venv .venv
   .venv\Scripts\activate
   python -m pip install --upgrade pip
   pip install -r requirements.txt
   ```
   `run_etl.bat` expects the environment exactly at `C:\appliance_dw\.venv`.

### 4.5 Configure the connections (`.env`)

```
copy .env.example .env
notepad .env
```

Fill in at least the two passwords. All settings:

| Setting | Default | Meaning |
|---|---|---|
| `MYSQL_HOST`, `MYSQL_PORT`, `MYSQL_DATABASE` | localhost, 3306, appliance_erp | ERP server |
| `MYSQL_USER`, `MYSQL_PASSWORD` | dw_reader, - | user from step 4.3 |
| `PG_HOST`, `PG_PORT`, `PG_DATABASE` | localhost, 5432, appliance_dw | warehouse server |
| `PG_USER`, `PG_PASSWORD` | dw_etl, - | role from step 4.2 |
| `CSV_PATH` | data/all_scraped_data.csv | scraped file; relative paths are relative to the project folder |
| `SCRAPE_DATE` | *(empty)* | snapshot date of the scrape. **Leave empty for the daily job**: the file's modified date (in `ETL_TIMEZONE`) is used. Set it only to load an old file. |
| `SEED_DIR` | seed | folder of the two purchasing-team files |
| `REVENUE_STATUSES` | Completed | order statuses that count as revenue (comma separated) |
| `FISCAL_YEAR_START_MONTH` | 1 | fiscal year = calendar year |
| `ETL_TIMEZONE` | Africa/Cairo | defines "today" (the business date) and the file date |
| `BUSINESS_DATE` | *(empty)* | leave empty (= today); set YYYY-MM-DD only to reload a specific day |
| `FEED_COMPLETENESS_THRESHOLD` | 0.70 | a site feed counts as completely scraped when it has at least 70 % of its previous row count; only then are its missing products marked "no longer listed" |
| `CATEGORY_LEARN_THRESHOLD` | 0.80 | share of confirmed matches that must agree before a web category is mapped automatically |
| `SIMILARITY_TOP_N`, `SIMILARITY_MIN_SCORE` | 5, 40 | similar ERP products kept per web product |
| `MYSQL_CHUNK_SIZE` | 50000 | rows fetched per round trip |
| `RECONCILIATION_TOLERANCE` | 0.01 | allowed difference for amount checks |
| `LOG_DIR`, `LOG_LEVEL` | logs, INFO | log files |

Passwords are read only from `.env` or from environment variables (environment variables win). They
are never written to logs. Keep `.env` out of version control (`.gitignore` already excludes it) and
restrict the file to the account that runs the job.

### 4.6 Create the warehouse objects and check everything

```
python main.py init-db
python main.py check
```

`init-db` runs `sql/01` to `sql/09` (schemas, tables, functions, views, Unknown members, `dim_time`).
It is safe to rerun after an upgrade of the project files.

`check` tests the MySQL connection and the 24 source tables, the PostgreSQL connection, the CSV file
and the seed files, and prints the business date that a run would use. Fix anything it reports before
the first load.

---

## 5. Initial load

```
python main.py run
```

The first run loads the full ERP history and the current CSV:

* all dimensions, with a first SCD2 version valid from 1900-01-01 (the ERP keeps no history),
* all transaction facts (sales, purchasing, payables, stock movements, list prices),
* the daily inventory snapshot from each store/product's first stock movement up to today,
* every scraped SKU in `dw.dim_market_product`, its matches in `dw.bridge_product_match`,
  the web listing snapshot, today's coverage snapshot and the similar-product list,
* the reconciliation report at the end.

On the test data set (3,000 orders, 6,700 stock movements, 237,000 inventory snapshot rows) the
first run takes about 8 seconds. The log ends with a report such as:

```
Reconciliation report
--------------------------------------------------------------------------------------
WARN  market_products_with_category  listed market products without a category: add their key to seed/web_category_map.csv
--------------------------------------------------------------------------------------
... Batch 1 SUCCEEDED
```

Then:

1. Run `python main.py run` a **second time**. Every step should report `rows_affected=0`:
   this shows that a rerun changes nothing.
2. Look at the warnings (section 11) and, together with the purchasing team, fill the seed files
   (section 9). `python main.py export-category-keys` lists the web categories that still need a mapping.
3. Try the reporting views, for example:
   ```sql
   SELECT * FROM rpt.v_revenue_daily ORDER BY order_date DESC LIMIT 20;
   SELECT * FROM rpt.v_web_only_products ORDER BY brand_name, category_name;
   SELECT * FROM rpt.v_similar_products WHERE similarity_rank = 1;
   SELECT catalog_presence, availability_status, count(*)
   FROM rpt.v_product_universe WHERE snapshot_date = current_date GROUP BY 1, 2;
   ```

---

## 6. Scheduling the daily job (Task Scheduler)

### When to run

* The business date is **today in `ETL_TIMEZONE`** when the job starts. New SCD2 versions and the
  coverage snapshot are dated with it.
* Run the job **after the stores close and after the scraper has written the day's CSV to `CSV_PATH`**,
  for example at 23:30. (The inventory snapshot is rebuilt from the changed day onward, so a day is always
  complete after the next run, whatever the start time.)
* Task Scheduler uses the Windows clock of the machine; `ETL_TIMEZONE` is independent of it.

### Create the task from the command line

Run in an **administrator** Command Prompt. Use a dedicated Windows account that can read the project
folder; `/RP *` asks for its password:

```
schtasks /Create /TN "appliance_dw\Daily ETL" /TR "C:\appliance_dw\run_etl.bat" /SC DAILY /ST 23:30 /RU "YOURDOMAIN\svc_appliance_etl" /RP * /RL LIMITED /F
```

If the folder path contains spaces, quote it like this: `/TR "\"C:\My Folder\appliance_dw\run_etl.bat\""`.

### Or create it in the Task Scheduler window

1. *Task Scheduler > Action > Create Task...* (not "Basic Task").
2. **General**: name `appliance_dw Daily ETL`; *Run whether user is logged on or not*;
   choose the service account.
3. **Triggers > New**: *Daily*, 23:30.
4. **Actions > New**: *Start a program*, Program `C:\appliance_dw\run_etl.bat`
   (the script switches to its own folder, so *Start in* can stay empty).
5. **Settings**: tick *Stop the task if it runs longer than* 2 hours; choose
   *Do not start a new instance* if the task is already running.

### Check the result

* `schtasks /Query /TN "appliance_dw\Daily ETL" /V /FO LIST` shows **Last Result**: `0` is success; the
  other values are the exit codes in section 13.
* `logs\scheduler_stdout.log` collects the console output of every scheduled run;
  `logs\etl_YYYYMMDD.log` is the detailed log of the day.
* In the database: `SELECT * FROM etl.v_batch_overview ORDER BY batch_id DESC LIMIT 10;`

`run_etl.bat` passes its arguments to `main.py run`, so `run_etl.bat --only verify` also works.

---

## 7. What one run does

| Step | What happens | Transaction |
|---|---|---|
| `extract` | checks that the 24 ERP tables have the expected columns; reads them all inside one consistent snapshot and replaces `stg.*` (row counts verified); reads the CSV (sha256, header check, scrape date) into `stg.web_product_raw` and the permanent archive `int.web_product_raw_archive`; validates and loads the two seed files | staging: one |
| `transform` | cleans the CSV (text, SKU, brand, price, category, specs, sizes in mm, weights), drops landing pages and duplicate rows per site and SKU (all kept in the archive), writes `int.web_product` and `int.web_product_spec`; runs the ERP source checks. **ERROR-level source problems stop the batch here, before any warehouse table changes.** | one |
| `dimensions` | `sql/load/10-19`: date, brand, category tree, web source, scrape batch, store, customer, employee (SCD2), supplier, channel, payment method, campaign, order profile, product (SCD2) | one |
| `market` | `sql/load/30-33`: upserts every scraped SKU into `dim_market_product`, matches SKUs to ERP products, resolves the web category map, sets presence status, category, brand and display name | one |
| `facts` | `sql/load/40-47`: sales, purchasing, payables, product lists and prices, stock movements, inventory snapshot, web listings, coverage, similarity | one per file |
| `verify` | reconciliation (counts and sums, staging versus warehouse) and catalog rules; prints the report | - |

Every step writes a row to `etl.step_run` with its row counts; every check writes to `etl.dq_result`;
every problem record (a bad CSV row, an unmapped category, a SKU to review) writes to `etl.dq_issue`.

---

## 8. Reruns and idempotency

A rerun with unchanged sources changes **nothing**, and a rerun after a failure finishes the job. This
is how:

* **Staging** is truncated and reloaded in one transaction.
* **Dimensions and facts are upserts** on their business keys (`INSERT ... ON CONFLICT DO UPDATE`).
  A row is only updated when a value really differs (`IS DISTINCT FROM`), so unchanged rows are not touched
  and `rows_affected` is 0.
* **SCD2 dimensions** keep one version per business key per day. A second change on the same business
  date overwrites that day's version instead of adding another. Keys deleted in the ERP get their current
  version closed.
* **Facts are never deleted.** Rows that disappear from the ERP get `is_deleted_in_source = true`; the
  `rpt` views exclude them.
* **Derived tables** are rebuilt inside one transaction: the coverage snapshot of the business date,
  the similarity list, and the **inventory snapshot from the earliest day that changed**. When a stock
  movement is added, changed or removed in the ERP (even in the past), the snapshot is rebuilt from that
  day; otherwise only today's rows are rebuilt. The result is identical to a full rebuild (tested).
  `python main.py run --full-snapshot` forces a full rebuild.
* **The raw CSV archive** is keyed by file sha256 and row number; loading the same file again adds nothing.
  Web listings are keyed by scrape batch, site and market product.
* **Only one run at a time**: a PostgreSQL advisory lock; a second run exits with code 3 and changes nothing.
* **No accidental back-dating**: a business date before the last successful run is refused unless you
  add `--allow-backdate`.
* **After a failure**, just run again. Each step either committed or rolled back completely, and the
  next run converges. `--from-step facts` restarts at a step and reuses the data already staged.

---

## 9. Seed files maintained by the purchasing team

Both files are UTF-8 CSV with a header row. Edit them in Excel (*Save as CSV UTF-8*) or a text editor.
They are read again on **every run**; the next run applies any change. Invalid rows are skipped and
reported in `etl.dq_issue` (`source = 'SEED'`).

### 9.1 `seed/web_category_map.csv` - which ERP category a web category belongs to

| Column | Content |
|---|---|
| `key_type` | `URL_PATH` or `FEED_CATEGORY` |
| `key_value` | for `URL_PATH`: site and category folder of the product URL, e.g. `midea.com/refrigerators/top-mount-refrigerators`; for `FEED_CATEGORY`: `feed code|web category`, e.g. `elaraby_sharp_refrigerators_en|Sharp Plasmacluster Refrigerators` (case does not matter) |
| `erp_category_name` | exact ERP category name, or |
| `erp_category_id` | ERP category id (wins when both are given) |
| `notes` | free text |

Example:

```
key_type,key_value,erp_category_name,erp_category_id,notes
FEED_CATEGORY,elaraby_sharp_refrigerators_en|Sharp Plasmacluster Refrigerators,Refrigerators,,
URL_PATH,toshiba-lifestyle.com/laundry/front-load-washer-dryer,Washer Dryers,,
```

* A web product that is matched to an ERP product always takes the ERP product's category.
* For the others (web-only, candidates, variants) the category comes from this file. Keys that are not
  in the file are **learned** automatically when at least 80 % of the confirmed matches with that key
  share one ERP category. A manual row always wins over a learned one.
* `python main.py export-category-keys` writes `reports\category_keys_report.csv`: every key with its
  number of listed and web-only products, the current mapping (MANUAL / LEARNED / none) and sample
  products. Copy the unmapped keys into the seed file.
* A row whose ERP category does not exist is an **ERROR**: the data is still loaded, but the batch ends
  with exit code 2 so somebody looks at it.

### 9.2 `seed/product_match_override.csv` - manual match decisions

| Column | Content |
|---|---|
| `web_sku` | SKU as on the web site |
| `erp_manufacturer_sku` | `manufacturer_sku` of the ERP product |
| `decision` | `CONFIRM` or `REJECT` |
| `decided_by`, `decided_at`, `note` | who, when (YYYY-MM-DD) and why; kept in the bridge |

Example:

```
web_sku,erp_manufacturer_sku,decision,decided_by,decided_at,note
VC-BL200(B),TOSH-VC-BL200,CONFIRM,Purchasing - Mona,2026-12-11,ERP uses an internal code
SJ-GV73J-SL,SJ-GV73J-RD,REJECT,Purchasing - Mona,2026-12-12,silver is a separate line
```

* SKUs are compared after normalisation (trimmed, upper case, no spaces).
* **CONFIRM** links the two products even when the SKUs differ. It takes precedence over automatic
  matches; an automatic match that conflicts with it is shown as a CANDIDATE until you REJECT it.
* **REJECT** blocks the automatic link (confirmed, variant or candidate) for that pair; it is kept as a
  REJECTED row in the bridge for lineage.
* Rows that name a SKU that does not exist have no effect and are reported as WARN.
* What to review: `SELECT * FROM rpt.v_web_only_products WHERE needs_match_review;` and the
  `MATCH_CANDIDATE` / `MATCH_BRAND_CONFLICT` rows in `etl.dq_issue`.

---

## 10. Data model

### 10.1 Schemas

| Schema | Content | Who uses it |
|---|---|---|
| `stg` | 1:1 copies of the 24 ERP tables + raw CSV rows of the current file | ETL only |
| `int` | cleaned web listings, parsed specs, raw CSV archive (all files ever loaded), seed files, resolved category map, normalised ERP SKUs | ETL, data stewards |
| `dw` | dimensions, facts, bridge | power users |
| `rpt` | reporting views | analysts, BI tools |
| `etl` | batch and step log, DQ results and issues, rebuild requests, helper functions | operations |

### 10.2 Dimensions (`dw`)

| Dimension | Type | Notes |
|---|---|---|
| `dim_date` | static | Friday/Saturday weekend, week starting Saturday, fiscal year from `FISCAL_YEAR_START_MONTH` |
| `dim_time` | static | minute of day (HHMM) |
| `dim_brand` | type 1 | ERP brands and web-only brands (outrigger of both product dimensions) |
| `dim_product_category` | type 1 | ERP category tree flattened to level 1-3 |
| `dim_product` | **SCD2** | ERP products |
| `dim_store`, `dim_customer`, `dim_employee` | **SCD2** | customer phone is masked in `rpt.v_customer` |
| `dim_supplier`, `dim_sales_channel`, `dim_payment_method`, `dim_campaign` | type 1 | |
| `dim_order_profile` | junk | order status x delivery method, with `is_revenue` |
| `dim_web_source` | type 1 | site and feed of the scraper |
| `dim_scrape_batch` | audit | one row per CSV file (sha256, scrape date, row counts per feed) |
| `dim_market_product` | type 1 + history in facts | every scraped SKU, web attributes, ERP link and presence status |

Special members: `-1` = Unknown, `-2` = "Not in ERP" (`dim_product`) / "No web listing"
(`dim_market_product`), `0` = "No campaign", date keys `-1` (unknown) and `99991231` (open-ended).

### 10.3 Facts (`dw`)

| Fact | Grain |
|---|---|
| `fact_sales_line` | order line |
| `fact_sales_order` | order (totals, delivery fee, paid amount and balance, line count) |
| `fact_sales_payment` | order payment |
| `fact_purchase_order_line` | PO line (accumulating: ordered, received, open quantity) |
| `fact_goods_receipt_line` | goods receipt line |
| `fact_ap_invoice` | supplier invoice (accumulating: paid, outstanding, due date, days to settle, GRN match variance) |
| `fact_ap_payment` | supplier payment |
| `fact_inventory_movement` | ERP stock movement |
| `fact_inventory_daily_snapshot` | store x product x day; valued at last receipt cost |
| `fact_store_assortment` | store x product listed in the ERP (current state) |
| `fact_supplier_catalog` | supplier x product (current state) |
| `fact_product_list_price` | list price validity period (VAT-inclusive) |
| `fact_web_listing_snapshot` | scrape batch x site x market product: web price, listing details, presence at that time |
| `fact_product_coverage_snapshot` | business date x product universe (ERP products + listed web products without a confirmed match) |
| `fact_product_similarity` | web product x similar ERP product (top 5, score >= 40) |
| `bridge_product_match` | market product x ERP product, SCD2 on the match decision |

Money: ERP prices are **VAT-inclusive** (list price, line totals); the facts carry both the VAT-inclusive
amount and the amount excluding VAT. Revenue counts only orders whose status is in `REVENUE_STATUSES`
(Completed). Web prices are consumer prices in EGP.

### 10.4 Status fields of the web catalog

| Field | Values |
|---|---|
| `dim_market_product.erp_presence_status` | `IN_ERP_ACTIVE`, `IN_ERP_INACTIVE`, `VARIANT_IN_ERP` (another colour/region of the same family is in the ERP), `CANDIDATE` (needs a decision), `NOT_IN_ERP` |
| `dim_market_product.is_carried` | true for an active confirmed match, or a variant with an active sibling in the ERP |
| `dim_market_product.is_currently_listed` | false once the product is missing from a completely scraped feed |
| coverage `catalog_presence` | `BOTH`, `ERP_ONLY`, `WEB_ONLY`, `VARIANT_CARRIED` |
| coverage `availability_status` | `IN_STOCK`, `OUT_OF_STOCK`, `NOT_RANGED` (in no store's assortment), `ERP_INACTIVE`, `VARIANT_IN_ERP`, `NOT_IN_ERP` |

### 10.5 Reporting views (`rpt`)

| View | Purpose |
|---|---|
| `v_sales_line`, `v_sales_order` | sales with all descriptive attributes |
| `v_revenue_daily` | revenue, VAT, cost, gross profit per day, store and channel (revenue statuses only) |
| `v_inventory_position` | latest stock per store and product, value, reorder flags |
| `v_ap_ageing` | open supplier invoices by ageing bucket |
| `v_supplier_delivery` | supplier lead time and fill rate |
| `v_customer` | customers (phone masked) |
| `v_product_universe` | coverage snapshot: ERP and web products side by side |
| `v_web_only_products` | web products not carried (NOT_IN_ERP and CANDIDATE) with specs and price |
| `v_market_gap_by_category` | per brand and category: carried products and variants versus web-only products, with price ranges |
| `v_similar_products` | for each web product the most similar ERP products and the score parts |
| `v_web_price_comparison` | web price versus ERP list price for matched products |

---

## 11. Monitoring and data quality

```sql
-- last runs
SELECT * FROM etl.v_batch_overview ORDER BY batch_id DESC LIMIT 10;

-- failed checks of the last run
SELECT check_group, check_name, severity, failed_count, total_count, details
FROM etl.dq_result
WHERE batch_id = (SELECT max(batch_id) FROM etl.batch_run) AND NOT passed
ORDER BY severity, check_name;

-- row-level issues of the last run
SELECT source, entity, entity_key, issue_code, severity, details
FROM etl.dq_issue
WHERE batch_id = (SELECT max(batch_id) FROM etl.batch_run)
ORDER BY severity, issue_code;

-- step timings and row counts
SELECT step_name, status, rows_affected, finished_at - started_at AS duration, details
FROM etl.step_run WHERE batch_id = (SELECT max(batch_id) FROM etl.batch_run) ORDER BY step_run_id;
```

Severity:

* **ERROR**: something is wrong with the data or the load. ERP source errors (for example a cycle in the
  category tree) stop the batch *before* the warehouse changes. Reconciliation errors and seed-file
  errors end the batch with exit code 2 after loading.
* **WARN**: data that needs a person (unmapped web categories, match candidates, brand conflicts,
  suspicious sizes or weights, payments that do not add up to the order total, ...). The batch succeeds.
* **INFO**: counts for information (duplicates removed, centimetres converted to millimetres, ...).

The reconciliation compares every fact with staging (row counts and key sums), checks the closing stock
of the business date against the movement totals, checks that every CSV row and SKU is accounted for,
that no product has two confirmed matches, and that the coverage universe is complete.

---

## 12. Read access for analysts and BI tools

`dw_reader` can read the `dw` and `rpt` schemas (also tables created later). Give each person their own login:

```sql
CREATE ROLE analyst_name LOGIN PASSWORD 'Their-Password' IN ROLE dw_reader;
```

Point BI tools (Power BI, Excel, Metabase ...) at the `rpt` views; they hide technical columns, exclude
rows deleted in the ERP and mask customer phone numbers.

---

## 13. Command reference and exit codes

```
python main.py [--env-file PATH] run [--from-step STEP] [--only STEP ...] [--full-snapshot] [--allow-backdate]
python main.py verify
python main.py init-db
python main.py check
python main.py export-category-keys [--out PATH]
```

Steps: `extract`, `transform`, `dimensions`, `market`, `facts`, `verify`.

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | success (warnings are possible) | review WARN issues from time to time |
| 1 | the batch failed; nothing after the failing step was committed | read the log, fix, run again |
| 2 | data loaded, but ERROR checks failed (reconciliation or seed file) | see the failed checks (section 11) |
| 3 | another run holds the lock; nothing was done | wait, or check for a hanging process |
| 4 | configuration problem (missing setting, refused back-dating, missing virtual environment) | read the message |

---

## 14. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `'psql' is not recognized` | add `C:\Program Files\PostgreSQL\16\bin` to `PATH`, open a new window |
| `password authentication failed for user "dw_etl"` | `PG_PASSWORD` in `.env` differs from the role; reset it with `ALTER ROLE dw_etl PASSWORD '...'` |
| `Access denied for user 'dw_reader'` (MySQL) | wrong password or host in the `CREATE USER`; re-run the GRANT of step 4.3 |
| `cryptography package is required` | MySQL 8 login method; `pip install -r requirements.txt` installs it |
| `MySQL schema problem: ...` from `check` | the ERP table or column names differ from the expected 24 tables; the message names the table |
| `... is missing columns ...` or `... is not UTF-8 encoded` | the scraper changed its columns or encoding; compare the file with `CSV_COLUMNS` in `extract_csv.py`, save it as UTF-8 |
| `Scrape date ... is after the business date` | `SCRAPE_DATE` is in the future, or the file's modified date is; fix the setting or the file |
| `Business date ... is before the last successful run` | `BUSINESS_DATE` is set to an old day; empty it, or add `--allow-backdate` on purpose |
| exit code 3 although nothing runs | a crashed run's connection is still open; the lock is released when that PostgreSQL session ends (`SELECT pid, state, query_start FROM pg_stat_activity WHERE datname = 'appliance_dw';`) |
| exit code 2 | `SELECT * FROM etl.dq_result WHERE NOT passed AND severity = 'ERROR' ORDER BY dq_result_id DESC;` |
| batch stopped in `transform` with an ERP check | the ERP data has a structural problem (named in the log); fix it in the ERP and run again |
| strange characters in `scheduler_stdout.log` | harmless; the detailed log `logs\etl_YYYYMMDD.log` is always UTF-8 |

---

## 15. Tests

```
.venv\Scripts\activate
python -m pytest
```

82 tests, no database needed: SKU normalisation and variant families, specification parsing, the CSV
transform on the real file (119 rows -> 113 listings, 6 duplicate rows, 6 landing pages, 3 centimetre
conversions), price parsing, and static checks on every SQL file (it exists, is ASCII, has unique step
names and uses only known parameters).

The full pipeline was tested end to end on PostgreSQL 16.15 and MySQL 8.0.46 with the real CSV and a
synthetic ERP data set created from your `create_database.sql` (no ERP data was provided). The tests
covered:

* the initial load;
* reruns with 0 changes;
* SCD2 changes on a later day, and a second change on the same day;
* a new ERP product matching a web-only SKU;
* manual CONFIRM and REJECT;
* a product deactivated and a product deleted in the ERP;
* a deleted order line;
* a second scrape where one feed was missing and two products dropped out of a complete feed;
* an invalid seed row;
* past stock movements that were edited, moved, re-costed and deleted (incremental snapshot = full rebuild);
* the back-dating guard;
* pandas 2.2 and 3.0.

---

## 16. Implementation decisions, deviations and open points

These are the places where the implementation had to decide something the design or the sources did
not settle, with the proposed way forward.

1. **MySQL UNSIGNED types are widened.** PostgreSQL has no unsigned integers, so `SMALLINT UNSIGNED`
   becomes `integer` and `INT UNSIGNED` becomes `bigint` in staging. Surrogate keys were widened the
   same way (`integer`/`bigint` instead of the smaller types in the ERD), so no ERP id can overflow.
   No action needed.
2. **The ERP has no internal SKU in the CSV.** A comment in the ERP DDL mentions an internal SKU, but the
   CSV has only the manufacturer SKU. Matching therefore uses `product.manufacturer_sku` against the
   web SKU; ERP products recorded with an internal code need a CONFIRM row in
   `product_match_override.csv`. *Proposal:* if the scraper can capture the retailer's own item code,
   add it as a column and as a fifth match rule.
3. **Similarity scores of web-only products can never reach 100.** The variant component (15 points)
   only applies when a web product shares a variant family with an ERP product, which makes it
   `VARIANT_IN_ERP` rather than web-only. Capacity (25 points) is 0 in categories without a capacity
   (fans, kettles), so there the maximum is 60. The similarity list is therefore computed for all
   market products without a confirmed match (web-only, candidates and variants), with your weights
   unchanged. *Options:* keep it as it is (scores stay comparable across categories), or rescale
   each score to the points that are achievable in its category (a small change in
   `sql/load/47_fact_similarity.sql`). Tell us which you prefer.
4. **Variant SKUs are separate products** (your answer 2): `SJ-GV73J-RD` and `SJ-GV73J-SL` stay two
   market products in variant family `SJ-GV73J`. If only one colour is in the ERP, the other is
   `VARIANT_IN_ERP` with `is_carried = true` and appears in coverage as `VARIANT_CARRIED`. The real CSV
   has 11 variant families covering 26 SKUs.
5. **Delisting needs a complete feed.** A product missing from the new file is marked "no longer listed"
   only when its site feed was scraped with at least 70 % of the previous row count. A feed that is
   missing or truncated (scraper failure) never delists products. The coverage snapshot contains
   only currently listed web products; delisted ones stay in `dim_market_product` and in the listing
   history.
6. **Inventory valuation** uses the last goods-receipt cost of the product **in that store** up to the
   day (your answer 6). The ERP keeps no history of `store_product`, so `reorder_level` and `is_ranged`
   of a past day are the values known when that day was built (the initial load uses today's values
   for all history).
7. **Incremental inventory snapshot (added).** A full daily rebuild of store x product x day grows
   without limit, so the snapshot is rebuilt only from the earliest changed day (new table
   `etl.inventory_rebuild_request`). It is tested to give exactly the same rows as a full rebuild.
8. **Start date of a match.** A link created for the first time is valid from the later of the web
   product's first-seen date and the ERP product's first version. Because the first ERP version starts
   on 1900-01-01 (no history), a link to an ERP product created later is back-dated to the web
   product's first-seen date. Point-in-time listing facts are not affected (they store the presence at
   load time). *Proposal if exact link dates matter:* record each ERP product's first-load date and use it.
9. **Removed after your answers:** Hijri and Ramadan calendar fields, governorate regions, and the
   watermark table (daily full extraction makes it unnecessary).
10. **Added compared with the design document:** `web_brand_sk` and `web_display_name` (the web's own
    values next to the effective ones), `is_ranged` in the inventory snapshot, the statuses
    `VARIANT_IN_ERP` / `VARIANT_CARRIED`, `etl.v_batch_overview`, and `etl.inventory_rebuild_request`.
11. **ERP product names.** Some ERP product names in your data look like web page titles (the ERP flags
    them `needs_review`). `dim_product` keeps the ERP name unchanged; the market product has a
    cleaned `display_name` built from brand, category, key specs and SKU.
12. **Revenue and returns.** Only `Completed` orders are revenue. The ERP records a return as an order
    status, not as return lines, so a returned order leaves revenue completely; partial returns cannot
    be represented with the current ERP tables.
13. **Same-day CSV reloads.** Loading a different file with the same scrape date creates a second scrape
    batch; a product's web attributes are taken from the file with the latest scrape date (on a tie,
    the most recently loaded one).
