# Plugins in other languages: research

Status: research, 2026-10-27; a spike of the Port host and the Camel host
exists since 2026-10-28 (see "Spike results" at the end). Nothing is
wired into the application. Since 2026-11-12 the plugin, the hosts and the
Camel host are a package of their own, `packages/alternera_plugin_external`.
Since 2026-11-13 that package is three: the runtime with no plugin,
`packages/alternera_plugin_hosts` (`Alternera.PluginHosts.*`, the
`ExternalPlugins.*` modules below), and two plugins built on it,
`packages/alternera_plugin_camel` (the Camel step, with the Java host in its
`plugin_host`) and `packages/alternera_plugin_command` (the Command step, for
any other program). Since 2026-12-05 the three live in the
[alternera-camel](https://github.com/10e-ab/alternera-camel) repository.
The names below are those of the time.

The question: how can a pipeline step run code written in another language,
with Java and Apache Camel first, and reach databases over JDBC, without
any of it being able to take the BEAM down, and with the foreign code
supervised. Throughput matters less than robustness.

## What the plugin contract already gives us

`Alternera.Plugin` (`lib/alternera/plugin.ex`) is the shape any
answer has to fit:

- Plugins are compiled into the release and listed in `Alternera.Plugins`.
  "Plugins not compiled into the release" are explicitly outside the
  contract. So a foreign plugin enters through **one Elixir adapter plugin**,
  not by registering a new module at run time.
- `init/1` must be pure (no I/O) and return plain data, because the
  compiler embeds the prepared settings as a literal. The adapter can check
  the settings' shape there, but not ask the foreign process whether an
  operation exists.
- The Request step already sets the pattern for a step that waits on
  something outside the proxy: `run_in_task?/1` (the runner runs it in a task
  and kills it at the step's time left), `side_effect?/0` (dry run in the
  preview, "play" to run once for real, `:fingerprint` and `:record` in the
  summary), `outputs/0` and `writes` for the To list. A foreign call is that
  same thing, so the adapter should look like Request.
- The runner already catches raises, throws and exits around each phase and
  records them as `crashed`. Every failure of a foreign process therefore
  has to reach the step as an ordinary `{:error, type, message}` or an exit
  of the step's task, never as something that touches the forwarder.
- Secrets never reach a step: `{{secret.NAME}}` is left as written and put
  in only where the request hits the socket (`Pipelines.WireSecrets`). A
  foreign call needs the same rule (see "Secrets" below).
- The proxy already runs external processes through ports: the Assistant
  (`Assistant.Turn`) opens a port per agent, records the OS pid, and stops
  it with INT, then TERM, on a process group. That is the pattern to reuse.

## The mechanisms, against "must not crash the BEAM"

| Mechanism | Runs where | Can it take the BEAM down? | Verdict |
|---|---|---|---|
| NIF (C, Rustler, JNI via a NIF) | inside the BEAM | **Yes.** A segfault, an abort or a JVM `exit()` kills the node; a long call blocks a scheduler unless it is dirty. Embedding a JVM in the BEAM is the worst case: two runtimes fighting over signals and threads. | Rejected. |
| Linked-in port driver | inside the BEAM | Yes, same as a NIF. | Rejected. |
| **Port** (external OS process, framed messages on pipes) | own OS process | No. A crash is an `exit_status` message to the owning process. | **Recommended** for supervised, co-located hosts. |
| C node / JInterface node (`OtpNode`) | own OS process, joins Erlang distribution | Not directly, but it joins distribution: a node with the cookie can `:rpc.call` anything on the proxy, so the foreign code gets full trust, and it needs EPMD and a node name. Failures are `nodedown`, which is fine. | Not as the default. Too much trust for plugin code. |
| Socket sidecar (gRPC, HTTP, or the Port protocol over TCP / a Unix socket) | own process, possibly another container | No. | **Recommended as the second transport**, for containers and remote hosts. Supervision moves to the orchestrator; the proxy reconnects. |
| WebAssembly (`wasmex`, Wasmtime through a Rustler NIF) | inside the BEAM, sandboxed | Low risk (the sandbox traps), but it is still a NIF, and it cannot run a JVM or a JDBC driver. | Good for small pure functions later, not for this goal. |
| ErlPort and similar (Python, Ruby) | own process (it is a port) | No. | Fine idea, ageing libraries. Our own port protocol covers it. |

The rule falls out of the table: **foreign code runs in its own OS process,
always.** The only choice is how the proxy talks to it: pipes (a port the
proxy starts and supervises) or a socket (a process something else starts).

## Recommendation: one "plugin host" protocol, two transports

### The process model

```
Alternera.Application
└─ ExternalPlugins.Supervisor (one_for_one)
   ├─ ExternalPlugins.Registry      (host name → pid, operation catalogue)
   └─ ExternalPlugins.HostSupervisor (DynamicSupervisor)
      ├─ Host "camel"   (GenServer that owns the Port to a JVM)
      ├─ Host "python"  (GenServer that owns the Port to a Python process)
      └─ Host "erp"     (GenServer holding a socket to a sidecar)
```

One `Host` GenServer per configured host. It is the only owner of its port
or socket. It:

- starts the process with `Port.open({:spawn_executable, …}, [:binary,
  :exit_status, {:packet, 4}, :nouse_stdio, …])`. `{:packet, 4}` gives
  length-prefixed frames, so no line parsing and binary payloads are safe.
  `:nouse_stdio` puts the channel on file descriptors 3 and 4 instead of
  stdin and stdout, so a library that prints to stdout (JDBC drivers and
  Camel components do) cannot corrupt the frames. Stdout and stderr go to a
  log file, as the Assistant does with its stderr.
- does a handshake: the host answers `hello` with its protocol version and
  its **catalogue** (operations, each with a settings schema, its outputs
  and whether it has side effects). The registry caches the catalogue; the
  editor and validation read it from there.
- multiplexes: every call carries an id, many calls are in flight at once,
  replies come back in any order. A cap on calls in flight per host gives
  back-pressure: over it, the step fails at once with `host_busy` rather
  than queueing without end.
- holds a deadline per call, taken from the step's `time_left_ms`; it sends
  `cancel` when the deadline passes, and the step's task is killed by the
  runner in any case.
- pings on an interval. A host that misses pings, or that the OS reports as
  exited, is restarted. Calls in flight fail with `host_down`.
- stops the process on shutdown with the same escalation the Assistant uses
  (close the channel, then TERM, then KILL, on the process group).

If the BEAM itself dies (even `kill -9`), the port's pipes close. The host
SDK treats end of file on fd 3 as "exit now", so no orphaned JVMs are left
behind. That rule is the SDK's job, and it is the one rule every host must
follow.

Restarts use the supervisor's intensity limits plus a backoff in the Host
itself (a JVM that dies at boot should not be restarted in a tight loop).
After N failed starts the host is marked `unavailable`: its steps fail with
`host_unavailable`, a system notification is raised, and the rest of the
proxy runs as before. That is the circuit breaker.

### The wire protocol

Frames are `{:packet, 4}` (4-byte big-endian length, then the payload).
The payload is JSON at first: every language has it, and step settings and
`values` are JSON-ready already. MessagePack or Erlang's external term
format (which JInterface can read and write as a library, without becoming
a node) can be added later behind a version bump if JSON shows up in
profiles.

```
→ {"t":"hello","v":1}
← {"t":"hello","v":1,"host":"camel","ops":[{"name":"customer.lookup","schema":[…],"outputs":[…],"side_effect":true}]}
→ {"t":"call","id":17,"op":"customer.lookup","deadline_ms":800,"dry_run":false,
   "settings":{…},"input":{…},"context":{"tenant_id":"…","pipeline_id":"…","step":"…"}}
← {"t":"reply","id":17,"ok":true,"values":{"body":{…},"status":"found"},"summary":{…},"record":{…}}
← {"t":"reply","id":18,"ok":false,"error":{"type":"not_found","message":"…","status":404}}
→ {"t":"cancel","id":19}
→ {"t":"ping","id":20}   ← {"t":"pong","id":20}
```

Large bodies do not go through the frame. The runner already holds big
bodies in files (`Pipelines.Body`, `body_handles?/1`); the call passes the
path, and the host reads it. That also bounds the size of any one frame,
which keeps a port write from blocking the Host for long.

### The adapter plugin

One shipped plugin, say `Alternera.Plugins.External` (id `"external"`,
behind a licence feature), with settings `{"host": "camel", "op":
"customer.lookup", "input": …, "settings": {…}, "targets": […]}`.

- `init/1` checks only the shape (host and op are strings, the input is a
  location or a template, the targets are valid). It cannot know whether
  the op exists, because it must be pure.
- `load/1` and the save path check the op against the registry's catalogue
  and its schema. A step whose host is down or whose op vanished is
  `unavailable`, as an unknown plugin is today.
- `run_in_task?/1` is true, `side_effect?/0` comes from the op's catalogue
  entry, `outputs/0` is the generic set (`body`, `status`, `headers`) plus
  what the op declares. The dry run sends `dry_run: true` and the op
  decides what to describe; the fingerprint is computed on the proxy side
  from host, op and resolved input, so it does not depend on the foreign
  code getting it right.
- Every result is checked like any plugin result: a reply outside the
  protocol is `invalid_result`, a dead host is `host_down`, a deadline
  is `timeout`. None of it can raise into the forwarder.

The editor can render the op's settings from its schema, the same
`t:schema_field/0` shape `settings_schema/0` uses, so a new op needs no
Elixir code.

## Java and Camel

### The Java host

A small jar, the "plugin host SDK", plus the user's code or routes:

- `Main` opens fds 3 and 4 (`/dev/fd/3` and `/dev/fd/4` on Linux and macOS),
  points `System.out` at stderr so nothing stray reaches the channel, and
  exits when fd 3 reaches end of file.
- A reader thread decodes frames; each call runs on its own virtual thread
  (JDK 21+), so a slow JDBC query does not hold up the others. A writer
  serialises replies onto fd 4.
- Plain Java operations implement one interface:
  `Reply call(String op, JsonNode settings, JsonNode input, CallContext ctx)`.

### Camel as the operation runtime

Camel fits this almost too well: it already *is* a catalogue of
connectors, and it can load routes at run time without a compile step.

- The host starts `camel-main` and loads routes from YAML (Camel's YAML
  DSL) or Java. Each operation is a route that starts at `direct:<op>`:

  ```yaml
  - route:
      id: customer.lookup
      from:
        uri: direct:customer.lookup
        steps:
          - to: "sql:select id, name, tier from customer where id = :#${body[id]}?dataSource=#erp"
          - setBody:
              simple: "${body[0]}"
  ```

- A call becomes `producerTemplate.asyncRequestBodyAndHeaders("direct:" +
  op, input, headers)`; the reply's body becomes `values.body`, selected
  headers become other outputs, and a Camel exception becomes
  `{ok: false, error: …}` with the exception class as the type.
- The catalogue comes from the routes: the route id is the op name, and a
  route's description or a small sidecar file gives its schema and outputs.
- What that unlocks without any Elixir work: `camel-sql` / `camel-jdbc`
  (any JDBC database), `camel-jms` and `camel-amqp` (IBM MQ, ActiveMQ),
  `camel-kafka`, `camel-ftp`, `camel-cxf` (SOAP), SAP, Salesforce, LDAP,
  mail, and the rest of Camel's 300-odd components.
- Camel 4's LTS lines are 4.18 and 4.22 as of this writing; pin one. Camel
  JBang defaults to JDK 21, which also gives us virtual threads.

Start-up and memory are the real price, smaller than expected: in the
spike a JVM with Camel and a SQL Server pool is ready in about 0.3 s and
holds about 290 MiB resident under load with the default heap (no `-Xmx`).
So hosts start with the application, one per configured host and not one
per tenant, and the start-up tricks (AppCDS, CRaC, a GraalVM native image)
are optional.

### Why not a JInterface node for Java

See "Ports, JInterface and JNI compared" below. In short: a Java node gets
the same trust as a proxy node, it does not solve starting and supervising
the JVM, and it ties the jar to the OTP release.

## Ports, JInterface and JNI compared

Three names that get mixed up:

- **JNI** (Java Native Interface) is how Java code calls C, and how C code
  embeds a JVM (`JNI_CreateJavaVM`). Using it from Elixir means a NIF that
  hosts the JVM inside the BEAM's own OS process.
- **JInterface** is OTP's Java library (`OtpErlang.jar`, the `jinterface`
  application). It lets a JVM act as an Erlang node: `OtpNode`, mailboxes
  (`OtpMbox`), `OtpErlangObject` for terms, `sendRPC`. It speaks Erlang
  distribution over TCP.
