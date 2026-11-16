# Camel plugin host runtime

The Java side of a Camel plugin host, as a library
(`alterneraproxy:alternera-camel-host`): the protocol the proxy speaks
on file descriptors 3 and 4, the HTTP channel, route reloads and the routes
a step writes. Every Camel route that starts at `direct:<name>` is the
operation `<name>`. Background and the reasons for this design:
`docs/EXTERNAL_PLUGINS_RESEARCH.md`.

It is no application. A host is a Maven project of its own that depends
on this jar and lists the components, drivers and logger it wants, with
no parent pom: `../plugin_host` is one, and the place to start.

## Build

JDK 21 and Maven 3.9 (pinned in `.tool-versions` for asdf):

```bash
cd host_runtime && mvn -q install
```

This puts the jar in the local Maven repository, where a host project's
`mvn package` finds it. It depends only on what its own code needs:
`camel-main`, `camel-yaml-dsl`, `camel-direct`, `camel-bean` (the simple
language's `${body[key]}`), `camel-jackson`, `vertx-core` (the HTTP
channel) and `jackson-dataformat-msgpack`. It is built against Camel
4.22.2; a host project's own `camel-bom` import picks the version its host
runs, and other versions are untested.

## Native image metadata

The jar carries the reflection metadata GraalVM's tracing agent recorded
from the proxy's Camel host tests, in
`src/main/resources/META-INF/native-image/alterneraproxy/alternera-camel-host`,
which any host project's native build reads from the jar.
`record_native_metadata.sh` records it again: the tests run
`../plugin_host` on GraalVM's `java` under the agent
(`PLUGIN_HOST_RECORD=1`), and what they reached is merged into what is
there. Then `mvn install` again and rebuild the image. The written-route
tests run a document with every step and language a written route may
hold, and every convert type.

## The protocol

Frames on file descriptors 3 (proxy to host) and 4 (host to proxy): a 4-byte
big-endian length of what follows, a 1-byte type, an 8-byte call id, and a
JSON payload.

| Type | Code | Payload |
|---|---|---|
| hello | 1 | proxy: `{"v":1}`; host: `{"v":1,"host":"camel","ops":[{"name","description","route","inputs","inputs_from"}]}` |
| call | 2 | `{"op","input","deadline_ms"}` |
| reply | 3 | `{"ok":true,"values":{"body":…,"headers","trace","trace_omitted"}}` or `{"ok":false,"error":{"type","message","status","on_purpose","exception","at","trace","trace_omitted"}}` (only `type` and `message` needed) |
| cancel | 4 | none |
| ping / pong | 5 / 6 | none |
| reload | 7 | proxy to host, none: read the routes again |
| catalogue | 8 | host to proxy, of the reload's id (0 after a watched change): `{"ops":[…]}` or `{"error":{"type","message"}}` |
| define | 9 | proxy to host: `{"definition","tenant","text","values"}`, a written document; answered with a reply |
| check | 10 | proxy to host: `{"tenant","text","values","entry"}`, check a written document without defining it; answered with a reply of `{"routes","inputs","diagnostics"}` |

Rules every host follows:

- Exit at end of file on fd 3: the proxy, or the BEAM, is gone.
- Write only frames to fd 4. Stdout and stderr are free for logs; the proxy
  sends both to the host's log file.
- Answer a ping from the reader, at once.
- Answer calls in any order; drop the answer of a cancelled call.
- A host that does not reload in place ignores a `reload` frame; the proxy
  only sends one to a kind that does (Camel).

An operation's catalogue entry may list its `inputs`, each
`{"name","as","required","description"}` (`as` is `field`, `header` or
`property`; only `name` is needed), which the step editor lists and adds as
rows. This host reads each route's from its expressions (`RouteInputs`) and
adds `"inputs_from":"expressions"`; its debug operations declare theirs.

## Arguments

`--routes <pattern>` (repeatable, a Camel routes include pattern such as
`file:/etc/alternera/routes/*.yaml`), `--properties <location>` (Camel properties,
for `{{…}}` placeholders), `--max-frame <bytes>`, `--debug-ops` (the
`debug.*` operations the Elixir tests use to make the host misbehave),
`--watch` (reload the routes when the files of the `file:` patterns
change; a host entry's `reload: :watch`), `--written-routes <json>` (take
routes the proxy writes in a step, under these rules; a host entry's
`written_routes`).

## Written routes

A host started with `--written-routes` also runs routes a step holds
("written here" in the step editor), which the proxy sends in `define`
frames and calls by the document's hash. The rules say what such a
document may use:

```elixir
written_routes: %{
  components: ["sql", "sql-stored", "log"], # direct is always allowed
  beans: ["erp"],                           # disk beans a route may name (#erp)
  calls: ["customer.lookup"],               # disk routes it may call (to: direct:…)
  languages: ["simple", "constant", "jsonpath"], # default: simple, constant,
                                            # header, exchangeProperty, variable, jsonpath
  max_definitions: 200,                     # per member, least recently used go first
  max_bytes: 65536
}
```

