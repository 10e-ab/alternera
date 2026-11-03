# A Set plugin

Design note, 2026-11-02. Status: built. Read against the code
at ea95b111c.

## The problem

Transform does two jobs. It edits text and JSON (`replace`, `regex_replace`,
`json_remove`, `json_rename` and so on), and since it gained `source` and
`target` it also moves a value from one place to another: with no actions it is
a copy.

Setting a value also has a different form in each plugin:

| Where | Form | Limit |
|---|---|---|
| Transform | `json_set` action | A hard-coded value, into one JSON field of a body |
| Transform | `source` and `target` | One value per step |
| Rewrite | `headers` with `set` | Headers only, written as a map |
| Map | A field with `from` or `value` | Rebuilds the JSON body |
| Store | `from` or `value` | The tenant's store only |

To set three values today, a user adds three Transform steps, or mixes Transform
and Rewrite, and has to know which plugin reaches which place.

## The proposal

A new core plugin, `set`, in `lib/alternera_proxy/plugins/set.ex` with its editor
at `lib/alternera_proxy/plugins/set/editor.ex`. One step holds a list of rows, and
each row writes one place:

```elixir
%{"direction" => "request",
  "values" => [
    %{"to" => %{"in" => "request_body", "path" => "user.id"},
      "from" => %{"in" => "request_headers", "name" => "X-User-Id"},
      "default" => "anonymous"},
    %{"to" => %{"in" => "request_headers", "name" => "X-Env"},
      "value" => "staging"},
    %{"to" => %{"in" => "vars", "name" => "limits"},
      "value" => %{"per_minute" => 60}}
  ]}
```

- `to` is a `Plugin.Location`, checked with `Location.allowed/3`, so a step can
  write only what its section allows.
- `from` is a `Plugin.Location` too. `value` is the other choice, and a row has
  exactly one of them.
- `value` works as it does in Store: text is a template (`Plugin.Template`, so
  `${var.x}`, `${steps.a.body}`, `{{NAME}}`), and any other JSON is written as it
  is. `null` is refused, because `Location.write/3` treats `nil` as no value.
- `default` is optional, is only for a `from` row, and takes the same forms as
  `value`.

Set changes values and does no editing: anything that alters a value's text or
shape stays in Transform or Script.

## How it runs

### Phases

A step runs in one phase, and that decides what it can write.

| Step | Phase |
|---|---|
| No row reads or writes the direction's own body | Head phase (`[direction]`) |
| Any row does | Body phase of its side (`[own_body]`) |
| No rows | No phase |

This is Transform's rule, applied to all rows. The runner already carries a body
step's header writes to the wire (`Proxy.Streaming.ExchangeHeads`,
`test/alternera_proxy/plugins/transform_source_target_test.exs`).

Two places cannot be written from a body phase, because the first line of the
message has already been settled (`Runner.write_one/5`): the query, on a request
step, and the response status, on a response step. On a Set step this would be
easy to hit, since one row into the body moves the whole step into the body
phase. `init/1` must refuse that mix at save and name the row. Otherwise it
surfaces at run time as `write_refused`.

### Callbacks

These follow Transform, with the check widened from one source to all rows:

- `exchange?/1` is true, so the step gets `:view`.
- `neutral?/1`: every `to` is a variable and the step is in the head phase.
- `follows?/1`: `neutral?/1` holds and a row reads a step output. Unlike
  Transform, this has to look at the text of `value` and `default` as well, since
  `${steps.a.body}` is a read of a step output.
- `keeps_request_body?/1`: a response step with a `from` on the request body.
- `streams?/1`: `{:holds, …}`. A Set step does not stream.
- `outputs/0`: none, and so no To list. The rows are the targets. `Plugin.Targets`
  is not used, because its rows name outputs.
- `direction` goes through `Location.direction/1` and `Location.own_body/1`, so an
  `answer` step on an Implementation of own steps works. `Plugins.Transform` has
  its own `own_body/1` that takes only `:request` and `:response`.

### Rows run in order

The list is a sequence: a row sees what earlier rows wrote, so this works:

```elixir
[%{"to" => %{"in" => "vars", "name" => "id"}, "value" => "${input.id}"},
 %{"to" => %{"in" => "request_headers", "name" => "X-Id"}, "value" => "${var.id}"}]
```

The runner does not give that for free. A step reads `context.view` as the step
began, and the runner applies `writes` after the phase returns. So the step keeps
its own copy of the view, applying each row to it with `Location.write/3`, and
returns all the writes for the runner to apply.

The view handed to a step has no `:limits` (`Runner.with_limits/2` adds them only
when writing), so the step's copy would hold variables to the 64 KiB floor. The
copy sets a limit no value reaches, and the runner's own write holds the variable
to the tenant's `body_inspect_max_bytes`. A write the copy refuses ends the rows,
and the runner then refuses the same write, which fails the step. No runner change
is needed.

Two rows may name the same place; the later one wins. Unlike `Plugin.Targets`,
this also allows `a` and then `a.b`.

### When a row has nothing to read

| Case | Result |
|---|---|
| `from` is missing, row has `default` | The default is written |
| `from` is missing, no `default` | The row is skipped and named in the summary's `skipped` |
| `from` cannot be read (for example, the body is not JSON) | As missing, with the reason in `skipped` |
| Every row is skipped | The step returns `{:skip, reason}` |
| A write fails | The step fails and nothing it wrote stays (`Plugin`, "The exchange") |
| A template names something unresolved | The step fails (`Plugin.UnresolvedVariableError`), as in Transform |

