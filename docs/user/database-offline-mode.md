---
title: Database offline mode
section: Installation administration
order: 44
summary: How traffic goes on while the database is away, with clients signing in from a copy and recordings going to disk, how to turn that on, what the status says, and what still needs the database.
verified: "0.9.0"
licensed: super_admin_bypass
---

Recordings are kept in memory until the database has stored them. When
the database is away, memory fills, and each tenant's
[**Database outage**](tenant-settings.md#recording) setting decides what
its traffic does then. With Database offline mode on, a tenant can choose
**Spool to disk**: its recordings are written to the node's disk and
stored later, so that its traffic goes on and nothing goes unrecorded.
The mode also keeps a copy of what is needed to let clients in, so that
new connections work while the database is away.

## Turning it on

Open [**Admin → Offline mode**](app:/admin?admin_tab=offline_mode), turn
on **Database offline mode** and save. It applies at once on every node.
It is off on a new installation. Then choose **Spool to disk** in the
settings of each tenant that is to use it, on the **Resilience** card of
its [**Settings**](app:/tenants/{tenant}?tenants_tab=settings) page. While
the mode is off, **Spool to disk** works as **Back pressure**.

**Most disk space per node (GB)** limits what the recordings may take on
each node's disk: 10 GB unless you change it, and at least 100 MB. The
files are in the directory `ALTERNERA_RECORDING_SPOOL_DIR` names, or in
`recording_spool` beside the
[recorded bodies](installing.md#storage) when it is not set. That
directory has to survive a restart of the node.

### The encryption key

The files are encrypted with a key made from the installation's
`CLOAK_KEY`. An installation that has not set one runs with a key that is
in the public source code, so the switch is disabled there and the page
says so: set `CLOAK_KEY` and restart first.

Keep a copy of `CLOAK_KEY` apart from the machine. Without it the files
on disk cannot be read, and the recordings in them are lost.

## What happens when the database goes away

Each node asks the database every two seconds whether it answers and can
save. After three failures in a row the node stops writing to it. New
recordings stay in memory, and when memory is full those of the tenants
that chose **Spool to disk** go to disk. The same happens when the
database answers but is too slow to keep up. Recordings still in memory
when a node is stopped during an outage go to disk too, whatever their
tenant chose.

When the database can save again, the node stores what is on disk, the
oldest first. Live traffic goes before it: the node waits while
recordings in memory are behind, while the database connections for
recordings are all busy, and while the processor is above 85 %. The
recordings are in the monitor and in search once they are stored, and a
[notification](system-notifications.md) says how many there were.

After a restart a node goes on with what it had on disk: at once when it was
stopped, and after half a minute when it was killed. If a node does not come
back, another node that uses the same directory stores its files after ten
minutes.

### Clients that connect

While the database answers, it decides who is let in. When it does not,
each node decides from its own copy, for every tenant: of clients with
their passwords, addresses and API keys, trusted issuers, environments,
and the users and API keys of Alternera itself. Passwords and keys are
in the copy only as the hashes the database holds. It is in memory, is
read again every minute, and a change is sent to every node within about
a second.

- A client, key or membership with an expiry date is refused when that
  date has passed, as always. Otherwise the copy has no time limit.
- What was changed just before the database went away applies. A change
  that a node could not read in time removes that client, or that
  tenant's clients, from the copy: they are refused until the database is
  back.
- A node that is started while the database is away has no copy.

### Pipelines

Pipelines go on, with each tenant's pipelines, tests and variables from
memory. These steps need the database, and answer at once
instead of waiting for it:

- **Store** with a store [kept in the database](caching-and-store.md#persistent-stores):
  fails with `store_unavailable`, which a try or On error can catch. An
  entry in the store's read cache is still answered for as long as
  **Read cache (ms)** says. The other kinds of store are not affected.
- **Raise an alert**: raises and ends nothing, and the request goes on.
  The step's run says so.
- **Resource lookup**: answers with the last copy it has of the record,
  also when that is older than its time limit, and otherwise fails with
  `resource_error`.

### The API and MCP

`GET /api/system/health`, `/api/system/pool-stats` and
`/api/system/tenant-connection-stats/<tenant id>` answer as usual, with
the same API keys. Every other API request is answered with the status
503 and a message that says the database is offline. An MCP client stays
connected, and its tool calls get that message.

### When the disk fills

A node writes no more to disk when the files reach the limit, when the
disk has less free space than
[the installation keeps free](installing.md#storage), or for ten seconds
after a write failed. Above half the limit, a tenant may also use no more
than its share, which is the limit divided by the tenants that have
something on disk. The tenant's **If the disk fills** setting then decides
what its traffic does. A notification warns when the files take more than
80 % of the limit.

## The status

**Status** on the page has a row for each node and is refreshed every few
seconds:

- **Database** is **Online**, **Answers, but cannot save** (its disk is
  full, or it is a standby that only reads) or **Offline**, with since
  when and why.
- **Recordings on disk** is the space used of the limit, the rows waiting
  and, when the node writes no more to disk, why.
- **Storing them** says whether rows are being stored now or what that
  waits for, and how many have been stored, were past their retention, or
  were refused by the database.

When the mode is off the database is not checked, and a node shows its
files only while it still has some: turning the mode off writes nothing
more to disk, and what is there is still stored.

## What still needs the database

While the database is away:

- nobody can sign in to the web application;
- settings, pipelines and other configuration cannot be changed;
- WebSocket messages are not written to disk. They wait in memory, and
  when memory is full their traffic is held as under **Back pressure**, or
  treated by **If the disk fills** once the disk has no room either.
