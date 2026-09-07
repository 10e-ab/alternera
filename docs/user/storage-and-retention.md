---
title: Storage and retention
section: Tenant administration
order: 33
summary: How much a tenant stores, how long it is kept, and how partitioned tables make expiry cheap.
verified: "0.1.0"
---

Recorded traffic is the bulk of what a tenant stores. It lives in
PostgreSQL tables partitioned per tenant and per time period, plus body
files on disk for large payloads. Expiry drops whole partitions rather
than deleting rows, so a busy tenant's retention costs the same as an
idle one's. The **Storage** tab on the tenant page shows the figures
and holds the retention policy.

## The storage tab

The tab has four cards. **Manual Cleanup** and the retention editor are
shown to tenant administrators; the figures are visible to anyone who
can open the page.

**Manual Cleanup** has **Run Cleanup Now**, which queues the tenant's
cleanup job at once instead of waiting for the hourly schedule (at most
once a minute), and **Refresh Stats**, which reloads the figures. The
job it queues sweeps old notifications and prunes compiled rule versions
past the **Compiled versions to keep** setting; it does not drop
partitions, which is the partition cleanup worker's job below. The
`trigger_data_cleanup` MCP tool queues the same job.

**Retention Policies** is described in the next section.

**Storage Cleanup** shows **Storage Usage** for body files on disk:
**Total Files**, **Storage Used** in megabytes and **Total Bytes**.
Bodies above the 64 KB inline threshold from a domain listed under
[Large Payload File Storage](tenant-settings.md#recording) are written to
files; everything else is stored inline in the database or truncated,
so many tenants show zero here. **Clean Up Storage** deletes every body
file of the tenant after a confirmation. It removes files only — the
exchange rows stay, with their body pointers dangling — and it cannot
be undone.

**Database Storage** lists the partitioned tables with **Rows (est.)**,
**Disk Size**, **Retention** and **Beyond Retention**, and a badge
naming the partition interval. The counts are PostgreSQL catalogue
estimates, not `COUNT(*)`, which is why they carry a `~`; after a drop
or truncate the tenant's tables are analysed so the estimate catches
up. Clicking a table expands its partitions, each with its own
estimate, size and an action: a partition before the current period can
be dropped, the current one can be truncated (rows deleted, partition
kept), and the `default` catch-all can be neither. Both actions delete
the matching body files as well. An amber **Rows in default
partitions** banner appears when rows have landed in a catch-all
partition, because such rows are never expired by retention.

## Retention policies

Retention is a number of periods per table, counted in the partition
unit — weeks unless the interval was changed — and `0` keeps data
forever. Defaults come from the installation (`RETENTION_DEFAULT_WEEKS`,
4 weeks unless set); the bounds are 0–12 weeks, 0–365 days or 0–24
months.

Without the `advanced_retention` feature the card offers one field,
**Retention (weeks, 0 = keep forever)**, and that value drives every
table. With it, **Edit Retention Policies** exposes a field per table —
**HTTP Exchanges**, **WebSocket Sessions & Messages**, **Rule
Executions**, **Passthrough Stats**, **Certificate Errors**,
**Performance Metrics**, **Test Executions**, **Inbound Connections**,
**Outbound Connections** — plus **Cleanup Interval (hours)** (1–168,
default 1) and the **Partition Interval** select: **Daily (retention in
days)**, **Weekly (retention in weeks)** or **Monthly (retention in
months)**. Changing the interval converts the retention numbers
approximately (×7 between days and weeks, ×30 between days and months);
review them before saving. **Compiled versions to keep** (default 200,
`0` keeps every version) is on the same card and is not gated.

After a licence lapse the stored per-table values remain but stop
applying: the cleanup worker reads the HTTP exchanges value for every
table, runs hourly, and treats the interval as weekly — the read-only
card may still show the old per-table numbers. The gate itself is
described under [tenant settings](tenant-settings.md#retention).

The two storage caps in megabytes on the same settings group are stored
and shown but not enforced: size-based cleanup is not implemented.

Expiry itself is done by the partition cleanup worker, which runs every
three hours, and on each tenant only when the tenant's cleanup interval
has elapsed. For every table it lists the partitions whose end date is
older than today minus the retention, drops each one with
`DROP TABLE`, and deletes the body files of the same period. A table
whose retention is `0` is skipped. Nothing else deletes traffic rows.

## Partitions

Ten tables are partitioned: HTTP exchanges, WebSocket sessions,
WebSocket messages, rule executions, test executions, passthrough
stats, certificate errors, performance metrics, inbound connections and
outbound connections. Each is partitioned first by tenant, then by time
period. A partition's name carries both — for example
`http_exchanges_tenant_1a2b3c4d_2026w36` for ISO week 36 of a tenant
whose id starts with `1a2b3c4d`; a daily partition ends in `_d20260907`
and a monthly one in `_m202609`. The storage tab shows the period
alone: `2026-W36`, `2026-09-07`, `2026-09` or `default`.

The range key is the row id, a time-ordered UUID, so a row's partition
is decided by when it was written. Rows that arrive with no matching
partition go to the tenant's `default` partition, which retention never
touches; the maintenance worker creates partitions ahead of time
(28 daily, 4 weekly or 2 monthly) every three hours to keep that from
happening, and moves stray rows out of the top-level catch-all.

```mermaid
flowchart LR
    W[Row written] --> T{Tenant partition?}
    T -- no --> D[default partition, never expired]
    T -- yes --> P{Period partition exists?}
    P -- yes --> R[Stored in the period]
    P -- no --> D
    R -- end date older than retention --> X[DROP TABLE]
```

Time partitions cannot overlap, so a new interval only starts once the
partitions already created under the old one run out. Until then the
card shows **Partition interval change not yet in effect** with the date
the new interval begins, and new data keeps landing in the existing
partitions. Interval changes require `advanced_retention`; without it
every tenant is weekly whatever the stored value says.

The `get_partition_stats` MCP tool reports row counts for the tenant's
default partitions only — the rows the banner above is about — not for
the whole tables.

## Screenshots

![Storage tab](images/storage-tab-light.png#gh-light-mode-only)
![Storage tab](images/storage-tab-dark.png#gh-dark-mode-only)
