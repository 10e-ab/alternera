# Camel plugin host (spike)

A JVM the proxy starts through a port (`AlterneraProxy.PluginHosts.Host`)
and calls operations on. Every Camel route that starts at `direct:<name>` is
the operation `<name>`. Background and the reasons for this design:
`docs/EXTERNAL_PLUGINS_RESEARCH.md`.

## Build

JDK 21 and Maven 3.9 (pinned in `.tool-versions` for asdf):

```bash
cd plugin_host && mvn -q package
```

This writes `target/plugin-host.jar` and its dependencies to `target/lib/`.
`AlterneraProxy.Plugins.Camel.HostSpec.spec/1` builds the command line.

### Native image (optional)

With GraalVM CE 25 (`asdf install java graalvm-community-25.0.4.1.1`, the
version in `.graalvm-version`, or `GRAALVM_HOME`), after `mvn package`:

```bash
plugin_host/build_native.sh
```

This writes `target/plugin-host`; `HostSpec.spec(native: true)` runs it.
`PLUGIN_HOST_NATIVE=1` runs the proxy's Camel host tests against it
(`test/alternera_proxy/plugins/camel_*_test.exs`,
`test/alternera_proxy/plugin_hosts/`); the database ones need H2 in the
image, `build_native.sh --with-test-lib` after `mvn package -Ph2`, an image
for the tests only (they skip without it).

The metadata in `src/main/native-image` was recorded by GraalVM's tracing
agent. `record_native_metadata.sh` records it again from those tests, each
host on GraalVM's `java` under the agent (`PLUGIN_HOST_RECORD=1`), and
merges what they reached into what is there; then rebuild. The written-route
tests run a document with every step and language a written route may
hold, and every convert type. To record more (a new
driver, a bean type of your own), run the host on GraalVM's `java` with
`-agentlib:native-image-agent=config-merge-dir=src/main/native-image`
through the new paths, then rebuild. Trade-offs and measurements:
`docs/EXTERNAL_PLUGINS_RESEARCH.md`, "Start-up".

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
reflection metadata for: `src/main/native-image-kept` registers
`HikariDataSource` with every setter; add your own type there. The host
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

## Components

Built in: `direct`, `bean`, `sql`, `jackson`, `http`, `file`, `ftp`
(SFTP and FTPS too), `jsonpath`, `log` and `xslt`, and the SQL Server
driver. For more, without editing `pom.xml`:

- A JVM host: fetch them into a directory and put it on the host's
  classpath (the host entry's `classpath`), then restart the host:

  ```bash
  plugin_host/add_components.sh /etc/alternera/camel-extra kafka jms \
    org.apache.activemq:artemis-jakarta-client:2.42.0
  ```

  ```elixir
  %{name: "erp", routes: [...], classpath: ["/etc/alternera/camel-extra/*"]}
  ```

  A bare name is a Camel component at the host's Camel version; anything
  else is `groupId:artifactId:version`. Jars the host already has are
  left out.

- A native image cannot load a jar later: build it with the profiles it
  needs, `mvn package -Pkafka,jms` (`jms` brings an ActiveMQ Artemis
  client), then `build_native.sh`. A component's own library may need
  reflection metadata the build does not have; record it with the tracing
  agent (above).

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

## Examples

- `examples/routes/greet.yaml`: the smallest operation.
- `examples/routes/find.yaml`: a route that fails on purpose (`not_found`,
  404) through the host's error properties, `AlterneraErrorType`,
  `AlterneraErrorMessage` and `AlterneraErrorStatus`.
- `examples/routes/number.yaml`: a route that can throw, failing at the
  step that threw, with its trace.
- `examples/sqlserver/local.yaml`: SQL Server in Docker with a SQL login
  (`examples/sqlserver/run_local.sh` starts it with a demo table).
- `examples/sqlserver/entra.yaml`: Azure SQL with an Entra ID service
  principal (`authentication=ActiveDirectoryServicePrincipal`).