- A **Port** is an OS process the BEAM starts and talks to over pipes.

### JNI: ruled out

A JVM inside the BEAM process breaks every requirement:

- **A crash is the node's crash.** An `OutOfMemoryError` that ends the JVM,
  a native crash in a JDBC driver, or a `System.exit` in a library takes the
  proxy down with it.
- **Signals.** HotSpot uses `SIGSEGV` on purpose (safepoint polls,
  implicit null checks) and installs its own handlers for several signals.
  The BEAM has its own. Making both live in one process needs signal
  chaining (`libjsig`) and is fragile.
- **No restart.** A process can create a JVM once. After
  `JNI_DestroyJavaVM` it cannot create another, so a broken JVM can be
  fixed only by restarting the proxy. Nothing can supervise it.
- **Scheduling.** Every call into Java blocks the scheduler that makes it
  unless it is a dirty NIF, and the JVM's threads compete with the
  schedulers for the same cores, unseen by the BEAM.

### JInterface: works, but it is the wrong trust model

What it offers is real: Erlang terms on both sides with no protocol of our
own, `send` to a registered process, links, and RPC from Java into the
proxy. That last one is also its problem.

**Trust.** Erlang distribution assumes every node is trusted. The cookie
authenticates the connection, and once connected a node may `:rpc.call`
any function on the other: `System.cmd`, `File.rm_rf`, reading the
database. Our releases run distribution already (`RELEASE_DISTRIBUTION=name`
in `rel/env.sh.eex`, `DNSCluster` joining the instances, one shared
cookie). A Java node would be one more member of that trust domain.
`:erlang.set_cookie/2` can give the Java node its own cookie, which keeps
it from talking to the other instances, but it still has full access to
the node it connects to. Plugin code, third-party Camel components and
JDBC drivers would all run with the proxy's full rights.

**The BEAM is still exposed.** A distribution message is decoded by the
runtime before any of our code sees it, and a decoded atom is never freed.
A Java node with a bug that sends unique atoms (an id turned into an atom,
say) grows the atom table until it is full, and a full atom table ends the
node. A message that is too large is decoded into the receiving process's
heap whatever its size. Over a Port we decode the payload ourselves, check
its size first, and `:erlang.binary_to_term(bin, [:safe])` refuses to
create atoms.

**It does not start or supervise the JVM.** `OtpNode` is a library that a
running Java program uses; something else has to start that program,
restart it, and stop it. That something is a Port (or MuonTrap, or
systemd). So JInterface does not replace the Port; it adds a second
channel beside it. Then there are two things that fail separately: the
process can be alive while its node is not connected, or the node can be
connected while the program is stuck.

**Failure detection is cluster-wide.** A node is declared down by missed
distribution ticks, governed by `net_ticktime` (60 s by default, so a hung
peer is noticed after 45–75 s). Shortening it for the Java node shortens it
for the instances too, because it is one setting for the node. With a
Port we choose our own ping interval for the host alone.

**One TCP connection per node pair.** All traffic between the proxy and the
Java node shares one connection. A large reply holds up every other call
behind it, and when the connection's buffer fills, senders block
(`busy_dist_port`).