Anything else is refused: beans, other steps than the plain EIPs, code
languages, `${properties:…}`, `${env:…}`, method calls in simple, and
`{{…}}` placeholders, which would read this host's own properties, and an
endpoint whose component would fill an option it leaves out with a bean
the rules do not list (camel-sql autowires the host's one data source:
name it, `dataSource=#erp`). A
written route runs with the credentials of what it calls: with `sql` and
`erp` it runs any statement the `erp` login allows. The full list is in
the Camel plugin's internals chapter.

A native image takes written routes too, within what it holds: the
components it was built with, and for `bean_types` only the types it has
reflection metadata for: `plugin_host`'s `native-image` directory
registers `HikariDataSource` with every setter; a host project adds its
own types to its own. The host
names any other at start, and a step that defines one is refused ("this
native image has no metadata for the type"); record it (above) or run the
host on a JVM. Method calls in simple are refused on every host, so nothing a
written route may hold calls a method by name.

## Reloading routes

A `reload` frame, or with `--watch` a change to a route file, reads the
route files again and replaces the routes without a new process. Every file
is parsed first, so one that does not parse leaves the routes as they
were; a new route that fails to start puts the old ones back. The proxy's
step editor has a Reload button for a host whose entry says `reload: true`
or `reload: :watch`.

## Protocols

`ALTERNERA_HOST_PROTOCOL` says how calls arrive:

| Value | Calls |
|---|---|
| unset, `frames` | JSON payloads in frames on the channel |
| `msgpack` | MessagePack payloads in frames on the channel; the hello stays JSON |
| `http1` | HTTP/1.1 on a loopback port |
| `http2` | HTTP/1.1 and h2c on a loopback port |
| `https1` | HTTP/1.1 over TLS, ALPN `http/1.1` |
| `https2` | HTTP/2 over TLS, ALPN `h2` |

Over HTTP a call is `POST /ops/<operation>` on a port the host picks, each
request carrying `Alternera-Host-Token` with the token in
`ALTERNERA_HOST_TOKEN`, and the hello names the port. Over TLS the
certificate and its key are PEM in `ALTERNERA_HOST_CERT` and
`ALTERNERA_HOST_KEY`, minted by the proxy for this start.

## Message sources

A route that ends at `alternera:source:<name>` feeds a consume schedule's
source (`Sources`, `SourceComponent`): its producer parks each exchange,
uncompleted and unsettled at the broker, and the proxy pulls them over the
HTTP channel with `POST /sources/<name>/open|receive|settle|extend|close`,
JSON both ways (`HttpChannel`). The hello and a reload's catalogue name the
sources (`"sources"`). A source needs an HTTP protocol.

```yaml
- route:
    id: orders.in
    autoStartup: false
    from:
      uri: "spring-rabbitmq:default?queues=orders&acknowledgeMode=MANUAL&asyncConsumer=true&prefetchCount={{alternera:source:prefetch}}"
      steps:
        - to: "alternera:source:orders"
```

The route starts at `open` and stops at `close`; one that starts on its
own is stopped when the host starts. An open re-adds the route so that
`{{alternera:source:prefetch}}` resolves to the schedule's number (Camel
resolves a consumer URI's placeholders once, when it builds the route).
Closing, reloading and stopping first complete every parked exchange
without settling it, then stop the route: the closed channel gives the
deliveries back to the broker at once, where stopping with them parked
would wait Camel's shutdown timeout.

A received delivery is requeued when its hold lapses (`extend` lengthens
it). A `retry` waits its delay, then requeues. A settle of a delivery
whose channel closed answers `gone`. Nothing never received is requeued
one by one (each requeue counts towards a quorum queue's delivery
limit): a session closes instead, giving everything back through its
channel, when a delivery waited past `maxParkedMs` (an endpoint option,
default 1200000, under RabbitMQ's 30-minute `consumer_timeout`) or when
the proxy made no call on it for 5 minutes past its last hold.
`maxParked` (default 1000) is the largest prefetch the route may take.
An open names its owner, the schedule; another owner's open is refused
`source_busy` while the session is in use. A message's body is `body`
when it is UTF-8 text, else `body_base64`.

Each component means something else by failing an exchange, so a source
supports a component only through a `SourceKind`. `RabbitMqSource`
(`spring-rabbitmq`) acks, nacks and requeues on the delivery's own
channel, and refuses a route without `acknowledgeMode=MANUAL`,
`asyncConsumer=true` and a `prefetchCount`. It compiles against
`amqp-client` with `provided` scope: a host project brings it with
`camel-spring-rabbitmq`. A native image needs RabbitMQ's metadata
recorded first (not done yet).
