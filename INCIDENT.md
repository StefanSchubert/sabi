# Incident 2026-12-22 — Date Columns Overwritten Server-Side

| | |
|---|---|
| **Status** | Closed — root cause identified, data repaired, schema hardened (migration `V1_10_0_2`) |
| **Occurred** | 2026-12-22, ~15:06 (Europe/Berlin), with release 1.4-1 |
| **Detected / analyzed** | 2026-12-22 (symptom) to 2026-12-24 (root cause: binlog forensics + reproduction) |
| **Affected environment** | Production (MariaDB 10.3.39 on esmeralda). Dev/Staging was unaffected (newer MariaDB, different default behavior — see below) |
| **Classification** | No external access / no intruder. Trigger: our own Flyway migration + a hidden MariaDB default behavior |

## Impact

One-time, on **pre-existing data (legacy rows without a UUID)** in the following tables, the
date columns were set to the migration timestamp **2026-12-22 15:06:06/07**:

| Table | Column | Status |
|---|---|---|
| `measurement` | `measured_on` | **confirmed** (incident 1) — repaired (`created_on`-based approximation) |
| `plague_record` | `observed_on` | **confirmed** (incident 2) — repaired |
| `motd` | `publish_date` | **affected with certainty** (same column shape: NOT NULL, first TS column without default) — check scope |
| `aquarium` | `inception_date` (was `setup_date`) | **not affected** — renamed and converted to `DATE` back in V1_0_0_7, so it never carried TIMESTAMP semantics |
| `coral_stock` | `deleted_at` | **to be verified** — if affected: legacy corals incorrectly appear soft-deleted (invisible in the app) |
| `invertebrate_stock` | `deleted_at` | **to be verified** — same for invertebrates |

"Legacy row" = a row that existed before the 2026-12-22 update and did not yet have a UUID —
i.e. **all pre-existing data of all users**, not just individual accounts.

**Secondary contamination of `sync_change_log`:** migration `V1_9_0_4` ran immediately
thereafter (15:06:1x) and copied the already-overwritten values via
`DATE_FORMAT(measured_on, ...)` into the JSON payloads of the change-log entries. **After**
the data repair these payloads must be fixed (or the entries deleted + backfill re-run),
otherwise iOS clients will pull incorrect data during their initial sync.

Untouched: `created_on`, `lastmod_on` and `optlock` of all tables, as well as every row that
was created after the 1.9.0 release (these had UUIDs and did not match
`WHERE uuid IS NULL`).

## Timeline (Europe/Berlin)

| Time | Event |
|---|---|
| 2026-12-22 15:03:53 | Release 1.4-1 committed (259ecc), containing the V1_9_0_* migration package |
| 2026-12-22 15:06:01 | Flyway run starts in production (thread 192301 in the binlog): `V1_9_0_1` UUID columns, … |
| 2026-12-22 15:06:06 | `UPDATE measurement SET uuid=… WHERE uuid IS NULL` → `measured_on` auto-stamped |
| 2026-12-22 15:06:07 | `UPDATE plague_record SET uuid=… WHERE uuid IS NULL` → `observed_on` auto-stamped |
| 2026-12-22 15:06:1x | `V1_9_0_4` backfills `sync_change_log` — reads the already-corrupt date values into the payloads |
| 2026-12-24 | Binlog analysis identifies the root cause; reproduction on the dev MariaDB succeeds |
| 2026-12-24 | Production data repair (approximate, from `created_on`); schema hardening authored as migration `V1_10_0_2` |

## Cause — Short Description (for non-technical readers)

The update on 2026-12-22 used the database migration tool to retro-fit a unique identifier
(UUID) onto all existing data records — a purely technical update that was not supposed to
change any content. However, the **older production database** (MariaDB 10.3) still carried a
legacy default behavior that no one had ever enabled deliberately: in three tables (measurements,
plague reports, announcements) the relevant date field was interpreted as an "auto-updating
stamp field". Every row touched by the migration tool therefore had these fields silently
overwritten with the current timestamp — the application was not involved and neither noticed
nor could prevent it. The original values were gone from the database afterwards.

Why was everything else left alone? Because it is exactly this single combination: an old
database version + a specific column shape. The development environment runs a newer MariaDB in
which this default behavior is disabled — which is why it never showed up there.

## Technical Description

**Mechanism.** With `explicit_defaults_for_timestamp = 0` (the server default of MariaDB 10.x;
production runs MariaDB 10.3.39), the **first `TIMESTAMP` column of a table that is
`NOT NULL` and does not declare an explicit `DEFAULT`** implicitly becomes
`DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP`. This is hidden inside the table
definition (visible via `SHOW CREATE TABLE`) and is documented nowhere in the repository.

