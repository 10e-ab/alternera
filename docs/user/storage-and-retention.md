---
title: Storage and retention
section: Tenant administration
order: 33
summary: How much a tenant stores, how long it is kept, and how partitioned tables make expiry cheap.
verified: "0.9.0"
---

This page shows how to read what a tenant stores, set how long it is
kept and free space by hand. Recorded traffic lives in PostgreSQL tables
partitioned per tenant and per time period, plus body files on disk for
large payloads. Expiry drops whole partitions rather than deleting rows,
so a busy tenant's retention costs the same as an idle one's.

Without licensing a tenant has one retention value in weeks, weekly
partitions and the default cleanup cadence; a retention per table, an
hourly, daily or monthly interval and another cadence are
[gated](#per-table-retention-partition-interval-and-cleanup-cadence).

## The storage tab

The [**Storage**](app:/tenants/{tenant}?tenants_tab=storage) section of the
tenant page, under **Operations**, shows the figures and holds the
retention policy. Below them it edits two settings cards in place,
**Large payload file storage** and **Body size limits**
([storage settings](tenant-settings.md#storage)), saved with the bar at
the bottom of the page. The tenant page only admits the tenant's admins,
so everything on the page is editable by whoever can see it. Two banners can sit above the cards:
**Loading storage statistics...** while the catalogue query runs, and an
amber **Rows in default partitions** when rows have landed in a
tenant's catch-all partition — those rows are safe but retention never
expires them, and the banner lists the affected tables with an
estimated count.

### Storage limits

**Storage Limits** shows what the tenant stores of three kinds, against
the most it may store:

| Kind | Default limit | When it is full |
|---|---|---|
| **Recorded body files** (mocks' body files included) | 50 GB | Traffic flows and is recorded as before, but a large body is cut short and its record marked truncated. A mock whose body needs a file is not saved |
| **Uploaded documents** | 5 GB | New uploads are refused. One request, system or person also takes 200 files at most |
| **Simulations' recorded windows** | 5 GB | A window that does not fit is not copied |

Nothing stored is deleted because a limit is reached. To make room, lower
the retention and run the cleanup, take hosts off **Large payload file
storage**, delete documents, or remove a simulation's window. The tenant's
admins get a [notification](system-notifications.md) when a kind passes
80 % of its limit, and another when the limit is reached.

A super admin changes a tenant's limits with **Edit**, in GB: empty is the
installation's default and `0` is no limit. The installation's defaults are
[environment variables](installing.md#storage). The server also keeps 5 GB
of the disk free: below that, large bodies are cut short in every tenant.

### Running cleanup by hand

**Manual Cleanup** has **Run Cleanup Now**, which applies the retention
policies at once instead of at the next scheduled run — the one to press
after lowering a retention. The job drops every partition the retention
has expired, with its stored bodies, exactly as the partition cleanup
worker below would; sweeps acknowledged and resolved notifications older
than 30 days; and prunes compiled pipeline, mock and spy versions past the
**Compiled versions to keep** setting, keeping the active version, the
version each [environment](variables-and-auth-profiles.md#compiled-environments)
runs and any a client is pinned to; environments' versions are
counted apart from Live's. It removes simulations' recorded windows that
are older than the retention of HTTP exchanges. It also compiles again any environment whose
compile did not finish. When it finishes, the page says what it removed
and reloads the figures, or says what failed. A click while a
cleanup is still waiting or running starts no second one and says so.
The `trigger_data_cleanup` MCP tool queues the same job. **Refresh Stats** on this card reloads the database
figures only, without re-analysing the tables, so a stale estimate
stays stale.

### Deleting stored body files

**Stored Body Files** shows **Storage Usage** for body files on disk:
**Total Files**, **Storage Used** in megabytes and **Total Bytes**.
Bodies above the inline threshold (64 KB unless the installation sets
`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES`) from a domain listed under
[Large payload file storage](tenant-settings.md#recording) are written to
files; everything else is stored inline in the database or truncated,
so many tenants show zero here. **Delete Body Files…** opens **Delete
Stored Body Files?**, and **Delete All Body Files** deletes every HTTP and
WebSocket body file of the tenant, whatever its age; mock bodies are not
touched. It removes files only — the exchange rows stay, with their body
pointers dangling — and it cannot be undone. To remove old data instead,
lower the retention and use **Run Cleanup Now**. This card's own **Refresh Stats** counts the files again,
for **Storage Limits** too.

### Reading the database figures

**Database Storage** appears once the figures have loaded. Its header
carries a **Weekly partitions** pill (Hourly, Daily or Monthly only with the
gated partition interval) and the note
"Estimated counts from PostgreSQL statistics"; three tiles give **Total
Rows (est.)**, **Database Size** and **Tables with Data**, and a
**Total** row closes the table. The table lists every
[partitioned table](#partitions) with **Rows (est.)**, **Disk Size** and **Retention**. The
counts come from PostgreSQL's statistics, not `COUNT(*)`, which is why
they carry a `~`; after a drop or truncate from this page the tenant's
tables are analysed so the estimate catches up. The requests count at
the top of the tenant page shows the same figure for HTTP exchanges. Retention shows the
period that applies, or `—` for a table kept forever; without
`advanced_retention` that is the one retention value, in weeks, for
every table.

### Dropping or truncating a partition

Clicking a table expands its partitions, newest first, each
with its own estimate, size and, where one applies, an action: a
partition before the current period gets a trash icon, **Drop**, and
the current and the pre-created future periods get an archive icon,
**Truncate** (rows deleted, partition kept). The `default` catch-all
has neither. Both ask for confirmation and delete the period's body
files as well, except that truncating the current period leaves
today's files in place (with hourly partitions, the current hour's); a drop or truncate that could not remove every
file says so in its toast.

## Retention policies

Retention is a number of partition periods, and `0` keeps data forever.
The [**Retention Policies**](app:/tenants/{tenant}?tenants_tab=storage)
card offers one field, **Retention (weeks, 0 = keep forever)**, from 0
to 12 (the installation can move the upper bound with
`RETENTION_MAX_WEEKS`), and that value drives every table; the
read-only view shows **Keep forever** or "N week(s), applied to all
data". The field is the tenant's HTTP exchanges retention, and its
default is 4 weeks unless the installation sets
`RETENTION_DEFAULT_WEEKS`. Partitions are weekly and the cleanup cadence
is one hour.

**Compiled versions to keep** (default 200, `0` keeps every version, no
upper bound) is on the same card and is not gated; it also decides how
many versions the version dropdowns on the
[Pipelines](app:/pipelines), [Tests](app:/tests) and
[client](app:/tenants/{tenant}?tenants_tab=clients) pages offer.

**Save Retention Policies** refuses an empty retention box and a value
outside the bounds, naming the field above the form. A successful save
toasts "Retention policies updated successfully".

### Per-table retention, partition interval and cleanup cadence [pro]

With the `advanced_retention` feature
[**Edit Retention Policies**](app:/tenants/{tenant}?tenants_tab=storage)
replaces the single field with **Cleanup Interval (hours)** (1–168,
empty for the default of 1), the **Partition Interval** select —
**Hourly (retention in hours)**, **Daily (retention in days)**, **Weekly (retention in weeks)** or
**Monthly (retention in months)** — and a field per table, labelled
with its unit: **HTTP Exchanges**, **WebSocket Sessions & Messages**,
**Pipeline Executions**, **Passthrough Stats**, **Certificate Errors**,
**Performance Metrics**, **Test Executions**, **Inbound Connections**,
**Outbound Connections**. The read-only view lists the same values.

A period is counted in the partition unit. The bounds are 0–12 weeks,
0–336 hours (14 days), 0–365 days or 0–24 months, and the defaults are 4 weeks
(`RETENTION_DEFAULT_WEEKS`), 168 hours (7 days), 30 days or 1 month; the installation can
move each (`RETENTION_MAX_HOURS`, `RETENTION_MAX_DAYS`, `RETENTION_DEFAULT_MONTHS`
and so on). Raise the bound on hours with care: a query without a time
range takes a lock on every partition and its indexes, and PostgreSQL's
`max_locks_per_transaction` has to have room for them.

Six of the tables have a weekly default of their own, which falls back
to `RETENTION_DEFAULT_WEEKS` when it is not set:

| Field | Variable |
|-------|----------|
| **WebSocket Sessions & Messages** | `WEBSOCKET_RETENTION_DEFAULT_WEEKS` |
| **Pipeline Executions** | `PIPELINE_EXECUTIONS_RETENTION_DEFAULT_WEEKS` |
| **Test Executions** | `TEST_EXECUTIONS_RETENTION_DEFAULT_WEEKS` |
| **Passthrough Stats** | `PASSTHROUGH_STATS_RETENTION_DEFAULT_WEEKS` |
| **Certificate Errors** | `CERTIFICATE_ERRORS_RETENTION_DEFAULT_WEEKS` |
| **Performance Metrics** | `PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS` |

**HTTP Exchanges**, **Inbound Connections** and **Outbound Connections**
have no variable of their own: their default is
`RETENTION_DEFAULT_WEEKS`.

The pipeline test runs and
results, and the runs of scenarios, follow **Test Executions**. Changing the
interval converts the retention numbers approximately (×7 between days
and weeks, ×30 between days and months, ×24 between days and hours); `0`
stays `0`, and a value past the new bound stays past it, so review every
box before saving. Four weeks become 672 hours, which is past the bound:
the save is refused until you choose how much less to keep.

Changed through the API without the retentions, the interval converts them
as well, rounded up so that nothing is kept shorter than before. One that
would be past the bound refuses the update, and the error names the field to
give with it. An import never changes the interval: a settings file carries
the one its retentions are counted in, and they are converted to the
tenant's own. One too long there refuses the file's retention settings, and
the rest of the file is imported. A file exported before it carried the
interval is taken as it is, except by an hourly tenant, which reads it as
weeks.

When the new interval takes effect is described under
[Changing the partition interval](#changing-the-partition-interval).

Without the feature a write that moves one of these fields away from
its default is refused on the page and through the API; the
`update_tenant_retention` MCP tool and the importer drop the gated
fields and apply the rest. The rule is described under
[tenant settings](tenant-settings.md#gated-groups-and-a-licence-lapse).
After a licence lapse the stored per-table values remain but stop
applying: the cleanup worker reads the HTTP exchanges value for every
table, runs on the default cadence and treats the interval as weekly,
and the page goes back to the single field and shows those effective
values. A value stored in another unit applies as the weeks it comes to,
rounded up: 168 hours are 1 week. Saving another number of weeks makes the
stored interval weekly too, with the per-table values converted, so the
number means the same when the licence is back; choose the interval again
then.

### The cleanup worker

Expiry is time-based only: a [limit](#storage-limits) stops new data and
deletes nothing. It is done by the partition cleanup worker, which runs every
three hours over every enabled tenant, and on each tenant only when its
cleanup interval has elapsed since the worker's last completed run for
it (so a cadence below three hours is effectively three). A tenant with
hourly partitions is visited every hour. For every
table it lists the partitions whose end date is on or before today
minus the retention, or for a retention in hours those that ended that
many hours before the current hour began, drops each one with `DROP TABLE`, and deletes the
HTTP exchange and WebSocket message body files of the same period. An hour's
files are those of the exchanges and messages that began in it; what is
left in a day's folder goes with the last of the day's hours. A
table whose retention is `0` is skipped, and a disabled tenant is never
visited. Nothing else drops partitions.

Three jobs delete rows one by one. An hourly data cleanup, on the same
per-tenant cadence, removes notifications acknowledged or resolved more
than 30 days ago, compiled versions past **Compiled versions to
keep** and the saved versions of deleted pipelines, mocks and spies
(what **Run Cleanup Now** adds to the partition drop). A deleted
pipeline's versions go once the longest of the tenant's retentions for
HTTP exchanges, pipeline executions and test executions has passed since
it was deleted and no partition from before the deletion is left. They
stay while a release holds the pipeline, and while the active compiled
version, or one pinned on a client, was compiled before the
deletion. With a retention of `0`, or on a disabled tenant, they are
kept. A pipeline, mock or spy that exists keeps its whole history.
The same run then removes the modules uploaded into WebAssembly module
steps that nothing refers to any more (no pipeline, earlier revision,
release, unsaved edit or recipe uses them) and that were stored more
than a day ago; **Run Cleanup Now** says how many it removed.
Passthrough statistics are rolled up hourly and pruned past 30 days. The
maintenance worker deletes stray rows that belong to a tenant that no
longer exists.

## Partitions

Twelve tables are partitioned: HTTP exchanges, WebSocket sessions,
WebSocket messages, pipeline executions, test executions, pipeline test
runs, pipeline test results, passthrough stats, certificate errors,
performance metrics, inbound connections and outbound connections. Each
is partitioned first by tenant, then by time
period. A partition's name carries both — for example
`http_exchanges_tenant_1a2b3c4d_2026w36` for ISO week 36 of a tenant
whose id starts with `1a2b3c4d` (other tables use their own prefix,
such as `ws_messages` or `pipeline_exec`); an hourly partition ends in
`_h2026090705` (05:00 to 06:00 UTC), a daily one in `_d20260907` and a
monthly one in `_m202609`. The
[Storage page](app:/tenants/{tenant}?tenants_tab=storage) shows the
period alone: `2026-W36`, `2026-09-07 05:00 UTC`, `2026-09-07`, `2026-09` or `default`.

Hourly partitions are for a tenant so busy that one day of its traffic
makes a table too large to vacuum, index and expire as a whole. They do
not make recording itself faster. Six tables get them: HTTP
exchanges, WebSocket sessions, WebSocket messages, pipeline executions,
inbound connections and outbound connections. The other six hold few rows
and stay daily for an hourly tenant; their retention is in hours as well,
and a day goes once the whole of it is past. A list or tool that is
given no time range looks back 24 hours for an hourly tenant, where it
looks back one period for the others. [Live](recording.md#how-long-a-range-live-shows)
shows such a tenant at most 24 hours at a time;
[search](search.md) reads all that is kept.

The range key is the row id, a time-ordered UUID, so a row's partition
is decided by when it was written. Rows that arrive with no matching
period go to the tenant's `default` partition, which retention never
touches and nothing moves out again; the maintenance worker creates
partitions ahead of time (48 hourly, 28 daily, 4 weekly or 2 monthly) every three
hours to keep that from happening, and moves rows that landed in the
table-level catch-all — because the tenant had no partition at all —
into the right tenant and period, in batches. Hours reach only two days
ahead, so a node also creates the missing ones when it starts, before it
accepts traffic. A disabled tenant gets no new partitions; enabling it
creates the missing ones first, which for an hourly tenant can take a few
seconds.

```mermaid
flowchart LR
    W[Row written] --> T{Tenant partition?}
    T -- no --> D[default partition, never expired]
    T -- yes --> P{Period partition exists?}
    P -- yes --> R[Stored in the period]
    P -- no --> D
    R -- end date older than retention --> X[DROP TABLE]
```

The `get_partition_stats` MCP tool reports estimated row counts for the
tenant's default partitions only — the rows the banner above is about,
across every partitioned table — not for the whole tables.

### Changing the partition interval [pro]

Interval changes require `advanced_retention`; without it every tenant
is weekly whatever the stored value says, and a tenant that never had
the feature only ever has weekly partitions. Time partitions cannot
overlap, so a new interval only starts once the partitions already
created under the old one run out. Until then the Retention Policies card shows **Partition
interval change not yet in effect**, naming the old interval, the date
its partitions cover and the date the new interval begins, and new data
keeps landing in the existing partitions. A change from weekly to hourly
therefore takes effect after up to five weeks, and from monthly after up
to three months.

A change from hourly takes effect within about two days. Where the last
hour ends before the new interval can begin (a week on a Monday, a month
on the 1st), hourly and then daily partitions cover the time between.