**Version coupling and packaging.** JInterface keeps up with the
distribution protocol: version 1.14 (OTP 26) made the version 4 node
containers and the new link protocol mandatory, and an OTP 26 node refuses
nodes from releases before OTP 24. So the jar has to come from the same
OTP release as the proxy. Maven Central has only `org.erlang.otp:jinterface`
1.6.1, a community upload from 2016, far too old to connect to OTP 29. The
jar has to be taken from the OTP build in the release image, and it exists
only when OTP was built with a JDK present. This machine's OTP 29 (asdf)
has no `jinterface` at all.

**EPMD and naming.** The default transport registers with EPMD and needs a
node name the proxy can reach. `OtpGenericTransportFactory` can drop EPMD
(a Unix socket, for instance), but that is custom work, and TLS
distribution is not covered by the documentation.

### Ports: what they cost

- **Our own protocol.** A Port carries bytes, so we design the frames and
  the messages (hello, call, reply, cancel, ping) and write a small SDK on
  each side. That is the main cost, and it is a few hundred lines.
- **A codec.** JSON is the simplest. If we want Erlang terms on the wire
  instead, JInterface's `OtpInputStream` / `OtpOutputStream` encode and
  decode the external term format as a plain library, no node involved,
  and the proxy reads them with `binary_to_term(bin, [:safe])`. That gives
  JInterface's term mapping without its trust model. Note that the same
  version coupling applies to the jar, more loosely: the term format
  changes far less than the distribution handshake.
- **Pipes on one machine.** A Port connects to a process the BEAM started.
  A host on another machine or in another container needs the socket
  transport described earlier.

In return, the Port is the channel and the lifecycle at once: the owning
GenServer starts the process, sees it exit (`exit_status`), restarts it,
and knows that when the pipe is gone the process is gone. The foreign code
can only send bytes, which we check before they become terms, and it can
call nothing in the proxy.

### Performance

Measured 2026-10-28 on an Apple M5 Pro (18 cores), OTP 29.1.1, Elixir
1.20.4, Temurin JDK 17. The scripts are throwaway (not in the repository):

- **Port:** a Java echo host reading `{:packet, 4}` frames on fds 3 and 4
  (`:nouse_stdio`) and echoing each from a pool of 8 threads.
- **Distribution:** a BEAM peer on 127.0.0.1 echoing messages. This is
  the wire JInterface speaks, with a BEAM on the far side rather than a
  JVM, so JInterface's own encoding cost is not in it. JInterface itself
  could not be measured here: the local OTP has no `OtpErlang.jar`.

| Round trip, one call at a time | Port (p50 / p99) | Distribution (p50 / p99) |
|---|---|---|
| 100 B | 13.9 / 36.2 µs | 59.0 / 116.1 µs |
| 2 KiB | 14.1 / 23.6 µs | 51.3 / 110.2 µs |
| 64 KiB | 53.1 / 104.2 µs | 77.1 / 145.6 µs |
| 1 MiB | 665 / 988 µs | 480 / 655 µs |

| Throughput, 2 KiB calls | Port | Distribution |
|---|---|---|
| 1 in flight | 69,000 /s | 27,000 /s |
| 8 in flight | 241,000 /s | 196,000 /s |
| 64 in flight | 556,000 /s | 212,000 /s |

Codec cost on the proxy side, per call:

| | Time |
|---|---|
| JSON encode of a call frame (243 B) | 1.7 µs |
| JSON decode of a 20-row reply (1,213 B) | 20.9 µs |
| `binary_to_term(…, [:safe])` of the same reply as ETF (1,566 B) | 7.7 µs |

A bare JVM started and answered its first frame in 53 ms. The Camel host of
the spike (JDK 21, Camel 4.22.2, YAML routes) answers its hello in about
310 ms, Camel's own start being about 185 ms of it.

What the numbers say:

- **The transport is not the bottleneck either way.** A Port round trip is
  about 14 µs and distribution about 50 µs for a small call; a SQL query to
  Azure is milliseconds, so either is under 1 % of a step's time. The Port
  is the faster of the two for ordinary calls; distribution is faster only
  around a megabyte, where TCP's larger buffers beat a pipe's.
- **The codec costs more than the transport.** Decoding a modest JSON reply
  takes longer than the Port round trip. ETF decodes about 2.7 times
  faster. If profiles ever show it, ETF over the Port (JInterface's
  `OtpOutputStream` on the Java side, `binary_to_term(bin, [:safe])` here)
  is the switch to make, and the transport stays as it is.
- **Keep CPU work out of the Host GenServer.** One GenServer owning the
  port serialises everything it does. Encoding and decoding belong in the
  step's own task: the task encodes the frame, the Host only writes
  binaries and routes replies by id, and the task decodes its reply. Then
  the Host does almost nothing per call, and calls in flight scale as the
  throughput table shows.
- **Big payloads block both.** Each has one channel: a 16 MiB message held
  a 2 KiB one behind it for 8 ms over distribution, and a pipe behaves the
  same way. Sending large bodies as file paths (`Pipelines.Body` already
  holds them in files) keeps every frame small.
- **Start-up is the cost a user will notice**, and only once: the host
  starts with the application, not on a call.

### Verdict

| | Port | JInterface | JNI |
|---|---|---|---|
| A Java crash takes the proxy down | no | no | **yes** |
| A buggy Java side can end the BEAM | no (we decode, `:safe`) | yes (atoms, huge messages) | yes |
| Starts and restarts the JVM | yes | no, needs a Port or systemd too | no, cannot restart |
| What the Java code may do in the proxy | send replies | anything (`rpc`) | anything |
| Hung-process detection | our ping, per host | `net_ticktime`, node-wide | none |
| Effect on the instances' cluster | none | joins the trust domain | none |
| Jar must match the OTP release | no (JSON) | yes | n/a |
| Protocol to design | small, ours | none | none |
| Reverse calls (Java into the proxy) | as protocol messages we allow | free, unrestricted | free |

The Port is the recommendation. JInterface is worth keeping in mind only as
a term codec over the Port, never as a node.

## Databases over JDBC

Three ways, in order of preference:

1. **Native Elixir drivers** where a solid one exists: Postgres
   (`postgrex`, already a dependency), MySQL/MariaDB (`myxql`), SQL Server
   (`tds`), SQLite (`exqlite`). These would be an ordinary built-in "Query"
   plugin with its own pool, no foreign process at all.
2. **Camel `sql` / `jdbc` routes in the Java host** for everything else:
   Oracle, DB2, AS/400, Informix, SAP HANA, Teradata, Snowflake. The JDBC
   driver jar goes on the host's class path, HikariCP pools per data source,
   and the query is a route. This is the general answer to "Elixir does not
   talk to everything".
3. A **dedicated JDBC operation** in the Java host (no Camel), if a
   Camel-free host is wanted: `{"datasource": "erp", "sql": "…", "params":
   […]}`, prepared statements only, row limit and query timeout enforced by
   the host.

OTP's own `odbc` is not an option: OTP 29 lists parts of it as deprecated.

Whatever the route, two rules: queries take bound parameters only (no
string templating of SQL from request data), and data sources, URLs and
credentials are host configuration, never step settings a pipeline author
types in.

### The concrete case: SQL Server with an authentication `tds` cannot do

The Elixir `tds` driver (2.3.8) supports SQL Server logins only (`username`
and `password` in the login packet). It does not support Windows
authentication (NTLM, Kerberos) or Microsoft Entra ID (Azure AD) tokens.
Microsoft's own JDBC driver, `mssql-jdbc`, supports all of them through
connection properties:

| Authentication | `mssql-jdbc` properties | What the host needs |
|---|---|---|
| Kerberos (Windows integrated, from Linux or macOS) | `integratedSecurity=true;authenticationScheme=JavaKerberos` | a keytab or a ticket cache, `krb5.conf`, the server's SPN; a JAAS config |
| NTLM | `integratedSecurity=true;authenticationScheme=NTLM;domain=…;user=…;password=…` | domain credentials (driver 7.4+) |
| Entra ID service principal | `authentication=ActiveDirectoryServicePrincipal`, client id in `userName`, secret in `password` | the app registration's id and secret (9.2+, secret in `password` since 10.2) |
| Entra ID service principal, certificate | `authentication=ActiveDirectoryServicePrincipalCertificate` | client id and certificate (12.4+) |
| Entra ID managed identity | `authentication=ActiveDirectoryManagedIdentity` | to run in Azure (12.2+) |
| A token got elsewhere | `accessToken` (a `SQLServerDataSource` property) | code that fetches and refreshes the token |