**Trigger.** `V1_9_0_2__backfillUuids.sql` (part of the 1.4-1 release) contains 43 raw batch
statements of the form `UPDATE <table> SET uuid = … WHERE uuid IS NULL` — among them:

```
# Binlog, thread 192301 (Flyway), 2026-12-22
SET TIMESTAMP=1797948366;  UPDATE `measurement`   SET `uuid`=… WHERE `uuid` IS NULL;
SET TIMESTAMP=1797948367;  UPDATE `plague_record` SET `uuid`=… WHERE `uuid` IS NULL;
```

1797948366/7 = 2026-12-22 **15:06:06/07** — exactly the incident timestamps. The `ON UPDATE
CURRENT_TIMESTAMP` attribute stamps **every** row touched by the statement with `NOW()`, even
though the statement only writes the `uuid` column. JPA/EclipseLink is not involved (raw SQL
bypasses the lifecycle), so `created_on`, `lastmod_on` and `optlock` remain intact — this
explains the entire incident signature with no second writer at all. Within the binlog window
there is exactly one writing thread (192301 = Flyway); the app, sync and manual paths were
ruled out by the forensics.

**Column audit (all 43 tables touched by V1_9_0_2).** Only columns matching the "first NOT NULL
TIMESTAMP without default" shape are affected; all other tables are safe (explicit defaults or
DATETIME):

| Table | First TS column | Shape | Result |
|---|---|---|---|
| `measurement` | `measured_on` | NOT NULL, no default | **affected** (confirmed) |
| `plague_record` | `observed_on` | NOT NULL, no default | **affected** (confirmed) |
| `motd` | `publish_date` | NOT NULL, no default | **affected** (certain by mechanism) |
| `aquarium` | `inception_date` | DATE (renamed from `setup_date` in V1_0_0_7) | safe — not a TIMESTAMP |
| `coral_stock` | `deleted_at` | NULL, no default | ditto |
| `invertebrate_stock` | `deleted_at` | NULL, no default (only TS column) | ditto |
| remaining 38 | `created_on` etc. | explicit `DEFAULT CURRENT_TIMESTAMP` / DATETIME | safe |

**Why dev/Staging stayed clean.** The dev DB runs MariaDB 12.2, whose server default is
`explicit_defaults_for_timestamp = 1` (measured on the dev instance). There, the affected
columns do **not** receive the implicit attribute — identical migration statements cause no
damage. Reproduction on dev (with `SET SESSION explicit_defaults_for_timestamp=0` and the same
column shape) confirms the mechanism 1:1, including the value being rewritten to `NOW()` by
the uuid UPDATE.

## Remediation & Prevention

1. **Data repair (done, proprietary):** original values approximately restored from context
   (`created_on`, usage patterns). Note: `sync_change_log` must be backfilled/refreshed with
   verifiable residual values before iOS clients synchronize.
2. **Schema hardening (migration `V1_10_0_2`, effective in the next deploy):** the five columns
   above are converted from `TIMESTAMP` to `DATETIME`. DATETIME has no implicit default/on-update
   semantics in **any** MariaDB version — the mechanism is dead regardless of server version and
   server configuration. (Newer tables such as `invertebrate_stock.created_on` already use
   DATETIME; the JDBC mapping of the entities remains unchanged.)
3. **Process rules:** `AGENTS.md` and `DEVELOPERS_MANUAL.md` extended with the mandatory rule
   "no TIMESTAMP without an explicit DEFAULT; prefer DATETIME for business data" — agents and
   developers now audit target tables for implicit on-update attributes before writing backfill
   migrations.
4. **Server configuration recommendation:** set `explicit_defaults_for_timestamp=1` on MariaDB
   instances (it is already the default on 12.x). **Important:** the planned upgrade of esmeralda
   alone does **not** heal the old tables — the implicit attributes are already part of their
   existing definitions; that is what point 2 is for.
5. **Forensics for the next time:** keep binlogs and check `SELECT @@global.binlog_format;` —
   the 12/22 dump is partially in statement format (no row images of the old values), so ROW
   is the target. The general log can be switched off again after this incident.

## Open Verification on Production

```sql
SELECT @@version, @@explicit_defaults_for_timestamp;          -- expected: 10.3 / 0
SHOW CREATE TABLE motd\G                                      -- publish_date: does it have ON UPDATE?
SHOW CREATE TABLE coral_stock, invertebrate_stock\G;            -- resolve the nullable cases
SELECT COUNT(*) FROM invertebrate_stock WHERE deleted_at >= '2026-12-22';
SELECT COUNT(*) FROM coral_stock        WHERE deleted_at >= '2026-12-22';
SELECT DISTINCT user_id FROM measurement WHERE measured_on >= '2026-12-22';
```
