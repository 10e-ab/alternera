A camel step calls an Apache Camel route on a plugin host: "host" names
the host, "route" the route, the one whose from is direct:<route>. The
route's body is the answer, written where "targets" say; "inputs" rows
({name, value, as}) go to the route as a field of the object it gets as
its body (as "field", ${body[name]}), a header ("header", ${header.name})
or an exchange property ("property", ${exchangeProperty.name}).

A step may hold its routes instead ("written here") when the host allows
it: "definition" is a YAML list of route: entries, each from direct:<name>,
and at most one beans: entry; "route" names the entry route. Only the
steps, components, languages and #beans the host lists are allowed: no
processor, bean call or script, and simple may read the body, headers,
properties and variables but call no method. {{NAME}} and {{secret.NAME}}
read the tenant's variables and secrets.

Before saving a written route, call camel_describe_host (no host: the
tenant's hosts; host: what a route may use; bean: a database's tables;
table: its columns) and camel_check_route with the document, the entry
and the input rows: fix every error it lists on its line. A save shows
the same check as warnings.
