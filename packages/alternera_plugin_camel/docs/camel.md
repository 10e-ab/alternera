---
title: Camel
section: Pipeline plugins
order: 30
summary: Call a Camel route on a plugin host the proxy runs, one of the host's or one written in the step.
verified: "0.1.0"
---

A **Camel** step on the [**Pipelines**](app:/pipelines) page calls an
Apache Camel route and writes its answer where its **To** rows say. The
route runs on a Camel plugin host: a process the proxy starts and keeps
running, loaded with routes and connections the installation configures.
The step reaches outside the proxy, so the editor's preview sends nothing
until you play it.

## Hosts

Whoever runs the proxy configures the hosts: which routes each loads from
disk, which connections (data sources and the like) it holds, and whether
steps may write routes of their own for it. Every host belongs to one
tenant, named in its configuration by the tenant's slug (shown on the
tenant's Overview). Host names are the tenant's own: two tenants may each
have an `erp`, and a step's host is always its own tenant's. Pick one
under **Host**: only this tenant's hosts are offered, and a step that
names a host this tenant does not have fails `unavailable` when it runs. In a cluster a host may run on some nodes
only: a step on another node calls it there.

A host's own routes may read the tenant's global variables that its
configuration lists, as `{{NAME}}` and `{{secret.NAME}}`. The
[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) page marks
each of them with the host's name; saving one restarts the host with the
new value, and a listed variable that is not defined keeps the host from
starting until it is (see
[Variables and auth profiles](variables-and-auth-profiles.md#global-and-environment-variables)).

The label beside the host says whether its calls are **Recorded**. A host
that serves calls over HTTP has each call recorded as an exchange of its
own on the monitor; one that serves them over its port does not.

## A route on the host

With **On the host**, the step calls one of the host's routes by name:
the route whose `from` is `direct:<name>`. The list shows each route with
its description. When the host reads its route files again (**Reload**,
or **Auto reload is on** when it follows the files), the list follows.

## Routes written here

With **Written here**, the step holds its routes, in the **Routes written
here** editor, for a host whose configuration allows it; any other host
leaves the text in place and the step fails until a host that takes
written routes is chosen. The document is YAML: a list of `route:`
entries, each starting at `direct:<name>`, and at most one `beans:` entry.
The step's **Route** field names the entry route, the one the step calls;
it suggests the document's routes.

```yaml
- route:
    from:
      uri: direct:main
      steps:
        - to: "sql:select id, name, tier from customer where id = :#id?dataSource=#erp"
        - setBody:
            simple: "${body[0]}"
```

The host's rules decide what a document may use: which components (`sql`,
`log`, …), which expression languages, which of the host's connections
(as `#name` in an endpoint's options), which of the host's own routes it
may call with `to: direct:<name>`, and which kinds of connection it may
define itself.

Where the rules list a group of connections by pattern, such as
`orders_*`, a `toD` may pick one of them as the call runs, by a header,
property or variable:

```yaml
- toD: "sql:select id, name from customer where id = :#id?dataSource=#orders_${header.company}"
```

A `toD` fills each `${…}` into its address as text before the call, so
its query reads values as parameters, `:#id` (a field of the body or a
header), never as `${body[id]}`: the check refuses that, since it would
paste the value into the SQL.

The call fails, naming the part but not its value, when `company` names
no connection of the group, or when any other `${…}` in a `toD`'s address
gives a value with `?`, `&` or `#`, which would add a setting to the
address. Steps that run code (a processor, a bean call, a script)
are refused, and so is a simple expression that reads the host's
properties or environment or calls a method. A routes document holds at
most 64 KB.

### Variables and secrets

`{{NAME}}` reads the tenant's variable `NAME`, and `{{secret.NAME}}` its
secret, when the step runs; the host never reads its own properties for a
written route. A secret's value is taken out of what comes back: the
trace, an error message, the answer's headers and the host's log show the
reference instead. The answer's body is left as the route made it.

### Connections a document defines

A `beans:` entry defines connections the document's routes name as
`#name`: each a `name`, a `type` the host allows, and `properties`, each
one value, which may read `{{NAME}}` and `{{secret.NAME}}`.

```yaml
- beans:
    - name: crm
      type: com.example.pool.PooledDataSource
      properties:
        jdbcUrl: "jdbc:example://db.example.com:5000/crm"
        username: "{{CRM_USER}}"
        password: "{{secret.CRM_PASSWORD}}"
```

A database address must match one the host allows, and a pool gets no
more connections than the host's cap. Two steps that define the same
connection, with the same type and values, share one pool, so an edit to
a route opens no new one; a pool no step uses is closed after a while.

### The check

The host checks the document as you type and when the editor opens,
without running or keeping it, and marks each problem on its line. Under
the editor the status says **No problems found**, or how many errors and
warnings there are, each listed with its line. An error is what the host
refuses, and the step fails `operation_failed` with it when it runs. A
warning never stops a run: an entry route the document does not have, a
route the entry never reaches, an input the route reads that no row
sends, a row the route never reads, a query a database refuses. Saving
the pipeline runs the same check and shows its findings as warnings on
the step; the pipeline saves anyway.

### Completion

The editor completes from the host itself: the steps and their keys, the
expression languages, the components and their options, the connections
and routes the document may name, the kinds of connection it may define
and their properties, the tenant's variable and secret names after `{{`,
and the inputs the step sends. In a `sql:` query on one of the host's
databases it completes table and view names and, after a table's alias,
its columns, and a stored procedure's parameters, read from the database
when you first ask.

## Inputs

Each input row is a name and a value, and says where the route reads it:
**Field** (`${body[name]}`, in the object the route gets as its body),
**Header** (`${header.name}`) or **Property**
(`${exchangeProperty.name}`). With **Send a body** ticked, the step sends
a body from the exchange instead of the object, and a row goes as a
header unless it says property. A name that starts with `camel` or
`alternera` is refused: Camel's components read such headers as their own
settings.

The editor lists the inputs the route reads, read from its expressions
and those of the routes it calls, and offers to add the missing ones. What
a connection or a query file reads is not seen there.

## The answer

The route's body is the step's answer; **To** says where it goes. The
headers the route leaves on the exchange come back as the step's
`headers` output. A route that ends with an exception fails the step with
the exception's class, where it was thrown, and the message. A route fails
on purpose, as a Fail step does, by setting the exchange property
`AlterneraErrorType` (and optionally `AlterneraErrorMessage` and
`AlterneraErrorStatus`).

## As a trigger's source

A [source trigger](pipeline-triggers.md#source-triggers) can read
messages a Camel route consumes: its source is `camel`, and its source
settings name the host, the source and how the messages reach the proxy.

| Setting | |
|---|---|
| `host` | One of the tenant's Camel hosts. |
| `source` | The source's name: the host's route that feeds it ends at `alternera:source:<name>`. |
| `delivery` | `push` (the default): the host sends each message to the proxy as it arrives. `pull`: the trigger asks the host for messages with long polls, and the host must serve calls over HTTP (its label says **Recorded**). |

Whoever runs the proxy writes that route in the host's files. Any Camel
consumer can feed a source. RabbitMQ, through Camel's `spring-rabbitmq`
component, is settled at the broker:

```yaml
- route:
    id: orders.in
    autoStartup: false
    from:
      uri: "spring-rabbitmq:default?queues=orders&acknowledgeMode=MANUAL&asyncConsumer=true&prefetchCount={{alternera:source:prefetch}}"
      steps:
        - to: "alternera:source:orders"
```

The route runs only while a trigger consumes it, so it says
`autoStartup: false`. A RabbitMQ route must acknowledge by hand
(`acknowledgeMode=MANUAL`) and consume asynchronously
(`asyncConsumer=true`): otherwise RabbitMQ takes a message as done the
moment it arrives, and opening the source fails, naming the setting.
`{{alternera:source:prefetch}}` is how many messages RabbitMQ hands the
host at once, filled from the trigger: its **Messages at once** plus its
**Messages per poll** (or **Messages at once** again when that is blank).
The rest wait in the queue, where the queue's own depth shows them. A
route that writes its own number keeps it.

### Other consumers

Any other consumer (`file`, `kafka`, `jms`, `sql`, a timer) is settled by
how its exchange ends, which is what every Camel consumer understands:

- a 2xx run ends the exchange as done, so the consumer commits the
  message: a file is moved or deleted as its `move` says, a Kafka offset
  committed, a JMS session committed;
- a reject and a retry, each once the trigger's retry time is over, and
  a message the host gives back unanswered end the exchange failed, with the exception
  `alterneraproxy.pluginhost.SourceVerdictException` and the verdict
  (`reject`, `retry` or `given_back`) in the exchange property
  `AlterneraSourceVerdict`. The route's own error handling decides what
  the consumer does then: by default the file consumer leaves the file
  where it was and reads it again, Kafka does not commit the offset, a
  transacted JMS session rolls back. An `onException` for that class can
  send a rejected message to a dead-letter endpoint instead. Only
  `reject` is the run's last word: a `given_back` message was never
  answered (the trigger stopped, the host reloaded, its hold ran out, or
  the source held its `maxParked` already), and `retry` asks for it
  again, so send those two back to the consumer rather than aside:

```yaml
- routeConfiguration:
    id: rejects-aside
    onException:
      - onException:
          exception:
            - alterneraproxy.pluginhost.SourceVerdictException
          onWhen:
            simple: "${exchangeProperty.AlterneraSourceVerdict} == 'reject'"
          handled:
            constant: true
          steps:
            - to: "file:/data/invoices/rejected"
- route:
    id: invoices.in
    routeConfigurationId: rejects-aside
    autoStartup: false
    from:
      uri: "file:/data/invoices?move=.done"
      steps:
        - to: "alternera:source:invoices"
```

The consumer bounds how many messages wait at once, as it bounds its own
work. A consumer that runs one exchange per thread, as `file` and `timer`
do, hands the trigger one message at a time; give it more consumers or
threads (Kafka's `consumersCount`, JMS's `concurrentConsumers`) for more.
A consumer that hands its messages on without waiting (a `threads` step,
an asynchronous consumer) is held to the source's `maxParked`, 1 000 unless
`alternera:source:<name>?maxParked=` says otherwise: a message past that
is handed back failed at once, for the consumer to read again.
The message's attributes carry the component as `camel.component` and
Camel's own headers about it, such as `CamelFileName`.

### Push and pull

With `push` the host sends each message to the proxy as soon as fewer
than the trigger's **Messages at once** plus **Messages per poll** are
unanswered; the rest wait on the host. Nothing polls while the queue is
empty, and the host can serve its calls in any protocol. With `pull` each
poll waits on the host for a first message up to the trigger's **Long
poll wait**, 20 seconds at most and when it is blank, so an idle trigger's
receive calls each take that long and answer empty.

### What happens to a message

The host keeps each message it received unanswered until the pipeline's
run settles it. For RabbitMQ a 2xx acknowledges it, a failed run's retry
puts it back on the queue after the retry time (the host waits, then
RabbitMQ delivers it again at once), and a reject sends it to the queue's
dead-letter exchange, or drops it when the queue has none. Any other
consumer gets the run's verdict as its exchange's outcome, as
[Other consumers](#other-consumers) says, and what it does with a failed
one is the route's.

A message whose hold ran out goes back to the consumer, and counts as
delivered once more. When the trigger stops, or the host reloads its
routes or restarts, every message the host holds goes back unanswered
and is delivered again: a run may see a message twice, never lose one.
If the proxy itself stops, so does the host, and the same holds.

A RabbitMQ message that waits 20 minutes on the host without the trigger
taking it (the route's `alternera:source:<name>?maxParkedMs=` sets
another time; keep it under RabbitMQ's 30-minute `consumer_timeout`)
sends back everything the host holds of that source, which counts
nothing against a quorum queue's delivery limit. With `pull`, another
consumer's message that waits that long goes back alone; with `push` it
waits as long as the runs ahead of it take, since nothing it waits for
is stuck. When the trigger makes no call to the host for 5 minutes, as
one that stopped without closing the source, the host sends back
everything too. The trigger opens the source again on its next poll.

A source is one trigger's at a time. Another trigger that opens it
while it is in use fails with `source_busy`, and keeps trying.

A message whose body is UTF-8 text travels as text, so a recorded receive
reads; other bytes travel as base64. The pipeline gets the same bytes
either way.

The pipeline gets each message's body as its request body, and its
headers as the input `message`'s attributes, with what RabbitMQ says of
the delivery beside them: `rabbitmq.exchange`, `rabbitmq.routing_key`,
`rabbitmq.redelivered`, `rabbitmq.delivery_tag`, and the message's
content type, correlation id, reply-to, type, app id and priority when
it has them.

Each run is a trigger run like any source's, listed under the trigger and
in the pipeline's executions. With `pull`, the source's calls to the host
(open, receive, settle, extend, close) are recorded as the trigger's
**Record the source's calls** says
([Seeing the source's calls](pipeline-triggers.md#seeing-the-sources-calls)),
as exchanges to the host: a receive shows the messages as the host saw
them, a settle every verdict. With `push` the host and the proxy talk over
the host's own channel, which is not recorded, so that setting records
nothing. What passes between the host and RabbitMQ is not recorded. The
calls are made as the plugin, not as the trigger's proxy user, so they do
not count towards its usage plan.

## Try

**Try** calls the route once with a sample for each input row, and a
sample body when the step sends one, and shows the answer, its headers and
the trace of the steps the route ran, or the error and where it happened;
**Find in body** marks every match in the answer's body.
For a document written here it calls the entry route, and an error the
host places in the document shows its line and column.

## For agents

An agent connected over [MCP](mcp.md) has two tools for this step:
`camel_check_route`, which runs the check above on a document and answers
its problems with their lines (it takes a tenant admin's key, since it
puts the tenant's secrets into the text it is given), and
`camel_describe_host`, which lists the
tenant's hosts, says what a document written for one may use, gives a
component's options, and reads a database's tables, columns and
procedures.