So this is exactly the case the Java host is for: a data source defined in
the host configuration with the right driver properties, a HikariCP pool
over it, and operations (Camel `sql` routes or the plain JDBC operation)
that name the data source. Kerberos is the fiddliest: the JVM needs the
keytab and `krb5.conf`, ticket renewal is the driver's (JAAS) job, and the
host needs to resolve the server's SPN, all of which is host configuration
and none of it pipeline settings.

#### Entra ID in particular

The case at hand is Entra ID. Two ways:

1. **The Java host with `mssql-jdbc`.** `authentication=ActiveDirectoryServicePrincipal`
   (client id and secret), `…Certificate`, or `ActiveDirectoryManagedIdentity`
   when the proxy runs in Azure. The driver fetches the token, caches it and
   gets a new one for each new connection; the service-principal modes need
   `msal4j` on the class path, managed identity `azure-identity`. Nothing
   about tokens is ours to write. Azure SQL insists on TLS (`encrypt=true`).
2. **Teach `tds` the token login, no JVM.** Entra login in TDS is a
   protocol feature, not a different protocol: the client says in PRELOGIN
   that it does federated authentication, and LOGIN7 carries the access
   token in a `FEDAUTH` feature extension (the "security token" library)
   in place of a password. The proxy fetches the token itself with an
   OAuth client-credentials request to
   `https://login.microsoftonline.com/<tenant>/oauth2/v2.0/token`, scope
   `https://database.windows.net/.default`, using `Req`, and hands a fresh
   one to every new connection through `DBConnection`'s `:configure`
   option, which runs before each connect. A token is checked only at
   login, so pooled connections outlive it. This is a fork of `tds` (no
   upstream support exists) and a protocol change we test only against a
   real Azure SQL database.

With the Camel host, the Entra data source and an operation over it are
one routes file. Camel's `{{…}}` placeholders read the client id and secret
from the host's environment or properties, so they never appear in a
pipeline:

```yaml
- beans:
    - name: erp
      type: com.zaxxer.hikari.HikariDataSource
      properties:
        jdbcUrl: "jdbc:sqlserver://{{erp.server}}.database.windows.net:1433;database={{erp.database}};encrypt=true;authentication=ActiveDirectoryServicePrincipal"
        username: "{{erp.client-id}}"
        password: "{{erp.client-secret}}"
        maximumPoolSize: 5

- route:
    id: customer.lookup
    from:
      uri: direct:customer.lookup
      steps:
        - to: "sql:select id, name, tier from dbo.customer where id = :#${body[id]}?dataSource=#erp&outputType=SelectOne"
```

The next database, queue or SOAP service is another file like it, and the
proxy side does not change.

The first is the safer one to make work, and it builds the general plugin
mechanism along the way. The second is less machinery if Entra login to
SQL Server is the only reason to reach outside the BEAM. It runs inside the
proxy, but as Elixir, so it cannot crash the BEAM either. Its risk is
getting the protocol right and keeping a driver fork alive.

A JVM is not the only way to get there. Rust's `tiberius` and Go's
`go-mssqldb` also speak NTLM, Kerberos (GSSAPI) and Entra tokens, and a host
written in either is a small binary instead of a JVM, behind the same port
protocol. The JDBC driver is still the reference implementation, the one
Microsoft supports, and the one the Camel route gives for free.

## Secrets

A step never sees a secret's value today. The foreign host should not get
the tenant's secrets either, except those an operation is configured to
use. Two options:

- credentials live in the host's own configuration (a data source defined
  once by whoever runs the proxy), and steps name the data source; or
- a step's input may carry `{{secret.NAME}}` references, and the Host
  GenServer, at the moment it writes the frame, swaps them in, as
  `Pipelines.WireSecrets` does for a request. The value then exists in the
  frame and the foreign process only, and the execution record keeps the
  reference.

The first is simpler and safer; the second follows the existing model.

## Tenancy

A host is shared between tenants (a JVM per tenant does not scale). The
call context carries `tenant_id`, and the host configuration says which
tenants may use which host or data source; the adapter refuses a call
outside that list before it reaches the wire. A tenant that needs real
isolation gets its own host entry. Hosts are a per-instance concern in the
multi-instance deployment: every proxy node supervises its own, and nothing
crosses distribution.

## Other languages

The protocol is the whole interface, so a host in Python, Node, Go or Rust
is a page of SDK code (read a 4-byte length, read a frame, write a frame,
exit on end of file). The socket transport is the same frames over TCP or
a Unix socket, for a host that runs in its own container or on another
machine; then the container platform restarts it and the Host GenServer
only reconnects, with the same `host_down` handling meanwhile.

gRPC is the alternative for that socket transport (the Elixir `grpc`
package is on a 1.0 line, with the server split into `grpc_server`). It
buys code generation for many languages and costs a protobuf schema plus an
HTTP/2 client stack in the proxy. The framed JSON protocol is less work and
already covers the port case, so gRPC is worth it only if third parties are
meant to write hosts against a published schema.

## What works today, with no code

A Camel application that exposes routes over HTTP (`platform-http` or the
REST DSL) can already be called from a **Request** step. That is a
reasonable way to try the Java side before building anything. What it lacks:
nobody supervises the JVM, there is no catalogue for the editor, every
call pays an HTTP round trip and its auth, and errors come back as HTTP
statuses instead of typed step errors.

## Failure modes

| What happens | What the proxy does |
|---|---|
| Foreign process crashes, OOMs, or `System.exit`s | Port sends `exit_status`; calls in flight fail `host_down`; the Host restarts it with backoff. |
| Foreign process hangs | Ping misses, then TERM and KILL, then restart; calls time out at their deadline. |
| One call is slow | Its step's deadline fails it (`timeout`); `cancel` is sent; other calls go on. |
| Host floods replies or sends garbage | Frame over the size cap or invalid JSON: the Host logs it, kills the process and restarts it. Unknown ids are logged and dropped. |
| Too many calls | Over the in-flight cap: `host_busy` at once. |
| Host keeps failing to start | Marked `unavailable` after N tries; system notification; its steps fail fast. |
| BEAM is killed | Pipes close; the SDK exits on end of file; no orphans. |
| Library writes to stdout | Harmless: the channel is fds 3 and 4. |

## A possible order of work

1. Spike: a Host GenServer and a 100-line Java echo host over `{:packet, 4}`
   and `:nouse_stdio`, with the kill tests from the table above. This proves
   the supervision story before anything else is built.
2. The protocol (hello, catalogue, call, cancel, ping) and the Java SDK.
3. The `External` adapter plugin: settings, catalogue checks, outputs,
   dry run and play, the editor rendering an op from its schema.
4. Camel in the Java host: YAML routes as operations, data sources from host
   configuration, one JDBC example end to end.
5. Host configuration and status in the UI (start, stop, logs, which
   tenants may use it), user guide pages, the internals chapter.
6. The socket transport, then SDKs for other languages as they are asked for.

## Open questions

- Who configures hosts: whoever runs the proxy (config files, like TLS),
  or tenant admins in the UI? The answer decides how much of the host
  configuration is a security boundary.
- Do we ship a Java host (and a JRE in the Docker image), or document the
  SDK and let operators bring their own?
- Should a "Query" plugin on native Elixir drivers come first, since it
  covers Postgres, MySQL and SQL Server with no JVM at all?
- Is the reverse direction wanted: Camel routes that call into the proxy
  (a Camel component that sends exchanges to a pipeline)?

## Spike results (2026-10-28)

What exists:

