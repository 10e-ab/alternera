---
title: Database offline mode
section: Installation administration
order: 44
summary: How traffic goes on while the database is away, with clients signing in from a copy and recordings going to disk, how to turn that on, what works in Alternera itself meanwhile, how to take the database down for maintenance, and what still needs the database.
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
new connections work while the database is away, and so that a node can be
restarted meanwhile.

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

Keep a copy of `CLOAK_KEY` away from the server. Without it the files
on disk cannot be read, and the recordings in them are lost. Keep it apart
from the backups of the database and of these files too: whoever has both
can read the secrets in them.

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
- A node that is started while the database is away takes its copy from
  [its own disk](#restarting-a-node-during-an-outage).

### Restarting a node during an outage

Each node keeps what it needs to start in an encrypted file on its own disk,
in the same directory as the recordings: settings, pipelines, tests, sites,
certificates, clients and users, and no recorded traffic. Most changes are in
the file within seconds, and all of them within a minute or so.

A node that starts asks the database first. When it has no answer within five
seconds, or the database is [declared offline](#planned-maintenance), the node
starts from its file and serves clients. When the database is back it reads
everything again and starts what it left out: schedules, triggers and other
background jobs.

- The file has no age limit. A node that was stopped for a month starts with
  what was so a month ago, and clients removed since are let in until the
  database is back. **Status** says how old the file is.
- A file written by another version of Alternera is not used. Upgrade while
  the database is there.
- Without a file, as on a new node, the start waits for the database.
- Request rate limits and clients' quotas count from zero after such a start.
- [Persistent stores](caching-and-store.md#during-a-database-outage) that can
  be read in an outage are in a file of their own beside it, with the writes
  that wait to be stored.
- The [**Resource lookup**](resources.md) step has no copies then, and fails
  until the database is back.

The file is removed when Database offline mode is turned off. Delete it from
the disk of a server you take out of use.

### Pipelines

Pipelines go on, with each tenant's pipelines, tests and variables from
memory. These steps use the database, and answer at once
instead of waiting for it:

- **Store** with a store [kept in the database](caching-and-store.md#persistent-stores):
  does what the store's setting
  [**During a database outage**](caching-and-store.md#during-a-database-outage)
  says. By default it can be read from memory, and a step that writes fails
  with `store_unavailable`, which a try or On error can catch. The other kinds
  of store are not affected.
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

When the database answers and cannot save, what only reads is answered as
usual, and a request that would save gets a 503 that says the database is
read-only.

### When the disk fills

A node writes no more to disk when the files reach the limit, when the
disk has less free space than
[the installation keeps free](installing.md#storage), or for ten seconds
after a write failed. Above half the limit, a tenant may also use no more
than its share, which is the limit divided by the tenants that have
something on disk. The tenant's **If the disk fills** setting then decides
what its traffic does. A notification warns when the files take more than
80 % of the limit.

## Alternera itself during an outage

You sign in with your usual password, and a session from before the outage
goes on. Every page has a banner that says since when the database is
offline. It goes away by itself when the database is back. When the database
answers and cannot save, the banner says that it is read-only: everything can
be looked at, and changes cannot be saved.

These pages open during an outage:

- [**Live**](app:/monitor), with the traffic as it passes from the moment you
  open it. Its statistics, what passed earlier and the details of a
  request wait for the database.
- [**Database outage**](app:/database-outage), which the banner's **See what
  works** opens.
- [**Admin → Offline mode**](app:/admin?admin_tab=offline_mode), for a super
  admin. Its settings cannot be saved until the database is back.
- This guide.

Every other page says that no data could be read, and opens by itself when
the database is back.

A page that was open when the outage began stays as it was, with what you
have typed in it. A tab you open on it then says that the database is offline,
and opens when the database is back. A change you try to save is refused with "The database is
offline. Nothing was changed." Leave the page open and save again when the
banner is gone.

### Take access away

A super admin can stop one user, API key, client or client's key while the
database is away. Open [**Database outage**](app:/database-outage), type part
of the name or address under **Take access away**, and choose **Block** for a
user, **Revoke** for a key or **Turn off** for a client. It applies at once on
every node and is written to the database when that is back. You cannot block
yourself. Giving access back is done on the ordinary pages, once the database
is there. An installation [notification](system-notifications.md) then says
who took what away.

### Persistent stores

[**Database outage**](app:/database-outage) lists the
[persistent stores](caching-and-store.md#during-a-database-outage) of your
tenants that stop or can only be read, with the time of the copy that is read
and the pipelines that use them. A super admin sees those of every tenant. A
store that takes reads and writes is not in the list. Pipelines are found by
the store's name in their steps, so one that works the name out while it runs
is not named.

### Nodes and certificates

The same page shows a super admin the state of each node, and the
certificates that end within 14 days or ended in the last 30: no certificate can be
renewed until the database is back.

### Mails to administrators

Super admins get a mail when the database has been offline or read-only for a
minute, when it is back, and when recordings on a node's disk reach 80 % of
its limit. The mail about an outage also names the certificates that end
within 14 days. One node sends for all of them, with the installation's mail
settings as they were before the outage.

Each kind is sent at most once an hour, and a mail says how many others were
held back. When the database goes and comes three times within an hour, one
mail says that it is unstable, and the next comes an hour later if that goes
on.

## Planned maintenance

Before you stop the database, open
[**Admin → Offline mode**](app:/admin?admin_tab=offline_mode) and choose
**Declare the database offline…** under **Planned maintenance**. The question
that follows lists the persistent stores, of every tenant, that stop or can
only be read meanwhile. When you choose **Declare offline**, every node
stops using the database at once, so nothing has to find out by waiting
for it. The banner says who declared it and when.

It stays so until somebody chooses **Use the database again**, also if the
database answers before that, and also if a node is restarted. The page says
whether the database answers. Turning Database offline mode off ends it too.

Background jobs wait meanwhile, and go on afterwards. If you are going to move
the database, stop its server before you copy it: a background job that had
already begun can still save something until then.

A node that is restarted while the database still answers reads the sign-ins
from it first, which takes a few seconds, and then leaves it alone again.
With the mode off the button cannot be used.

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
- **File to start from** says when the node's
  [file](#restarting-a-node-during-an-outage) was last as the database is, and
  its size. In an outage it also says when the node was started from it.

When the mode is off the database is not checked, and a node shows its
files only while it still has some: turning the mode off writes nothing
more to disk, and what is there is still stored.

## What still needs the database

While the database is away:

- search, and everything recorded before, cannot be looked up;
- settings, pipelines, tests, users and other configuration cannot be
  changed;
- schedules, triggers and alerts wait;
- a guest cannot sign in, and neither can a user who has to choose a new
  password first;
- WebSocket messages are not written to disk. They wait in memory, and
  when memory is full their traffic is held as under **Back pressure**, or
  treated by **If the disk fills** once the disk has no room either.
