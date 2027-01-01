---
title: Database offline mode
section: Installation administration
order: 44
summary: How recordings go to disk while the database is away, how to turn that on, what the status says, and what still needs the database.
verified: "0.9.0"
licensed: super_admin_bypass
---

Recordings are kept in memory until the database has stored them. When
the database is away, memory fills, and each tenant's
[**Database outage**](tenant-settings.md#recording) setting decides what
its traffic does then. With Database offline mode on, a tenant can choose
**Spool to disk**: its recordings are written to the node's disk and
stored later, so that its traffic goes on and nothing goes unrecorded.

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

Only recordings are protected. While the database is away:

- nobody can sign in, and API tokens cannot be checked;
- a proxy client that opens a new connection may be refused or kept waiting,
  since its sign-in is checked in the database; connections that are open
  go on;
- settings, pipelines and other configuration cannot be changed;
- WebSocket messages are not written to disk. They wait in memory, and
  when memory is full their traffic is held as under **Back pressure**, or
  treated by **If the disk fills** once the disk has no room either.