- `Alternera.ExternalPlugins.Host` (`packages/alternera_plugin_external/lib/alternera/external_plugins/host.ex`):
  the GenServer described above, with the stream-mode framing of
  `ExternalPlugins.Frame`, handshake, calls multiplexed by id, deadlines and
  cancel, the in-flight cap, pings, restart with backoff, `:unavailable`,
  and stopping on close, then TERM, then KILL. `ExternalPlugins.Supervisor`
  (registry and dynamic supervisor) and `ExternalPlugins.CamelHost` (the
  command line). Not started by the application.
- `packages/alternera_plugin_external/plugin_hosts/camel`: the Java host (JDK 21, Camel 4.22.2, Maven), with
  routes as operations, virtual threads per call, and `--debug-ops` for the
  tests. Examples: a `greet` route, SQL Server with a SQL login (Docker),
  and the same routes for Azure SQL with an Entra service principal.
- `test/alternera/external_plugins/host_test.exs`: 14 tests against a
  real JVM, about 10 s, skipped when the host is not built. Passed three
  runs in a row.

What the tests prove (each against the real JVM):

| Case | Result |
|---|---|
| Hello and catalogue, a Camel route call | answers |
| Unknown operation | `{:op_failed, "unknown_op", …}`, host stays ready |
| 50 calls of 300 ms at once | all answered, well under 3 s |
| Call past its deadline | `:timeout`, nothing left in flight, next call works |
| Over the in-flight cap | `:host_busy` at once |
| Caller killed mid-call | call cancelled, nothing left in flight |
| `Runtime.halt` in the JVM | calls in flight `:host_down`, new OS pid, ready again |
| JVM frozen with SIGSTOP | missed pong, killed, new OS pid |
| Bytes that are not a frame | killed and restarted |
| Header announcing 2 GB | refused at the header, nothing buffered |
| Writing to fd 1 | lands in the log, channel unaffected |
| JVM that cannot start | `:unavailable`, calls refused at once |
| Stopping the Host | OS process gone |
| BEAM killed with SIGKILL | JVM exits on its own (end of file on fd 3) |

Against SQL Server 2022 in Docker (amd64 under Rosetta, so slower than
real hardware), through `examples/sqlserver/local.yaml`:

- lookup by id, a list by tier, a missing row (`nil`), and an injection
  attempt that stays a bound parameter;
- 1.35 ms per lookup in turn, about 3,400 lookups/s with 32 in flight
  over a pool of 5;
- host ready in about 310 ms, about 290 MiB resident after the load.

Found by the spike: a relative `log_path` was opened after `cd` into the
host's directory (fixed: expanded first), and a route answering nothing
sent `""` instead of `null` (fixed).

Not proved: the Entra service-principal login. It is one JDBC URL
(`examples/sqlserver/entra.yaml`) and needs an Azure SQL database to run
against.

## Later

- **Faster start-up**: measured, see "Start-up: JVM, archives, native
  image" below.
- **Several processes per host**: built, see "Host pools" below.

## The External step (2026-10-28)