Transform skips the whole step on a missing source. Set skips only the row,
because rows are independent values and a missing optional header should not
cost the others.

### Secrets

Set follows Transform, not Store: `templates/1` returns `{value, :secret}` for
each `value` and `default`, on both sides. A reference that reaches a client goes
out as `{{secret.NAME}}`, and `Pipelines.WireSecrets` resolves it only toward an
upstream. Store refuses secrets because it keeps values, which Set does not.

`Pipelines.SecretParts.writes/3` has a clause per plugin, and an unknown id falls
back to "the direction's parts and the variables". Set needs a clause built from
its rows' `to`, so that the check is exact.

## What happens to the other plugins

Stored steps never change. Releases and pipeline tests are frozen, so rewriting
stored settings is out, and there is no data migration.

**Transform.** It stays as it is at run time: `source`, `target` and `json_set`
keep working for every stored step, with no removal date.

In the editor, a new Transform step is a list of edits on its body:

- `json_set` leaves the **Add action...** picker.
- **From** and **To** are drawn only on a step that already has a `source` or
  `target`.
- A stored `json_set` row still shows and still edits.

This takes away one thing: running `regex_replace` over a header or variable
from a new step. Script still does that. The user decided this on 2026-11-02.

**Rewrite.** No change. Its `headers` `set` overlaps with Set, but it sits beside
`add`, `remove` and `modify`, and path, host and URL rewrites are its real job.

**Map and Store.** No change. Map builds a new shape and Store is a separate
place.

## The editor

Copied from what exists rather than designed new:

- Rows, adding, removing and moving up and down come from `Plugins.Map.Editor`,
  which also has the row mode select.
- **To** and **From** are `LocationPicker.picker` from
  `packages/alternera_plugin_editor`, as in Validate, Script, Store and Return.
  The picker already limits a location to the step's side.
- **Text (a template)** and **JSON**, with the parse error under the field, come
  from `store_editor.ex`.

Each row reads as `To [location]`, then `From | Text | JSON`, then the location or
value, then an optional **If missing** default. A body or a long JSON value needs
a textarea, so a row is two lines, not a table row.

The step's card says what it does with `describe/1`: one row reads
`Set X-Env to "staging"`, and more read `Set 3 values`.

A UI change is validated in the browser, and every layout has to work: canvas,
Parallel and Text. Text needs `settings_schema/0` to hold the rows.

## What changes

| Area | Change |
|---|---|
| `lib/alternera_proxy/plugins/set.ex` | The plugin, using only SDK modules (`Location`, `Template`, `JsonPath`) |
| `lib/alternera_proxy/plugins/set/editor.ex` | The editor, on `Plugin.Provisional.Editing` as Validate is |
| `assets/css/app.css` | Nothing: the `@source` already covers `plugins/*/editor.ex` |
| `Pipelines.PluginRegistry` | Register the plugin |
| `Pipelines.SecretParts` | `writes/3` clause and its test |
| `Mcp.PipelineGuide` | A `set` entry, and the `transform` entry points to it for a copy |
| `transform_editor.ex`, `Plugins.Transform.Body` | Picker and From/To visibility |
| `UserDocs.Coverage` | `set` in `plugins_without_page/0`, as the other step plugins are |
| `docs/user/pipelines.md` | A Set section; "The Rewrite and Transform plugins" and "From and To" updated; `verified:` bumped |
| `docs/internals/` | The chapter that covers plugin phases and writes |

## Tests

- Unit: one test per row of the tables above, and `init/1` refusing a body row
  with a query or status row.
- Rows in order, including a variable larger than the 64 KiB floor.
- Both codecs, H1 and H2: a head write and a body write from one step reach the
  wire.
- Secrets: a `{{secret.NAME}}` value goes to the upstream resolved, and to a
  client as written.
- An `answer` step.
- A stored Transform with `source`, `target` and `json_set` runs unchanged, and
  its editor still shows them.
- `test/suite/` guards by hand, since `mix test.changed` skips them.

## Order of work

1. Plugin, `SecretParts`, unit tests. Usable from Text and MCP.
2. Editor, checked in the browser in every layout.
3. Trim the Transform editor.
4. Docs, MCP guide, system tests through the Observatory.

One branch and one PR.

## Masking

A variable holding a header is masked as that header, but only if the step's
summary marks it (`header_vars`, `Pipelines.StepVars`). So a Set row from a header
to a variable, a context name or an outer pipeline parameter marks it
(`Location.mark_key/1`, each kind under a key of its own), and refuses a path inside a variable, as a To row does
(`Plugin.Targets`). A Transform copying a header marks its target the same way,
and its `body` output too (`header_outputs`). It may write a path inside the
variable, for stored steps' sake, and then the mark covers the whole variable;
all the headers are redacted key by key at any depth.

A value copied on from a marked one (a Set row from that variable, a
`${steps.t.body}`) is not marked: the mark follows what a step wrote from a
header, not where the value goes next.

## A body that is not held

A Set step with a row on its own body is a body step like a Transform, so the
pipeline's Over the limit setting decides what happens when the proxy cannot hold
the body: Refuse, the default, fails the step and Bypass passes the body through
without it. The whole step goes with it, head rows included, so a head row that
must always run belongs in its own step.

## Decisions

The user decided on 2026-11-02: new Transform steps have no From or To, the plugin
is `Set`, and its list is `values`.
