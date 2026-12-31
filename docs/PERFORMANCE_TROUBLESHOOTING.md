# Performance troubleshooting

Start here when the proxy is slower than expected, on a server or in a load
run. Go through "First checks" in order, then find the symptom. Every cause
listed was found by measuring; the figures say where and when, and hold for
that machine only.

Related: [`load_test/TUNING.md`](../load_test/TUNING.md) for settings,
[`load_test/LOAD_TEST.md`](../load_test/LOAD_TEST.md) for load runs, and
[`docs/internals/chapters/recording.adoc`](internals/chapters/recording.adoc)
for how traffic is saved.

## First checks

### 1. Is something else using the machine?

```bash
ps -Ao pcpu,pri,ni,command -r | head -15                # macOS
ps -eo pcpu,pri,ni,args --sort=-pcpu | head -15         # Linux
```

Another test suite on the same machine has halved a result. Repeat the
measurement on a quiet machine before looking for a cause in the proxy.

### 2. Does Postgres get the CPU it asks for?

A starved Postgres looks like slow queries, while its own CPU use stays low.

**macOS.** Look at the first column, the priority:

```bash
ps -Ao pri,ni,command | grep '[p]ostgres -D'
```

31 is normal. 20 means that the proxy, at 31, goes first when all cores are
busy; a Postgres started by `brew services` runs at 20. The nice value does
not show this: it is 0 in both cases.

**Linux.** A nice value above 0 means lowered priority:

```bash
ps -o pid,cls,pri,ni,args -C postgres | head -3
```

In a container, look for a CPU limit too. `cpu.max` starting with `max` means
no limit; an `nr_throttled` that grows under load means the limit is hit:

```bash
docker exec <postgres container> sh -c 'cat /sys/fs/cgroup/cpu.max; grep throttled /sys/fs/cgroup/cpu.stat'
```

**Windows** (not tried by us). `Normal` is expected:

```powershell
Get-Process postgres | Select-Object Id, PriorityClass
```

### 3. Are recordings piling up?

Look in the log for these lines from the exchange, WebSocket message and
execution buffers:

- `holding producers that record`: saving is slower than the traffic, and
  the proxy now makes clients wait.
- `no producer is held`: the wait is over; the line gives the number of
  holds and how long the episode lasted.

If they are there, go to "Clients wait and the log says producers are held".

### 4. What is Postgres waiting for?

Run this a few times during the slow period:

```sql
SELECT coalesce(wait_event_type || '/' || wait_event, 'on CPU') AS doing, count(*)
FROM pg_stat_activity
WHERE state = 'active' AND pid <> pg_backend_pid()
GROUP BY 1 ORDER BY 2 DESC;
```

"on CPU" also covers a process that is waiting for a core, so read it
together with check 2.

### 5. Is recording the cost?

Pause recording and measure again. A large difference points at saving
traffic, a small one at the forwarding path.

## Symptoms and causes

### Clients wait and the log says producers are held

Requests succeed, but response times come in waves and throughput falls
after the first seconds. The exchange buffer has reached its high-water mark
(100,000 rows by default).

| Cause | How to tell | What to do |
|---|---|---|
| Postgres has low priority | Check 2. The same 100-row insert took 56–68 ms at priority 20 and 5–6 ms at 31 (18-core Mac, 2026-12-31) | Start Postgres from a terminal with `pg_ctl -D <data dir> start` for the run |
| Sustained traffic is above what Postgres can save | Postgres has normal priority, and the buffer grows for as long as the load lasts | Give Postgres more CPU or faster disks, or record less |
| Postgres is down or refuses the rows | Insert errors in `logs/error.log` | Fix the database; the rows are kept and retried |

`EXCHANGE_BUFFER_BATCH_SIZE` (500 by default, at most 800) is how many
exchanges one insert saves. If someone has lowered it, put it back: with
Postgres at low priority, 500 gave about 12 % more requests a second than
100 (18-core Mac, 2026-12-31). Raising it further gave nothing.

A short load run can end before the buffer is full, and then shows a burst
rate that the system cannot keep up. Use `-m 10` for a sustained figure.

### Throughput stops rising, but the proxy has CPU to spare

| Cause | How to tell | What to do |
|---|---|---|
| The load generator is the limit | The generator's process is short of CPU. At lowered priority it got 2.8 cores instead of 6.5, and throughput fell from 21,031 to 16,781 requests a second (18-core Mac, 2026-12-31) | Leave its priority alone; run it on another machine for maximum figures |
| The mock server's delay sets the pace | Throughput is about the number of connections divided by the delay | Use more connections or a server without delay |
| All traffic goes to one upstream host over HTTP/1.1 | Several hosts give clearly more than one | Raise the tenant's Streaming H1 Pool Size, and vary the hosts in the load run |

### Many short connections are slow

Requests on kept connections are fast, new connections are not. Each new
connection costs a TLS handshake and two writes to `inbound_connections`,
also when recording is paused. On a 4-core server HTTPS gave about 620 new
connections a second, against 7,831 requests a second on kept ones
(2026-12-30, small bodies, not recorded). Let clients keep their connections
open.

### A pipeline makes every request expensive

Compare the same traffic with and without the pipeline, on reductions per
request. The recording of the execution alone was 14–19 % of a small
request's work (November and December 2026). A script that reads a large body
costs far more than a step that streams it.

### Tests time out for no visible reason

Look at what else ran in the same test shard. One test that sent a 37 MB term
between processes stalled the whole node for seconds, and unrelated tests
timed out.

## Measuring without fooling yourself

- Change one thing at a time and alternate old and new, so that drift on the
  machine does not favour one of them.
- Run each variant at least twice. On a Mac two identical runs differed by
  more than 10 %.
- Check that the setting under test is really in use, for example by reading
  it from the running process.
- Give a server started with `mix phx.server` the release's scheduler flags:
  `ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none"`. Without them
  idle schedulers spin, and CPU per request at part load came out 13 % higher
  on 4 cores in Docker and 23 % higher on an 18-core Mac (2026-12-31).
- When the machine is not quiet, compare reductions per request: contention
  does not change them, as it does requests per second and CPU time.
- Editing a file under `lib/` recompiles a running dev server in the middle
  of the run.
- `scripts/live_busy_processes.exs` shows which processes want the CPU, and
  `scripts/live_trace_calls.exs` whether a function runs at all. Read the
  notes at the top of each script first.

## Adding to this document

Add a cause when it has been measured, under the symptom that someone would
see first. Give how to tell it apart, what to do, and one figure with the
machine and the date. When a fix removes a cause, remove its entry: git keeps
the history.