`Alternera.Plugins.External` (`external`, experimental: installed only
with `:experimental_plugins`) is the adapter this document proposed:

    %{"host" => "erp", "operation" => "customer.lookup",
      "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
      "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]}

- Inputs are a Call step's (`Pipelines.CallInputs`): templates or
  locations, sent as one JSON object. Templates take plain variables only;
  credentials stay in the host's configuration.
- Hosts are the installation's: `config :alternera_plugin_external,
  hosts: [%{name:, kind: :camel | :command, size:, routes:, properties:,
  native:, tenants: :all | [ids]}]`. `ExternalPlugins.Supervisor`, started
  by the package's own application, starts a pool per entry; with none it
  starts only its registries.
- Errors: `unavailable` (no host, not this tenant's, no ready member;
  nothing sent), `timeout`, `connection` (sent and lost, never repeated),
  `invalid_input`, `operation_failed` (the operation's own error). Every
  error carries `outbound_us`.
- The host and the operation are checked when the step runs, not at save:
  hosts start after pipelines load, and an operation is a route that can
  change without the proxy knowing. The editor checks against the running
  host's catalogue instead.

Tests: `test/alternera/plugins/external_test.exs` (settings) and
`external_run_test.exs` (the pipeline runner against a real Camel pool:
a route call, a JSON answer from mixed inputs, the dry run's fingerprint,
an unknown operation, a tenant not listed, a step timeout that cancels,
a member dying mid-call while the pool serves on), on the JVM and on the
native image.

## Start-up: JVM, archives, native image (2026-10-28)

The same host, the same workload (greet and the SQL Server routes against
the Docker SQL Server), median of 5 starts each, on the M5 Pro. "Ready" is
from `Host.start_link` to the hello answer; "first SQL" is the first
lookup after that, which opens the Hikari pool (driver set-up and a TLS
handshake); "RSS" is after 1,500 lookups.

| Build | Ready | First SQL | Steady SQL | RSS |
|---|---|---|---|---|
| JDK 21 (Temurin) | 324 ms | 236 ms | 0.82 ms | 202 MiB |
| JDK 21, `-Xmx64m -XX:+UseSerialGC -XX:TieredStopAtLevel=1` | 294 ms | 230 ms | 0.96 ms | 119 MiB |
| JDK 21, AppCDS (`-XX:+AutoCreateSharedArchive`, 28 MB archive) | 181 ms | 185 ms | 0.83 ms | 219 MiB |
| JDK 25 (GraalVM CE's JVM) | 389 ms | 253 ms | 0.85 ms | 299 MiB |
| JDK 25, AOT cache (`-XX:AOTCache`, 42 MB) | 239 ms | 225 ms | 0.88 ms | 397 MiB |
| **GraalVM native image** (CE 25, 65 MB binary) | **36 ms** | **27 ms** | 0.91 ms | **90 MiB** |

CPU-bound work, where a JIT helps: echoing a 40 KB JSON document (the host
parses and writes it) costs 1.21 ms per call warm on JDK 21 and 1.35 ms in
the native image; with 16 calls in flight, 6,970 calls/s against 4,132.
Native Image CE has only the serial collector and no profile-guided
optimisation (both are in Oracle GraalVM), which is most of that gap.

### What the native image takes

- **A build step.** `packages/alternera_plugin_external/plugin_hosts/camel/build_native.sh` after `mvn
  package`: about 50 s and 3.5 GiB of build memory, per platform (a Linux
  image for the Docker deployment is built on Linux).
- **Metadata from two sources.** GraalVM's tracing agent, run over the
  host's own paths (greet, the SQL routes, the debug operations), records
  what the host code, Jackson, Hikari and the JDBC driver reach by
  reflection (`src/main/native-image`, 112 types). That alone is not
  enough: the first route written after the build that used another Camel
  language (`constant`) or data format (Jackson `marshal`) refused to
  start. `camel_services_metadata.py` fixes that generically: Camel finds
  every component, language, data format and configurer through files
  under `META-INF/services/org/apache/camel/`, so the build registers all
  of them (130 classes for the jars in the spike). After that, new routes
  using `constant`, `log`, `marshal`/Jackson and `split` ran in the native
  image unchanged.
- **`-H:+AddAllCharsets`**: without it the YAML loader's encoding
  detection fails at start (`UTF-32BE` is not in a default image).
- **A normal exit for the JVM archives.** AppCDS and the AOT cache write
  their archive when the JVM exits normally, so the host now ends with
  `System.exit` (and a 30 s watchdog that halts it if the shutdown hangs)
  instead of `Runtime.halt`.

### What still breaks in the native image

- **Reflection a route asks for by name.** `${body[name].toUpperCase()}`
  calls `String.toUpperCase` by reflection; the native host answers that
  call with `MissingReflectionRegistrationError` (an ordinary
  `{:op_failed, …}`; the host stays up). `#class:…` bean references fail
  the same way, at start. Each needs a metadata entry and a rebuild.
- **Anything not on the build's classpath.** A new component or JDBC
  driver jar means a rebuild; a JVM host only needs the jar.
- **Libraries without native support.** Not hit in the spike (Hikari,
  `mssql-jdbc` and `msal4j` worked through the recorded metadata for the
  SQL login), but the Entra service-principal path through MSAL has not
  been run natively, and each new driver is a new unknown.

### Recommendation

The JVM stays the default: it runs any route and any jar without a
rebuild, and 0.3 s plus a first query of 0.2 s is paid once per start,
not per call. AppCDS is the cheap improvement worth taking now (one
training run at build time, start-up nearly halved, no code changes). The
native image is for a fixed set of routes and drivers that must start
fast or run many members in little memory (a pool of 4 natives is about
the memory of 2 JVMs); the build and the metadata are the price, and a
route that works on the JVM must be tested on the native build before it
ships.

## Host pools (2026-10-28)

`Alternera.ExternalPlugins.Pool` (`packages/alternera_plugin_external/lib/alternera/external_plugins/pool.ex`)
serves one host name with N `Host` members, each with its own OS process
from the same spec (each with its own log file, `host-1.log` …).

- **No process in the call path.** A member is registered in a
  duplicate-key `Registry` under `{:pool, name}` only while it is ready,
  and writes its number of calls in flight into a `:counters` array the
  pool shares. `Pool.call/4` reads the registry (ETS) and two counters: of
  two ready members at random it takes the less loaded ("power of two
  choices"). There is no pool GenServer for calls to queue behind.
- **Failover only where it is safe.** The Host's errors now say whether
  the call left the proxy (`Host.not_sent?/1`): `:host_starting`,
  `:host_restarting`, `:host_busy`, `:host_unavailable` and `:host_gone`
  were never sent, so the pool tries another member, each once, within the
  call's deadline. `:host_down` and `:timeout` were sent; they are returned,
  never repeated, because the operation may have had effects. With no ready
  member: `:no_ready_host`.
- **Drain and restart.** `Host.restart/1` takes the member out of the pool,
  refuses new calls with `:host_restarting` (which the pool sends
  elsewhere), waits for the calls in flight up to `:drain_timeout_ms`, then
  closes the channel and starts a new process. It does not count as a
  failure. `Pool.rolling_restart/2` does that to one member at a time and
  waits for each to be ready with a new OS pid before the next.

Tests (`test/alternera/external_plugins/pool_test.exs`, real JVMs, 6
tests; with the Host tests 20, about 18 s, passed four runs in a row):

| Case | Result |
|---|---|
| 300 calls over 3 members | every member serves, none fewer than 50 |
| One of 3 members SIGKILLed under load (6 callers) | only `:host_down`, at most one per caller; over 100 calls answered; the member comes back |
| One of 2 members at its in-flight cap | 20 calls all answered by the other |
| No member can start | `:no_ready_host` at once |
| Restart with a call in flight | the call is answered, new calls refused meanwhile, new OS pid, no failure counted |
| Rolling restart of 3 members under load (6 callers) | every call answered, every OS pid replaced |

Memory is the cost: each member is a JVM (about 290 MiB in the spike with
the default heap). Two members are the smallest pool that survives a crash
and a restart without refusing calls; more only pay for themselves when one
JVM's threads or connection pool are the limit.

## Wire format: beyond JSON (2026-10-28)

The spike's frames carry JSON: `Host.call` encodes
`{"op","input","deadline_ms"}` with `:json.encode`, and a reply must be
`{"ok":true,"values":{…}}`. Text that is not JSON (XML, CSV) travels as a
JSON string, but three things do not fit:

- **Binary bodies.** A PDF, an image or any body that is not valid UTF-8
  fails as `invalid_input` before it is sent.
- **Content types.** A route cannot say its answer is `application/xml`;
  only a map or list written to the whole response body gets one
  (`application/json`).
- **Size.** Escaping a body into a JSON string copies it, and every frame
  is capped at `max_frame_bytes` (16 MiB).

What is needed is the shape of an HTTP message, and of a Camel `Message`:
a small head (operation, inputs, content type) and a body of raw bytes. The
frame layer already carries any bytes; only the payload format decides.

### Hosts that are not Camel

Nothing in the protocol is Camel's: a host is an executable that reads
frames on fd 3 and writes them on fd 4.

- **Ruby, Python, Node**: a helper of about a page per language (framing,
  hello, ping, the call loop) and the plugin author writes only the
  operations. The same supervision, pools and timeouts apply. Ruby and
  Python run one CPU-bound call at a time (the interpreter lock), so a pool
  size above 1 is the way to more CPU; I/O-bound calls are not affected.
- **Shell scripts and CLI tools**: framing in a shell is not reasonable.
  For them, CGI (RFC 3875) is the existing protocol: one process per call,
  inputs as environment variables, the body on stdin, the answer on stdout
  (optionally behind `Content-Type:` and a blank line), the exit code as the
  outcome and stderr as the message. It belongs inside a generic **exec
  host**, an ordinary long-running host that speaks the protocol and starts
  one child per call, so the proxy sees the same catalogue, supervision and
  pool. Three rules for it: inputs never reach a shell command line (env
  vars or argv only), a timeout kills the child's whole process group, and
  stdout is capped. A port cannot close a child's stdin alone (closing the
  port closes both directions), which is a second reason not to run scripts
  from the BEAM directly.

### Existing protocols

| Protocol | Shape | Binary | Used by |
|---|---|---|---|
| MessagePack-RPC | `[0,id,method,params]` request, `[1,id,error,result]` response, `[2,method,params]` notification | native (`bin`) | Neovim (API and remote plugins), Kong external plugins (`MsgPack:1`) |
| Protobuf, length-prefixed | a schema'd message behind a 4-byte length | native (`bytes`) | Kong external plugins (`ProtoBuf:1`), Airbyte's socket mode |
| gRPC | protobuf over HTTP/2, unary and streaming calls | native | Envoy `ext_proc`, HashiCorp go-plugin |
| JSON-RPC 2.0, LSP framing | `Content-Length: N` head, JSON body | base64 only | LSP, MCP |
| Lines of text | one message per line on stdin/stdout | no | Telegraf `execd`, Redpanda Connect `subprocess` (replies capped at 64 KiB), Airbyte (newline JSON) |
| CGI | one process per call | native | web servers, scripts |

Integration platforms share no standard: simple tools use lines of text,
proxies with heavy extension needs use gRPC, and Kong, the closest match to
this design (plugin servers as separate processes that the gateway starts,
restarts and stops, over a Unix socket), offers both MessagePack-RPC and
length-prefixed protobuf. Fluentd and Fluent Bit use MessagePack too, for
their own forward protocol, not for RPC.

### MessagePack-RPC

The spec defines the three message shapes and nothing about framing or
transport. Replies may come in any order, so several calls are in flight at
once, as the pool needs. It maps onto the spike's frames one to one: the
msgid is the call id, cancel and ping become notifications, the body is a
`bin` value next to the inputs.

The RPC libraries are mostly abandoned (msgpack-rpc-java last updated 2016,
the Erlang one 2017, Python 2021). The format libraries are not:
`msgpack-java` 0.9.12 came out in May 2026, and `msgpax` (last release 2023)
has about 100k downloads a week. Neovim's and Kong's clients both build the
RPC layer themselves on a format library, and so would we: it is three
array shapes. Kong reads its stream with a streaming unpacker; keeping the
4-byte length in front of each message instead keeps the size check before
buffering.

### Protobuf

Protobuf does not need gRPC: Kong's `ProtoBuf:1` is protobuf messages
behind a 4-byte length over a plain Unix socket, which is the spike's
framing. What it brings:

- **A published schema.** A `.proto` file is the contract; field numbers
  give forward and backward compatibility, and third parties generate code
  for any language from it.
- **Typed, compact, fast.** `bytes` fields carry bodies raw.
- **Mature libraries**: protobuf-java, google-protobuf for Ruby, Python and
  Node, the `protobuf` package for Elixir.

What it costs:

- **Inputs and outputs are dynamic.** They come from step settings and can
  be any JSON-shaped value. `google.protobuf.Struct` has no `bytes`, so the
  schema needs its own `Value` message (a `oneof` of null, bool, number,
  string, bytes, list, map), and every host converts to and from it.
- **Code generation** in every host language: a `protoc` step for a Ruby
  helper that would otherwise be a page of code.
- **No streaming.** Like MessagePack-RPC, streaming comes from gRPC, not
  from protobuf.

The envelope would be small:

```proto
message Call  { uint64 id = 1; string op = 2; map<string, Value> inputs = 3;
                bytes body = 4; string content_type = 5; uint32 deadline_ms = 6; }
message Reply { uint64 id = 1; bool ok = 2; map<string, Value> values = 3;
                bytes body = 4; string content_type = 5; Error error = 6; }
```

So the choice is between a schemaless format whose values look like the
JSON the steps already handle (MessagePack) and a published, typed contract
(protobuf). For hosts written in this repository MessagePack is less work;
protobuf pays off when others are meant to write hosts against a schema.
Kong offering both suggests the second need arrives.

### Streaming

Neither MessagePack-RPC nor protobuf streams by itself; gRPC does, with
flow control built in. Over the spike's framing, streaming is a convention,
the way Kong uses notifications during a call:

```
→ [0, 7, "file.export", [inputs, nil]]       call; the body follows as chunks
→ [2, "chunk",  [7, <<bytes>>]]              request body, chunk by chunk
→ [2, "end",    [7]]
← [2, "chunk",  [7, <<bytes>>]]              answer body, chunk by chunk
← [1, 7, nil, {"content_type": "text/csv"}]  the response ends the call
← [2, "credit", [7, 4]]                      the receiver allows four more chunks
```

The call id ties the chunks together, credits give backpressure (without
them the proxy buffers whatever a fast host sends), and cancel stops the
stream. On the Camel side a streamed body is an `InputStream`, and a
streaming route result (a JDBC result set split into rows) feeds the
chunks.

The protocol part is small. The larger part is the step: it would have to
stream a body into the call and the answer out to the client, instead of
writing a whole `response_body`, which changes how the Implementation sends
its response. Fix the chunk, end and credit messages in the protocol when
it changes format; build streaming in the step when a case needs it. Up to
`max_frame_bytes` a body fits in one message, and a file path in the head
covers larger ones.

## HTTP as the call protocol (2026-10-28)

If external calls are to be recorded in `http_exchanges` like any other
call, the strongest option is to make each call an HTTP request. The host
runs a small HTTP server on loopback; the Port and its fd 3/4 channel stay,
but only for the lifecycle (hello announcing the listening port, the
catalogue and the protocol it speaks, ping, drain, and end of file on fd 3
when the BEAM dies).

```
POST /ops/customer.lookup HTTP/1.1
Content-Type: application/json
Authorization: Bearer <per-boot token>
Alternera-Deadline-Ms: 800

{"id":"C-1"}
```

The answer is any status, content type and body. Head plus body, content
types, binary bodies and chunked streaming are all HTTP's own, and readable
in the monitor without a decoder.

### What the proxy already has

The Request step makes its calls through `Proxy.ForwardCall`: in process,
on a private loopback socket pair, served by the forward door's own handler
(`Streaming.H1PoolForwarder`). An External call sent the same way would get,
from code that exists:

- **its own exchange row**, with `parent_exchange_id`, the trace, redaction,
  body spooling to files and the monitor (the recording question, answered
  without a mapping);
- **forward-side mocks and spies**, so pipeline tests can stub an external
  operation the way they stub an upstream;
- the forward side's upstream connections: the H1 pool, and the H2 holder
  with its flow control, both covered by the conformance suites.

Three things stand in the way:

- **The SSRF guard refuses loopback** (`SsrfProtection`, 127.0.0.0/8).
  The allowlist is the wrong tool: it would let any tenant's Request step or
  forward client reach the host's port. The call needs an internal target
  instead, such as a reserved name (`<host>.external.internal`) that only
  the External step can produce and that the dial maps to the member's
  port. The per-boot token then guards the port against other local
  processes.
- **Forward-side pipelines** matched on the host would run on these calls
  too. That is either a feature (add credentials, log) or a surprise; the
  reserved name keeps them from matching by accident.
- **No Unix sockets.** `H1Dialer` and `H2Connector` dial TCP only;
  `:gen_tcp` can dial `{:local, path}`, but that is new code through the
  dial and SSRF paths. Loopback TCP on a port the host picks (port 0) and
  announces at hello is enough to start.

### HTTP/1.1 or HTTP/2

Both give concurrency. What differs:

| | HTTP/1.1 (pool of keep-alive connections) | HTTP/2 cleartext (h2c, prior knowledge) |
|---|---|---|
| Calls in flight | one per connection; the pool opens more (cheap on loopback) | many streams on one connection |
| Cancel | close the connection | `RST_STREAM`, the connection stays |
| Streaming backpressure | TCP, per connection | per stream, `WINDOW_UPDATE` |
| Outcome after a streamed body | no (status comes first) | trailers |
| Safe failover | a refused connection was never sent; a written request with no answer is unknown | `REFUSED_STREAM`, and `GOAWAY`'s last stream id say exactly which calls were not processed |
| Servers | every language | Vert.x and Netty (Java), Falcon (Ruby), Hypercorn (Python); not Puma, not Uvicorn |

HTTP/2 is the better wire where the server has it, and the most useful
part for this design is not multiplexing (loopback connections are cheap)
but the cancel, per-stream backpressure and the exact "not processed"
signals for failover. Requiring it would shut out the common Ruby and
Python servers. So the host says in its hello which it speaks, `h1` or
`h2c`, and the proxy dials that and nothing else: a cleartext dial has no
ALPN to negotiate with, and guessing is exactly finding F14 in
`docs/CONFORMANCE_FINDINGS.md` (a cleartext upstream dialled with h2c prior
knowledge, an HTTP/1.1 origin answering with a 502).

### The Camel host over HTTP

Camel's `platform-http-vertx` (4.22.2, on Vert.x 4.5.35) is not the right
server for it: `VertxPlatformHttpServer.startServer` builds a default
`HttpServerOptions` (only TLS is configurable), and the configuration has a
bind host (default `0.0.0.0`) and port (default 8080), so no Unix socket
and no HTTP/2 settings. The host should instead own a Vert.x `HttpServer`
itself and keep the routes as they are, `direct:` endpoints called with a
`ProducerTemplate`, as `CamelRuntime` does now. Vert.x 4.5 accepts h2c
prior knowledge by default (`DEFAULT_HTTP2_CLEAR_TEXT_ENABLED = true`, 100
concurrent streams), and its docs say a server listens on a Unix socket
with JDK 16+ or a native transport. Untested: Vert.x and Netty in our
native-image build, which needs its own reachability metadata.

### Hosts in other languages, and scripts

A Ruby, Python or Node host is any HTTP framework plus the hello on fd 4
(the port and the catalogue). The exec host turns CGI into HTTP: CGI was
made as HTTP's process-per-request mapping, so a script's `Content-Type:`
head, stdout and exit code translate directly.

### What changes from the spike

- `Host` keeps the Port, the hello, ping, restart and drain; the call
  frames and the 64-call in-flight cap move to HTTP (the pool or the H2
  holder bounds concurrency).
- `Pool.call/4` keeps choosing the member; the dial goes to that member's
  announced port.
- The External step builds an HTTP request (head from the inputs, a body
  from a location) and writes the response's status, headers and body
  through its targets.
- The recording, the mocks and the body handling are the forward side's.

### Spike results (2026-10-28)

Built behind `http: true` on a host entry (since replaced by `protocol`, below); a host without it keeps the
frame calls. What it is:

- **Java.** `HttpChannel` (Vert.x core 4.5.35, the version Camel 4.22.2
  uses): one event loop on `127.0.0.1:0`, HTTP/1.1 and h2c on the same
  port, calls on virtual threads, `Alternera-Host-Token` checked in constant
  time, the body capped at `--max-frame`, the call cancelled on a closed
  connection or `RST_STREAM` and answered 504 at `Alternera-Deadline-Ms`. A
  JSON body is the input, any other body reaches the route as bytes with
  its `Content-Type`; the route's body and `Content-Type` header are the
  answer (`CamelRuntime.exchange/3`). The hello carries
  `"http": {"port", "protocols": ["h1", "h2c"]}`.
- **Proxy.** `Host` hands every start a new token and registers the
  endpoint beside its counter; `Pool.checkout/2` picks a member;
  `ExternalPlugins.HttpCall` sends the call through `ForwardCall` with
  `external:` set; `ExternalPlugins.Endpoint` is the dial's one loopback
  exception, for that call alone.
- **The call is the host's, not the tenant's.** A forward call is written
  to the forward handler as HTTP/1.1. `H1PoolForwarder` recognises one from
  `ForwardCall`'s `external:` while its target is still that host: it bridges
  exactly when the host speaks HTTP/2, past the tenant's outbound settings
  and a Configuration step, because a host speaks one protocol and those
  could only fail the call. The same check gives the dial its loopback
  exception (`reverse_trusted?: :external`) and writes the token into the
  head as it leaves, so no pipeline and no recording ever holds it.
- **Since 2026-11-07 this is the SDK's, not External's.** The plugin SDK
  took the mechanism over in general form: a plugin claims a host suffix
  (`Plugin.Provisional.Upstream`, installed by `ReservedUpstreams`), and its
  own call (`Plugin.Provisional.Outbound` with `upstream:`) is dialed where
  the plugin's `dial/2` says, pinned to its `protocol`, with its `headers`
  written as the request leaves. External claims `.external.internal`,
  `HttpCall` calls `Outbound.call/3`, and `ForwardCall`'s `external:` and
  `reverse_trusted?: :external` are gone.

Measured against the dev server, the SQL Server example routes and a pool
of two JVM members:

| Check | Result |
|---|---|
| `customer.lookup` through the demo pipeline's Implementation | `200 application/json {"id":"C-1","name":"Ada Lovelace","tier":"gold"}` |
| The call's own row | `http://camel-example.external.internal:<port>/ops/customer.lookup`, 200, `parent_exchange_id` and `trace_id` of the client's exchange, no token header |
| Upstream protocol | `HTTP/2` |
| 20 concurrent calls | all 200; 4 connections per member, the calls multiplexed over them |

Tests: `test/alternera/external_plugins/http_call_test.exs` (6, real
JVMs): the call over HTTP/2 recorded as the child exchange without the token, a JSON answer decoded, an unknown operation `operation_failed`,
a tenant the host does not list refused with no row, the dial refusing a
port no member announced and an unknown host, and a guessed token
answered 401 by the host.

Not done in the spike:

- **Failover.** `HttpCall` does not retry on another member; a refused
  connection (never sent) could, as the frame path does.
- ~~**Bodies other than JSON in.**~~ Done the same day: a `source`
  location (as a Request step's) is sent as the call's body as it is, with
  `content_type` or its side's own Content-Type, and the inputs go in the
  `Alternera-Inputs` header, which the Camel host makes headers of the exchange
  (`examples/routes/shout.yaml` reads one and the text body). Tested with
  text, a CSV body keeping its Content-Type and bytes that are not UTF-8,
  sent and answered unchanged (`debug.body`).
- **Streaming.** Bodies are read whole (up to
  `ForwardCall.max_response_bytes/0`, 16 MiB).
- **Forward-side pipelines** with no host condition run on these calls
  too; nothing keeps them off yet.
- **Native image.** Vert.x and Netty in `build_native.sh` are untested and
  will need their own reachability metadata.
- **Connections per member.** Four for twenty concurrent calls, where one
  connection would carry 100 streams; the H2 holder's acquire, not the
  host, decides that, and it was not looked into.

## The protocol setting (2026-10-30)

A host entry names its `protocol`, which replaces `http: true`: one value
per host, because the host's server has to start in that protocol, and
every step calling the host uses it. The step editor shows the protocol and
whether calls are recorded, since that follows from the choice.

| `protocol` | Calls | Recorded as exchanges | Takes a body |
|---|---|---|---|
| `:frames` (default) | JSON frames over the port | no | no |
| `:msgpack` | MessagePack frames over the port | no | no |
| `:http1` | HTTP/1.1 on loopback | yes | yes |
| `:http2` | h2c on loopback | yes | yes |
| `:https1` | HTTP/1.1 over TLS on loopback | yes | yes |
| `:https2` | HTTP/2 over TLS on loopback | yes | yes |

The hello stays JSON in every mode: it is what tells the proxy the host
started. `:msgpack` changes only the payload of a call and its reply, and
an input or answer may then hold bytes, which JSON cannot.

A TLS member's certificate is minted by its `Host` at each start, for
`<host>.external.internal`, and handed over with its key in the
environment, as the token is. No public root vouches for it, and a tenant's
verification settings would refuse it, so `Endpoint.ssl_options/1` answers
for those names: the peer must be exactly one of the certificates of that
host's ready members. TLS on loopback protects nothing on the wire against
a process that could already read the host's environment; it is here for
installations whose policy says every call is encrypted.

Not done: a body over `:msgpack` (the frames would carry it as bytes, but
no step sends one), and `jackson-dataformat-msgpack` is untested in the
native image.

## Sources

- Erlang deprecations (OTP 29 lists `odbc` functions):
  https://www.erlang.org/doc/deprecations.html
- Erlang `Port` / `open_port` options (`{packet, N}`, `nouse_stdio`,
  `exit_status`): https://www.erlang.org/doc/apps/erts/erlang.html#open_port/2
- JInterface release notes: https://www.erlang.org/doc/apps/jinterface/notes.md
- JInterface user's guide (EPMD, transports, links, `sendRPC`):
  https://www.erlang.org/doc/apps/jinterface/jinterface_users_guide.md
- JInterface on Maven Central (1.6.1, 2016):
  https://central.sonatype.com/artifact/org.erlang.otp/jinterface
- Community upload announcement:
  https://erlang.org/pipermail/erlang-questions/2016-March/088639.html
- Camel 4.18 LTS plans: https://camel.apache.org/blog/2026/01/camel417-whatsnew/
- Camel 4.22 LTS (third-party summary):
  https://blogs.apievangelist.com/blogs/apache-camel-2026-08-11-apache-camel-4-22-what-s-new/
- Camel 4.14 (JBang on JDK 21): https://camel.apache.org/blog/2025/08/camel414-whatsnew/
- Elixir `grpc` package: https://hex.pm/packages/grpc/1.0.4
- MessagePack-RPC spec: https://github.com/msgpack-rpc/msgpack-rpc/blob/master/spec.md
- msgpack-rpc libraries and their activity: https://github.com/msgpack-rpc
- Neovim MessagePack-RPC: https://mintlify.com/neovim/neovim/rpc-api/msgpack-rpc
- Kong external plugins: https://docs.jp.konghq.com/gateway-oss/2.3.x/external-plugins
- Kong plugin server protocols (`MsgPack:1`, `ProtoBuf:1`):
  https://raw.githubusercontent.com/Kong/kong/master/kong/runloop/plugin_servers/rpc/init.lua,
  `mp_rpc.lua` and `pb_rpc.lua` beside it
- Fluent Bit forward output: https://docs.fluentbit.io/manual/data-pipeline/outputs/forward
- Telegraf external plugins: https://docs.influxdata.com/telegraf/v1/configure_plugins/external_plugins/
- Redpanda Connect `subprocess`: https://docs.redpanda.com/redpanda-connect/components/processors/subprocess
- Airbyte protocol: https://docs.airbyte.com/platform/understanding-airbyte/airbyte-protocol
- Envoy `ext_proc`: https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/ext_proc_filter
- msgpack-java releases: https://github.com/msgpack/msgpack-java/releases
- `msgpax`: https://hex.pm/packages/msgpax
- Camel `platform-http-vertx`: https://camel.apache.org/components/next/others/platform-http-vertx.html
  (server options read from the 4.22.2 sources jar on Maven Central)
- Vert.x core (h2c prior knowledge, Unix domain sockets, HTTP/2 settings):
  https://vertx.io/docs/vertx-core/java/ (defaults read from the 4.5.35
  sources jar)
