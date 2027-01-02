---
title: Script
section: Pipeline plugins
order: 20
summary: Run a Lua script on the request or response body.
verified: "0.9.0"
---

A **Script** step runs a Lua script that reads the exchange and writes
one place of it. It is for what Transform's actions cannot express:
renaming and projecting fields, conditions, computed values, filtering,
values built from several headers, and edits to a body that is not JSON
(XML, text, a form, CSV). Add one to a pipeline from
[**Pipelines**](app:/pipelines).

```yaml
- plugin: script
  configuration:
    language: lua
    source: return string.upper(res.body)
```

`language` is `lua`, the only language today. The source is a Lua 5.3
chunk of at most 64 KiB. It is parsed when you save: a syntax error
refuses the step with its line (`line 3: syntax error before: '='`),
and the editor shows the same message under the source while you type. `goto`
and `::labels::` are not supported and are refused the same way.

A Script step has a **mode**, chosen at the top of its configuration:

- **Full body**: the whole body is read first, up to the tenant's limit,
  and the script runs once on `res.body` (`req.body` on the request).
  A script that only maps the records of its own JSON array, as the
  starter writes it, runs per record instead on a large body, with the
  same result
  ([Full body scripts that map records](#full-body-scripts-that-map-records)).
- **Stream**: the body is never held whole. The script defines
  `each(item)`, called for every element of a JSON array as it arrives
  ([a script per record](#a-script-per-record)), and may define `head`
  and `tail` for the keys around the array.

A note under the choice says which of the two holds the body, and the
step's header says **streams** or **holds the body**. A script that
reads and writes no body (it reads headers or variables and writes
variables, headers or the status) runs on the head, before the body
arrives, and holds nothing in either mode; its header says **runs on
the head**. A Stream script never has its whole body and writes only
the body it streams: one that reads `res.body` (`req.body` on the
request), uses `res` in a way the proxy cannot follow, or writes
anywhere but its body is refused with a message saying so, and its
**Returned value** and **Named values** are grayed out, the returned
value on the step's own body. A Stream step still
holds the body when another step on the same side needs it whole; the
header then says so, with the reason. The source must fit the mode: a
Stream script without `each`, or a Full body one with it, is refused.
Switching the mode keeps a source that fits the new one; otherwise the
source is replaced by a generated one for the mode (as **Generate from**
with **step input** does), and the switch asks first when the script is
your own. A new step starts in Full body. In the text the mode is
`mode: stream` or `mode: full_body`; a step saved without one is Stream
when its source defines `each`, Full body otherwise.

**Help** above the controls, closed until you open it (your browser
remembers), summarises what a script reads and returns. The source is
edited in a code editor with line numbers and Lua colouring; the line a
syntax error names is marked. **Ctrl-Space** lists completions: `req`,
`res`, `vars` and the helpers below; the members of `req`, `res`,
`json`, `xml`, `time`, `os`, `random`, `string`, `table`, `math` and
`utf8` after their dot; a few snippets (`pairs` and `ipairs` loops, `if`,
`function`); and, when the pipeline has an exchange to
[preview](pipelines.md#previewing-against-the-recorded-exchange)
against, the field names of that exchange's JSON body on the step's
side after `input.` (key names only, as recorded, before any step). On
a `stream { … }` line and in `json.encode(v, { … })` it lists the keys
not yet written, then their values: `none`, `objects`, `arrays` and
`all` inside `omit_nulls = "`, `true` and `false` after `omit_empty = `,
and inside `from = "` the paths of the arrays in that JSON body
(`$.rows`). The list also opens by itself after such a dot and at those
keys and values. Resting the pointer on a helper, a member such as
`json.encode`, a Stream hook (`each`, `head`, `tail`) or an option key
shows its signature and what it does. **Enter** or **Tab** takes the
highlighted completion; otherwise **Tab** indents, and **Esc** then
**Tab** moves the focus out of the editor.

**Format**, above the source, lays the script out in one style: two
spaces of indent, a space around operators, one statement per line, a
long call broken over lines. An `obj(...)` keeps each key and its value
on one line. Undo takes it back. A source that is not valid Lua is left
as it is, and a line under it says so; another says when the formatter
itself could not run. The formatter is loaded the first time you press
it.

**Find in script**, above the source, marks every match of what you type
(any case): **Enter** and **Shift**+**Enter** step through them, **Esc**
clears it, and **Ctrl**+**F** (**⌘F** on a Mac) in the editor goes to it
with the selected text.

## What a script reads

A step runs on the side of its section, as a Transform step does: on
the request (Before, or an Implementation of own steps), where it reads
the request and the variables, or on the response (After), where it
reads the response too. A script gets these globals:

| Global | What it holds |
|--------|---------------|
| `req` | The request: `req.headers` (values by name, names in lower case; a header sent twice as its values joined with `, `), `req.query` (parameters by name, joined the same way), `req.body` and `req.content_type`; and what a template reads of it: `req.path` (`${path}`, without the query), `req.method` (`${method}`), `req.request_id` (`${request_id}`), `req.timestamp` (`${timestamp}`, Unix seconds, a number), `req.client_ip` (`${client_ip}`), `req.client_cert` (a reverse site's verified [client certificate](reverse-proxy.md#client-certificates), `${client_cert.<field>}`; nil without one), `req.client` (the [signed-in client](reverse-proxy.md#asking-callers-to-sign-in), `${client.<field>}`: a table of `id`, `name`, `method`, `subject`, `issuer`, `key` (one name per client, `${client.ref}`), and `groups` and `scopes` as lists, each left out when it has none; nil for an anonymous client), `req.path_params` (the values of the pipeline's [path template](pipelines.md#path-templates) by name, `${path.<name>}`; an empty table without one), `req.allowed_methods` (a list, `${allowed_methods}`: see [Answering 405](pipelines.md#answering-405-when-the-path-takes-another-method)) and `req.json` (the body as JSON tables, see [The body as tables](#the-body-as-tables-reqjson-and-resjson)). On a response step, the request as it was forwarded |
| `res` | On a response step, the response: `res.headers`, `res.body`, `res.json` and `res.content_type`. `nil` on a request step |
| `vars` | This pipeline's [variables](pipelines.md#sources-targets-and-variables), by name |
| `context` | The [context](pipelines.md#context) the pipelines around this one (and this one) wrote, by name; a copy |
| `steps` | The [outputs](pipelines.md#step-outputs) of the earlier steps of the pipeline, read only: `steps["item"].body` (a table when the body is JSON), `.status`, `.headers["etag"]`, `.outputs.ids`; `steps.ghost` is `nil` for a step that did not run, and writing to `steps` stops the script |
| `input` | In a called pipeline, the inputs the caller passed (`input.item_number`, `nil` when not passed); empty outside a call. See [Calling another pipeline](#calling-another-pipeline-from-a-script) |
| `tenant.var("NAME")`, `tenant.secret("NAME")` | The tenant's [variables](pipelines.md#tenant-variables-and-secrets): a plain one's value, and a secret one's reference text `{{secret.NAME}}`, which the proxy resolves where it sends a request; a name it does not define, or one of the other kind, stops the script and fails the step with `unresolved_variable` |
| `store` | The tenant's [pipeline stores](caching-and-store.md#lua-store-functions): `store.get`, `store.put`, `store.update`, `store.delete` and `store.list`, with the Store step's semantics. A failure the script cannot handle fails the step with the store's error type (`store_value_too_large`, `store_invalid_value`, …), which a try catches by name |
| `resources` | `resources.get("<package>.<resource>", key)` reads the tenant's record of a [resource](resources.md#in-pipelines) by its lookup key, as a table, or `nil` when no record has the key. `resources.run("<package>.<resource>", action, input)` runs one of the actions the resource opens to its REST API (a conversion, say) with a table of inputs and returns its answer as a table; in a preview an action that stores records does not run and returns `nil`. Any other failure (an unknown resource, one without a lookup key, an action it does not open, input it refuses, a read that failed) fails the step with `resource_error`, which a try catches by name. A resource or action name is 1 to 128 letters, digits, `_`, `.` or `-`; after 10 failed calls in one run, every further `resources` call of that run fails the same way |

A body is a Lua string: its bytes as they are, whatever the content
type. It is the one the proxy holds for body steps: decompressed when it
came compressed, and within the tenant's `body_inspect_max_bytes`. The
proxy never decodes it for the script; a script that works on JSON
decodes it itself. `content_type` is the `Content-Type` header, such as
`text/csv; charset=utf-8`, or `nil` without one; after an earlier body
step that set one, that one. Changing any of these tables changes
nothing: what the script returns is what is written.

`req.path` and the other request facts are the values the same templates
give at the same step: `req.path` is the path after an earlier Rewrite
of it, not the path the client sent, as `${path}` in a later step is.
`req.timestamp` is the time the script starts. Reading them holds no
body, in a Stream script too, so a script that only needs the path does
not have to stamp it into a header with a Rewrite first.

Which bodies a step holds is worked out from its text when it is saved,
not by running it. A step holds its section's body when its text names
`req.body` or `req.json` (on the request) or `res.body` or `res.json`
(on the response), or when it writes that body; otherwise it runs before the body is read and holds
none, so a request script that sets a header from `req.headers` does
not hold or delay the request. A response script that names `req.body`
or `req.json` has the request body kept until the response. When the text uses `req`
or `res` in a way that cannot be followed (`local r = req`, `req[name]`)
the step holds every body its section allows. A `local`, a function
parameter or a loop variable you name `req` or `res` is your own
variable, not the exchange's: `local res = err.response` and then
`res.body` in an On error script reads the failed call's response and
holds no body. Under the code, **Reads** says what the step reads:
`req.headers, res.body`, or "anything" for one that cannot be followed.
The step outputs it names (`steps.langs.body`, `steps["langs"].status`)
are read the same way, so only those are kept; `steps[name]` with a
computed name keeps every step's outputs, and holds no body. `req.body`
is `nil` when the body is not held.

## What a script writes

**Returned value** is where the result goes, picked in its **Goes to**:
the side's whole body unless you pick another
[location](pipelines.md#sources-targets-and-variables), stored as
`target`; among the Implementation's
[own steps](pipelines.md#an-implementation-of-its-own) the response
body, so what the script returns is the response, with its second value
(or the type `json.encode` gives) as its `Content-Type`. A step with no
`target` and no `targets` shows that default under **Returned value**.
What the chunk returns is written there:

| Returned | Result |
|----------|--------|
| a string | written as it is, byte for byte, to a body, a header or a query parameter; to a variable as a JSON string |
| a table, a number, a boolean | to a variable, as the JSON value; a number to **Response status**; to anything else the step fails (`script must return a string (use json.encode(...) for JSON) or nil; got a table`) |
| `res.json` (`req.json` on a request step), to the side's whole body | the body with only what the script changed in the table written: see [The body as tables](#the-body-as-tables-reqjson-and-resjson) |
| a value and a second string | the value as above; for a body target the second is the message's new `Content-Type`, for any other target it is ignored, so a script written for a body can be pointed at a variable as it is |
| nothing, or `nil` | the target as it was; the values set in `outputs` are still written and kept |

A script can also hand facts to the steps after it without touching the
message: **named values**, set in the global table `outputs`. The steps
after it read them as
[step outputs](pipelines.md#step-outputs), `steps.<id>.outputs.<name>`,
with nothing to set up; in a picker they are the step's **Named value**,
whose name field suggests the names the script sets, or the ones it
[declares](#declaring-named-values). Under **Named values** the editor lists the
names the script sets; **Copy a value to a variable**, declared or not,
also writes one to a variable (or an outer pipeline parameter,
context, or on the response side the status), for something that needs a
`${var.…}`. A new row starts empty: its **Copy** field suggests the
names (left empty it copies them all as one object), and the variable's
name is yours to pick. A name the script neither declares nor sets as
`outputs.<name> =` is flagged under its row and warned about on save: it
would copy nothing:

```
local order = json.decode(res.body)
outputs.order_id = order.id
outputs.priority = order.total > 1000
return res.body
```

```yaml
targets:
  - output: body
    to:
      in: response_body
  - output: outputs
    key: order_id
    to:
      in: vars
      name: order_id
  - output: outputs
    key: priority
    to:
      in: vars
      name: priority
```

The returned value goes to one place at most, stored as the `body` row;
each copy of a named value is an `outputs` row naming it by its key. The
editor suggests the names the script sets with `outputs.<name> =`; a
name set another way (`outputs["order-id"]`) can still be typed. A row
without a name copies the whole table as one object. A value is
converted as a returned value written to a variable is: any JSON value,
a table becoming an object or an array; a function or another value JSON
cannot hold fails the step. A name the script did not set writes
nothing, and a script that set nothing in `outputs` writes none of its
copies, a whole-table one included. Two rows may not write the same
place: the editor says so as you pick it, and the save refuses it. A
refusal about one row shows at that row, its fields outlined in red.

### Declaring named values

A script's named values can be declared: a list of the names it sets,
each with a type (text, number, boolean or json) and a description,
stored as `outputs`. The declaration is what the proxy lists and
renames, never what the script may set: at run time a script still sets
whatever it assigns.

Under **Named values**, **Declare these** puts the names the script
sets in the list; **Declare a named value** adds an empty entry and the
trash button removes one. With a list, the steps after this one are
offered its names, in a picker of a
[step output](pipelines.md#step-outputs) and in a **Copy** row, and the
flow shows them on the step's box. Removing the last entry declares
nothing again, and the names are the ones the script sets.

```yaml
outputs:
  - name: order_id
    type: number
    description: The new order's id
  - name: priority
    type: boolean
```

A name is a letter or `_` first, then letters, digits and `_` (at most
64), not a Lua keyword, and each is declared once; a step declares at
most 32. Where the list and the script disagree, the editor says so and
the save goes through with a warning: a name the script sets that the
list lacks (**Fill from the script** adds it), and a declared name the
script sets nowhere. A step that sets names without declaring any is
saved with one warning that suggests declaring them.

Renaming an entry in the list renames the value: the script's own
`outputs.<name>`, its **Copy** rows and every step of the pipeline that
reads it follow
([step outputs](pipelines.md#step-outputs)). Renaming it in the script
alone moves nothing; the editor then sees one name set and another
declared, and offers **Rename** *declared* **to** *set*, which renames
the declaration and the readers.

**Don't write it** under **Returned value** throws the returned value
away, so a step that does not read the body itself holds none for it and
runs on the head; with no copies either it is stored as `targets: []`,
and the step writes nothing: it only keeps what it returned and set in
`outputs` for the steps after it (`steps.<id>.body` and
`steps.<id>.outputs.<name>`). An empty list never means the default
body; **Write it** brings the default place back. On the response side
such a step can set the status: a copy to **Response status**
(`{"in": "response_status"}`) writes the value as the status code,
`outputs.status = 503`. A step that holds the body runs after the status
line is set and cannot. A copy stored to a body or a header still works
and is marked as writing into the message, which is the returned
value's job. A script that fails writes none of its outputs. A
[record script](#a-script-per-record) (`each`) takes no copies of named
values.

`return res.body` on a response step sends the body on unchanged. The
proxy writes a new `Content-Length` for a new body, and compresses it
again when the body came compressed. Without a second value the
`Content-Type` header stays what it was, with one exception: a body that
is exactly what `json.encode` or `xml.encode` returned in the script
gets `application/json` or `application/xml`, unless the header already
names that kind (`application/json`, `text/json` or a `+json` type for
JSON, `application/xml`, `text/xml` or a `+xml` type for XML), which
then stays as it was, charset included. So an XML body turned into JSON
with `return json.encode(output)` goes on as `application/json`, and
the step's outcome says the header came from `json.encode`. A body the
script builds or edits after the encode keeps the header it had, so a
script that turns one format into another that way names the new one:

```
return json.encode(rows), "application/json"
```

The header is replaced where it stands, its name written as it was
(`Content-Type`, `content-type`), and added when the message had none.
The value must be one header value: not empty, at most 256 bytes, no
line break, tab or other control character, no leading or trailing
space. Anything else fails the step, as does a second value that is not
a string or `nil`, or a content type returned with a `nil` body (`a
content type needs a body string`); the message then goes on as it was.
When several body steps set one, the last one wins, and each later
step's `content_type` is the one set before it. On the request side the
head is held until the body steps have run on every path, so the
upstream always gets the new header. The exchange records the head as
it was sent, with the `Content-Type` before the steps kept as the
original, so [**Changes on this exchange**](pipelines.md#step-outcomes)
shows it as a changed header; as with a
[Rewrite](pipelines.md#the-rewrite-and-transform-plugins) step that sets
the header, the recorded body is still the one that came in.

A request header built from two others, with **Returned value**'s
**Goes to** set to a request header (the step holds no body):

```
return req.headers["x-tenant"] .. "/" .. req.headers["x-user-id"]
```

A plain-text body made upper case:

```
return string.upper(res.body)
```

A form field changed in place (`string.gsub` returns the new string and
a count; the parentheses keep the string only):

```
return (string.gsub(res.body, "qty=%d+", "qty=5"))
```

The second column of a CSV body doubled, line by line:

```
return (string.gsub(res.body, "([^,\n]*),(%d+)", function(name, n)
  return name .. "," .. string.format("%d", tonumber(n) * 2)
end))
```

A CSV body of `name,count` lines turned into JSON, with its new type
(`tonumber` gives a float here, which JSON would write as `1.0`;
`math.tointeger` makes it `1`):

```
local rows = {}
string.gsub(res.body, "([^,\n]+),(%d+)", function(name, count)
  rows[#rows + 1] = obj("name", name, "count", math.tointeger(tonumber(count)))
end)
return json.encode(rows), "application/json"
```

## JSON in a script

`json.decode(res.body)` turns a JSON body into Lua values, and
`json.encode(value)` turns them back into the string to return. A
weather response reduced to the temperature series, renamed:

```
local payload = json.decode(res.body)
local hourly = payload.hourly or {}

return json.encode(obj(
  "latitude", payload.latitude,
  "longitude", payload.longitude,
  "times", hourly.time,
  "temperatures", hourly["temperature_2m"]
))
```

A body that is not JSON makes `json.decode` raise an error, which fails
the step; test `res.content_type`, or call `json.decode` under `pcall`,
when a step sees both kinds:

```
local ok, payload = pcall(json.decode, res.body)
if not ok then return res.body end
payload.seen = true
return json.encode(payload)
```

| JSON | Lua |
|------|-----|
| object | a table with string keys |
| array | a table with keys 1..n |
| string, number, `true`, `false` | string, number (64-bit integer or float), boolean |
| `null` | `json.null`, a value that is not `nil` |

Reading a field that is not there gives `nil`, so `if item.discount then`
works. `json.null` is a table, and so true in a condition: test for it
with `item.x == json.null`. An object `json.decode` builds keeps its key
order through `json.encode`; keys the script adds come after the
original ones. A table a script builds itself is an array when its keys
are exactly 1..n and an object otherwise, and an empty one is an object.

`json.decode` builds every table of a small text, up to 32 KiB, at
once. A larger one it builds a part at a time, as the script reads
it: an object or array stays as its text until the script first
touches it, and one it never touches goes back out through
`json.encode` as it came, written again in compact form. A script that
reads a few fields of a large body uses little more memory than the body
itself; one that reads every record builds them all, as it must. For
such a script `json.decode(s, {lazy = false})` builds every table at
once whatever the size, which takes less time when all of them are read
anyway; `{lazy = true}` builds a part at a time whatever the size. The
starter writes it that way for a sample up to 100 KiB, since it reads
every field. A starter for an object also begins with `local obj, map =
obj, map`: the script then reaches the two helpers a little faster, and
you can delete the line without changing what the script does. Take
`{ lazy = false }` out when your script ends up reading only a small
part of a large body, or when real bodies carry much that the sample did
not, and add it to a starter made from a larger sample when the script
keeps reading all of it. A body nested deeper than 256
levels is built a part at a time either way.

### The body as tables: `req.json` and `res.json`

`res.json` is the response body as JSON tables, read the way
`json.decode(res.body)` reads it, a part at a time as the script touches
it; `req.json` is the request body. Return it to write the body back
with only your changes in it:

```
res.json.order.status = "paid"
res.json.internal_id = nil
return res.json
```

Everything the script did not change keeps its bytes: spacing, key
order and number spellings (`1.50` stays `1.50`, where `json.encode`
writes `1.5`). A value read and set back to the same value is no change.
A key the script adds goes after the object's other keys, written
compact; a key set to `nil` is removed, and so is an element dropped from
the end of an array (`table.remove(res.json.items)`). An array that
grows, or one with many changes, is written again whole, its untouched
elements still as they came. Returning `res.json` without touching it
leaves the body as it was.

The body is read through the proxy's [JSON index](pipelines.md#body-index)
of it, the one other steps share. A large body the proxy keeps in a file
is read from the file a part at a time and changed over it, never read
whole for the script: reading a few fields of a 1 GB body costs the
index and those fields. `res.body` still holds the body as a string, and
a script that names it reads the body whole, as before; one that names
only `res.json` does not.

`res.json` is `nil` when the body is empty or is not JSON, so test it
(`if not res.json then return nil end`) where a step sees both kinds. A
JSON body that is a single value (`42`, `"text"`) is that value, and
returning it leaves the body as it came, quotes included. Only
the step's own side, returned to its own whole body, is written as
changes: `res.json` returned to a variable is written as a JSON value,
and any other table returned to a body still fails the step (use
`json.encode`). After a [`pipeline.call`](#calling-another-pipeline-from-a-script)
the bodies may have changed, so `res.json` and `req.json` are `nil`, and
a `json` table read before the call can no longer be returned as the
body.

An array of 4,096 elements or more builds only the elements the script
reads: `res.json[2].id` on a body of a million records builds one record,
and `#res.json` comes from the index without building any. Writing into
the array (`res.json[n] = …` for an element not read yet, a new key,
`table.insert`, `table.remove`), `pairs`, `ipairs` and the other table
functions build all of it, keeping the elements already read. A script
that reads every record builds every table, as `json.decode` does: on a
body kept in a file that runs into the step's memory limit, which a
[script per record](#a-script-per-record) does not.

`tonumber` returns an integer for integer text (`tonumber("42")` is `42`,
and `json.encode` writes `42`), as Lua 5.3 does; decimal and exponent
text stays a float.

Plain Lua table constructors lose key order and drop keys whose value is
`nil`. That is right for Lua and wrong for an API mapping, so the script
gets helpers:

| Helper | Purpose |
|--------|---------|
| `obj("k1", v1, "k2", v2, ...)` | An object with the keys in this order. A `nil` value becomes JSON null and the key is kept; an `omit_blank(...)` value that was blank leaves the key out |
| `arr(...)`, `arr()` | An array of the arguments (`nil` is null, a blank `omit_blank(...)` is left out); `arr()` is an empty array |
| `blank(v)` | `true` for `nil`, `json.null`, and a string that is empty or only whitespace; `false` for anything else, `false` and `0` included |
| `omit_blank(v)` | `v`, or, when `v` is blank, a value that `obj` and `arr` leave out: `"pushed", omit_blank(build.pushed)` writes `pushed` only when it has a value. An argument list takes no `if`, so this is how a key is left out inline. Anywhere else (a plain table, a return value) an omitted value fails the step, saying so |
| `map(list, fn)` | An array of `fn(element, index)` for each element of `list`; an element for which `fn` returns `nil` is left out, so `map` also filters |
| `merge(a, b, ...)` | A new object: `a`'s keys in order, then the keys of the later tables `a` does not have. On a key both have the later value wins, in the place the key first had, and two objects under one key are merged the same way (deep); arrays and other values are replaced. `nil` arguments are skipped, the tables given are left as they were |
| `fail(type, message, status)` | Ends the script and fails its step with that error, as a [Fail](plugin-fail.md) step does: see [Failing on purpose](#failing-on-purpose) |
| `now()`, `now("ms")`, `now("unix")` | The time now: ISO 8601 text in UTC to the second (`"2026-10-23T18:50:03Z"`), or Unix milliseconds or seconds as integers |
| `time.add(t, seconds)` | `t` moved by `seconds` (negative goes back): ISO 8601 text gives ISO text back, a Unix number a number. `time.add(now(), 3600)` is an hour from now |
| `os.date(format, t)` | Unix seconds `t` (now when left out) as text by a `strftime` format, in UTC: `os.date("%Y-%m-%d", t)` (or `"%F"`) is `"2026-11-08"`, `os.date("%H:%M")` the time now. `os.date("*t", t)` gives a table instead: `year`, `month`, `day`, `hour`, `min`, `sec`, `wday` (1 is Sunday), `yday`. A leading `!` changes nothing, names are English, and a fraction of a second is dropped, so `os.date("%F", now("ms") / 1000)` works |
| `os.time()`, `os.time({year=…, month=…, day=…})` | Unix seconds now, or of a date read as UTC (`hour` 12, `min` and `sec` 0 when left out; numbers or digits, so fields matched out of text work; a field past its range rolls over, so `day = 0` is the last day of the month before) |
| `os.difftime(t2, t1)`, `os.clock()` | `t2 - t1` in seconds, and seconds as a float for timing a part of a script: subtract two readings |
| `uuid()` | A random UUID (version 4) |
| `random.int(min, max)`, `random.pick(list)`, `random.string(n, alphabet)` | A random integer in `min..max` (both included), a random element of a non-empty array, and `n` random characters (at most 10,000; letters and digits unless `alphabet` is given) |
| `random.seed(v)` | Seeds the random helpers, `uuid()` included, from `v` (text or a number) for the rest of the run: the same `v` gives the same values, so `random.seed(req.path)` is random but stable per path |
| `remember(name, recorded, value)`, `recall(name, recorded)` | In a [simulation's run](simulations.md#requests-that-depend-on-each-other): `remember` keeps `value` (64 KB at most) under `name` and the recorded value, for a later request of the run whose script calls `recall` with the same two to get it back. A nil `value` says the request made none, and the requests that recall it are skipped. `recall` gives `recorded` back when no request makes the value, and holds its request while the one that makes it is on its way. `recorded` must be text or a number, and `name` cannot contain `|`. A script that has read a store marked secret cannot `remember`. Anywhere else `remember` does nothing and `recall` gives `recorded` back |
| `recorded` | In a simulation's run, on a response step: `recorded.res`, the answer that was recorded for the request, with `status`, `headers`, `body` and `json`. Nil anywhere else |
| `json.null` | JSON null |
| `json.decode(s)`, `json.encode(v)` | A JSON string to Lua values, and Lua values to a JSON string |
| `json.decode(s, { lazy = false })` | The same, every table built at once instead of when the script first reads it, which a text over 32 KiB is otherwise; `{ lazy = true }` for the opposite on a smaller one |
| `json.encode(v, { omit_nulls = "objects", omit_empty = true })` | The same, leaving things out. `omit_nulls` says where a null is dropped: `"none"` (as when left out) keeps every null, `"objects"` drops an object key whose value is null, `"arrays"` a null element of an array, `"all"` both. `omit_empty = true` then also drops an object or array left empty (or empty to begin with), innermost first, so `{"status": "UP", "error": {"type": null}}` with both becomes `{"status": "UP"}`. The value itself always stays, `{}` at worst. A starter writes both options with their defaults, so they are in view |

A mapping that turns each element of the `resultSet1` array into an
object of three renamed fields, and makes that array the body:

```
local payload = json.decode(res.body)

return json.encode(map(payload.resultSet1, function(item)
  return obj(
    "company_code", item.CompanyCode,
    "item_number", item.ItemNumber,
    "list_price", item.ItemListPrice)
end))
```

## XML in a script

`xml.decode(res.body)` parses an XML body into an element tree, and
`xml.encode(tree)` writes one back as the string to return. An element
is a table of three fields:

| Field | Holds |
|-------|-------|
| `name` | The element's name as written, prefix included: `"order"`, `"soap:Envelope"` |
| `attrs` | The attributes, name to value, in the document's order (like `obj`) |
| `children` | The child elements and the text between them, in document order; text is a string |

```
<order id="7"><item sku="a">2</item>
</order>
```

decodes to an `order` element whose `attrs` are `id = "7"` and whose
`children` are the `item` element and the string `"\n"`. Whitespace
between elements is text like any other, kept so the document comes back
as it was. Namespaces are not resolved: `xmlns` and `xmlns:x` are
attributes like the others. `xml.decode` answers the root element; the
XML declaration is not part of the tree.

| Helper | Purpose |
|--------|---------|
| `xml.decode(s)` | An XML string to its root element |
| `xml.encode(node)`, `xml.encode(node, {declaration = true})` | An element to an XML string; with `declaration`, it starts with `<?xml version="1.0" encoding="UTF-8"?>` and a line break |
| `xml.element(name, attrs, children)` | A new element; `attrs` is an `obj(...)` or `nil`, `children` a table or `nil` |
| `xml.find(node, "a/b")` | The first element at that path of child names below `node`, or `nil`; `*` matches any name |
| `xml.findall(node, "a/*")` | All the elements at that path, as an array |
| `xml.text(node)` | The element's text, its descendants' included, concatenated |
| `xml.attr(node, name)` | The attribute's value, or `nil` |
| `xml.totable(node)`, `xml.totable(node, {arrays = {"item"}})` | The element as a table for `json.encode` (below) |

The elements `xml.find` and `xml.findall` return are part of the tree:
change one and `xml.encode` writes the change. An order's `id` changed,
its total replaced, and an element added:

```
local input = xml.decode(res.body)
input.attrs.id = "8"
local total = xml.find(input, "total")
total.children = { "6" }
table.insert(input.children, xml.element("note", obj("lang", "en"), { "thanks" }))
return xml.encode(input)
```

An attribute set to `nil` or `json.null` is left out, and numbers are
written as text. In `children`, a `nil` or an empty string is left out,
and an array, such as the one `map` returns, is spliced in where it
stands, so `{ title, map(rows, fn) }` writes the title and then each
row. A plain table works as an element too
(`{ name = "a", children = { "x" } }`), but its attributes come out in
Lua's order; use `obj` to choose it.

`xml.totable` turns an element into a table `json.encode` writes, so an
XML response can be served as JSON:

```
local input = xml.decode(res.body)
return json.encode(xml.totable(input)), "application/json"
```

The rules, applied to every element:

- The result is `{ [root name] = value }`.
- An element with no attributes and no child elements is its text
  (`""` when empty): `<total>5</total>` is `"total": "5"`.
- Any other element is an object: each attribute as `"@name"`, then
  `"#text"` with its text when that is not only whitespace, then each
  child element's name with its value, names in the order they first
  appear.
- A name that appears once is one value; a name that appears more than
  once is an array. So one `<item>` gives an object where two give an
  array; list the names that must always be arrays in `arrays`
  (`xml.totable(input, {arrays = {"item"}})`).
- Mixed content, text with elements between it, puts all its text in
  `"#text"` and loses where the elements stood.

```
<order id="7"><item sku="a">2</item><item sku="b">3</item><total>5</total></order>
```

becomes

```
{"order":{"@id":"7","item":[{"@sku":"a","#text":"2"},{"@sku":"b","#text":"3"}],"total":"5"}}
```

`xml.encode(xml.decode(res.body))` gives the body back byte for byte when
it is written the way `xml.encode` writes, and otherwise normalises it:

- The XML declaration is gone; `{declaration = true}` writes the
  standard one.
- Comments and processing instructions are dropped.
- A CDATA section becomes escaped text: `<![CDATA[<b>]]>` is written
  `&lt;b&gt;`.
- An empty element is written `<a/>`, `<a></a>` included; attributes are
  double-quoted; spaces inside tags are dropped.
- Text escapes `&`, `<`, `>` and a carriage return (`&#13;`), so `x > y`
  is written `x &gt; y`; attribute values escape `&`, `<`, `>`, `"`,
  tab and line breaks (`&#9;`, `&#10;`, `&#13;`). Character references
  (`&#65;`) are written as the character.
- XML turns a line break in an attribute value into a space and
  `\r\n` in text into a line feed, before the script sees either.
- Namespace declarations come first among an element's attributes.
- Whitespace before and after the root element is dropped.
- Whatever the document's encoding, the strings, and so the output, are
  UTF-8.

`xml.decode` refuses a document with a `DOCTYPE`: no DTD is read, no
entity is declared or expanded, and nothing is fetched, so a document
that names a file or a URL, or expands an entity a billion times, is a
Lua error rather than a risk. So is a document that is not well-formed
(the error names its line, never its content), one with content after
the root element, and one nested deeper than 256 elements. As with
`json.decode`, a step that sees other bodies too can call it under
`pcall`. `xml.encode` raises an error for a name that is not an XML name
and for text with characters XML cannot hold.

## A script per record

A script that defines a function `each` at its top level is called once
for each element of a JSON array body, or for each child element of an
XML body's root, instead of once for the whole body:

```lua
local currency = vars.currency          -- runs once, before the first record

function each(record)
  if record.status == "deleted" then return nil end   -- left out
  return obj("id", record.Id, "price", record.Price, "currency", currency)
end
```

The code outside `each` runs once, before the first record: it can read
the headers, `vars` and the other message, but not the body. `each` gets
one element, decoded, and returns what goes in its place; `nil` (or
nothing) leaves the element out. The body becomes a JSON array of what
`each` returned, in order, with `Content-Type: application/json` unless
the message already says JSON.

Such a step [streams](pipelines.md#streaming-the-body): the proxy does
not hold the array, it calls `each` on the elements as they arrive and
sends what it returns on, so a large array costs only the memory of one
element. It holds the body, with the same result, only when another
step of the side holds it. While the script defines `each`, the editor
shows under it **How the body goes through the script**: each part of
the body in order (the keys before the array, each element, the keys
after it), the function that gets it, decoded, and that what it returns
is encoded and sent in its place, or that the part is left out. A
starter script opens with a comment listing the functions and what each
gets.

- An XML body's records are the child elements of its root. `each` gets
  one as [`xml.decode`](#xml-in-a-script) gives an element, and returns
  an element (written as `xml.encode` writes one), a string (written as
  it is) or `nil`. Everything else stays as it came: the XML declaration,
  the root's start and end tags, and the text and comments between the
  records, including the whitespace around a record left out. The
  content type becomes `application/xml` unless the message already says
  XML. A record that uses a namespace prefix the root declares keeps the
  prefix in its name, as `xml.decode` keeps it.
- When the array is inside a JSON object, as in
  `{"customers": [...], "total": 3}`, the script names it with a
  `stream` line at its top:

  ```lua
  stream { from = "$.customers", as = "people" }
  ```

  `from` is where the array is: `$.customers`, or `$.data.items` for one
  deeper down (jq's `.customers[]` and `$.customers[*]` are read the
  same; object keys only, no array positions); `$`, or no `stream` line,
  is the body itself. `as` is the name the array is sent under, its own
  when left out; `as = "$"` sends the array alone and drops everything
  around it. Both must be written as plain strings: the proxy reads them
  before the body arrives. `omit_nulls` and `omit_empty` may be given
  there too, with the values `json.encode` takes (above), and apply to
  everything `each`, `head` and `tail` return; an element left a null or
  empty that they would drop is left out of the array and counted as
  dropped, and the objects on the way to the array stay even when left
  empty. `each` is then called for each element of that array, which
  streams as above. The keys before and after it are left out, unless
  `head` and `tail` below return them: with neither,
  `{"customers": [...], "total": 3}` becomes `{"customers": [...]}` (in
  the objects on the way, for an array deeper down). When keys after the
  array were left out this way, the step's result says so with
  `keys_after_left_out: true` next to its `records` and `dropped`
  counts. The content type follows the same rule. A body without that
  array (a key missing, or not an array) goes on unchanged, and the step
  is recorded as skipped (`records_not_found`). The editor warns when
  the step's exchange has no array at `from`.
- With the array inside the body, the script can also change the keys
  around it, with two more functions:

  ```lua
  local currency                   -- set by head, read by each

  function head(h)                 -- once, before the first record
    currency = h.invoice_amount_currency
    return obj("invoice", h.invoice_number, "amount", h.invoice_amount)
  end

  function each(row)               -- each element of $.rows, as it arrives
    return obj("account", row.account, "amount", row.amount, "currency", currency)
  end

  function tail(t, stats, h)       -- once, after the last record
    local outer = merge(h, t)      -- every key outside the array
    return obj("file", outer.file_name, "row_count", stats.records)
  end
  ```

  `head(h)` gets the keys that come before the array, decoded: the
  objects on the way to it with the keys before it (for `data.items`,
  `h.data` holds the keys of `data` before `items`). What it returns is
  sent in their place, and the array follows it. `tail(t, stats)` gets
  the keys after the array the same way, and `stats.records` and
  `stats.dropped`, what `each` did; what it returns is sent after the
  array. `tail(t, stats, h)` also gets `h`, the keys before the array as
  `head` got them (not what it returned); `merge(h, t)` gives every key
  outside the array in one object, nested objects merged (for
  `data.items`, `outer.data` holds `data`'s keys from both sides).
  Either returning `nil`, or not being defined, leaves its keys out, as
  `nil` from `each` leaves an element out; to keep them, return them
  (`return h`, `return t`), which writes them again compactly. What they
  return must be an object that keeps every object on the way to the
  array (`data` for `data.items`), and must not hold the array's own
  key: the array goes last in each object before it, and its key is
  written there. Anything else fails the step (`invalid_result`). The
  proxy holds the bytes before the array until it starts, at most
  16 MiB: a body without the array, or whose array begins later than
  that, goes on unchanged. It holds the bytes after it until the body
  ends for a script with `tail`, again at most 16 MiB; the array itself
  still streams. `head` runs after the code outside the functions,
  before the first record, and what it sets survives the reset
  below. Both need an array inside the body; a script
  that defines one without it is refused, and with `as = "$"` `tail` is
  refused and `head` may only set locals (it must return `nil`). The
  starter writes them for the keys of its sample. Which keys each gets
  is decided by where they come in that body, so they only work if the
  upstream sends its fields in the same order every time: a key that
  comes before the array in one response and after it in the next goes
  to `head` in the first and to `tail` in the second.
- A body that is neither a JSON array nor XML goes on unchanged, and the
  step is recorded as skipped.
- Every 50 records, or sooner once the records since the last reset
  add up to 64 KiB of text, the script goes back to the state it had
  just after its top-level code (and `head`) ran: what they set stays,
  changes `each` made are lost. Do not count or collect across records in
  globals; `tail` gets the counts in `stats`.
- The step's **Timeout** applies to the records of each piece of the
  body as it arrives; the whole body may take at most the tenant's read
  timeout. The [memory limit](#memory-limit) applies to the records
  being mapped, not to the body.
- A script with `each` cannot call `pipeline.call`: saving one is
  refused.
- An XML body is split at its root only: records deeper in the document
  (a SOAP body's items) are not reached. A `DOCTYPE` is refused.
- An error in `each`, or a limit, after records already went out cannot
  get an error status any more: a response is cut off where it stopped,
  a request's client gets the proxy's error, and on HTTP/2 the stream is
  reset. The execution records the step failed with its type
  (`script_error`, `timeout`), as described in
  [Streaming the body](pipelines.md#streaming-the-body).

### Full body scripts that map records

A Full body script of this shape, the one the starter writes for an
array body, runs per record on its own, as a record script does, when
the body is 384 KiB or larger (a smaller one is faster run once):

```lua
local input = json.decode(res.body)
local output = map(input, function(r)
  return obj("id", r.Id, "price", r.Price)
end)
return json.encode(output)
```

It may also return `json.encode(map(input, …))` directly, or decode
inside the `map`. The options the starter writes do not change that:
`{ lazy = false }` on the decode, which has no effect on a run per
record, and `{ omit_nulls = "none", omit_empty = false }` on the encode.
An encode that leaves values out does, and so does any other line at
the top of the script: the `local obj, map = obj, map` that a starter
for an object begins with belongs in no script of this shape. A loop
that edits each record in place and encodes the same array runs per
record too:

```lua
local records = json.decode(res.body)
for _, r in ipairs(records) do
  r.seen = true
end
return json.encode(records)
```

as long as the loop always runs to its end (no `break`, no `return`),
never replaces its record (`r = …`) and does not use the index. Its
records are decoded one at a time, each only as far as the function
reads it, and the script's memory goes back to where it was every 50
records or 64 KiB of record text, which on a large body is faster and
takes far less memory. The result is the one the script gives run
once: the same bytes, the same errors and lines, no record counts.

What the proxy reserves for such a run depends on where the body is
held. A body small enough to stay in memory is read whole, and the run
reserves about 6 times the body, against 22 times for a script that
decodes the whole body. A body large enough to be held in a file is
read from that file a piece at a time, and the result is written to a
file of the step's own, so the run reserves a fixed amount, about
9 MiB, whatever the body's size (never more than 6 times it). A record
over 64 KiB reserves extra memory for its own run and gives it back
after it; one over 256 KiB, or a script that reads `tenant`, runs the
script as written on the body read whole. The step's line in the
[execution](pipelines.md#step-outcomes) shows the amount reserved and
the largest record the run met.

It only happens when nothing can differ: the step writes its own body
and has no `targets` rows (in the editor, **Returned value** at its
default and no named value copied), the script does nothing else at its
top level
and calls no pipeline, and the function takes one parameter (no index)
and uses only its own locals, the helpers and the standard libraries.
A function that reads `input`, `res`, `vars` or a variable of the
script's outside it, or sets a global, runs the script as written. So
does one that may write outside the exchange (`store.put`,
`store.update`, `store.delete`, `resources.run`), so that no write is
made twice, a body that is not a JSON array, and one whose records
average more than 1 KiB, where `json.decode` without `{ lazy = false }`
builds only what the script reads.
A record that changes something every record shares (a field of
`string`, or of a `null` value in its record) is noticed at the next
reset, and the script then runs as written too.

## Limits and failures

A script runs without `io`, `file`, `package`, `require`, `load`,
`loadfile`, `loadstring`, `dofile`, `print`, `eprint`, `debug`,
`collectgarbage` and `string.dump`, and its `os` holds only `date`,
`time`, `difftime` and `clock`. It sees the globals of
[What a script reads](#what-a-script-reads), `outputs`, `err` in a catch
or On error, the helpers, `json`, `xml`, `pipeline` and Lua's own
`string`, `table`, `math` and `utf8`, and nothing else; it writes where
its **Returned value** and the **Named values** it copies go and, for a
body, the content type, and may
[call another pipeline](#calling-another-pipeline-from-a-script). Each
call starts from the prepared script, so a global one request sets is
gone in the next. A call has limits:

- **Time**: the step's
  [timeout](pipelines.md#timeouts-and-the-deadline) (10 seconds unless
  set), or the pipeline's budget left when that is less. A script still
  running then is stopped.
- **Memory**: the step's [memory limit](#memory-limit), for everything
  the call holds. Left on **Automatic** it is sixteen machine words (128
  bytes) per byte of what the script gets (the bodies, the variables,
  the context, the earlier steps' outputs and the inputs), at least
  128 MiB. A single string operation (`string.rep`, `table.concat`, `string.format`,
  `string.gsub`, `json.encode`, `xml.encode`) that would build a string
  larger than a quarter of that stops with an error before it starts,
  and so does a returned string that large. The body itself counts once
  against the limit. On **Automatic** the string limit is at least 32
  times the body, so the body and a result several times its size always
  fit.

A script stopped by its time fails with `timeout`; one stopped by the
memory limit or by a runtime error (reported with its line, `line 3:
…`) fails with `script_error`; a result its target cannot take fails
with `invalid_result`, with the message above. Before it starts, a
script that takes in more than 64 KiB (bodies, variables, step outputs)
reserves a multiple of it against the proxy's
[memory bound](pipelines.md#body-size): 6 times for one that keeps the
body text, 22 for one that decodes it (`json.decode`, `xml`,
`req.json`, `res.json`), 52 for one that runs it through `upper`,
`lower`, `reverse` or a `gsub` with a function. A body read through
`req.json` or `res.json` from its file counts its index and at most
1 MiB, and a [script per record](#a-script-per-record) over a file a
fixed working set. When the proxy has no room for that within half the
step's time (10 seconds at most) the script does not run and fails with
`memory_limit` (503 with a `Retry-After` for a request, 502 for a
response), and when it could never fit, with `body_too_large`. The step's
[On failure](pipelines.md#when-a-step-fails) decides what follows; its
target is left as it was. The [execution](pipelines.md#step-outcomes)
records the type and the message, and the proxy's log names the tenant,
the pipeline and the step, never the body. A script that returns
nothing is skipped (`no_result`). When it ran, the step records its run
time (`time_us`), the script's run with the pipelines it called. The
step's own time in the execution leaves those pipelines out and covers
preparing the script's input and taking its result. Its reductions
include the work of the process the script runs in, and leave out the
pipelines it called too.

### Memory limit

**Memory limit**, under the step's **Advanced**, sets the most memory one
call of the script may use. Most scripts need no change.

- **Automatic** (the default): 128 MiB, or 128 bytes per byte the script
  gets when that is more.
- **Flat**: a number of MiB, whatever the body. Use it to hold a script
  to less, or to give more to one that builds large tables from a small
  body.
- **Body ×**: a multiple of the bodies the script gets, 64 when left
  empty and never under 8 MiB. Use it when bodies vary in size. A script
  in After that reads `req` as well gets both bodies, and both count;
  variables and inputs do not. A [script per record](#a-script-per-record)
  holds no body, so it takes **Automatic** or **Flat**.

In the step's settings it is `"memory_limit": {"mode": "flat", "mib": 64}`
or `{"mode": "body", "factor": 64}`; without it the limit is automatic.

A script that goes over is stopped and the step fails with
`script_error`. The message names the setting and the limit it gave:
`the script went over its memory limit (Flat 16 MiB) and was stopped`.

One call can be given at most 512 MiB. Whoever runs the proxy changes
that with `max_memory_mib` in the
[installation settings](plugins.md#installation-settings). A larger number
is refused when the pipeline is saved, and a step saved before the number
was lowered is held to the new one. **Automatic** is not held to it: on a
body over 4 MiB it gives more than 512 MiB. **Body ×** stops growing at
that number or at what **Automatic** gives, whichever is higher, so for
large bodies choose **Automatic** or **Body ×**, not **Flat**.

A large body the proxy keeps in a file, mapped one record at a time, is
never in memory whole. There **Body ×** can lower the limit, but raises it
above **Automatic** only by what is held at once.

A limit above what **Automatic** would give takes the difference from the
proxy's [memory bound](pipelines.md#body-size) while the script runs: a
**Flat** limit of 200 MiB on a small body reserves 72 MiB. Without room
for it the script waits, and then fails with `memory_limit`, as for a
large body, so set no more than the script needs. In a script per record
the difference is reserved until the body has been sent. When there is no
room as such a body begins, the step holds the body instead of streaming
it, and waits for room then. If the room goes between that check and the
first record, the script waits a second at most and the body is cut
short, since its start has been sent. A limit below
**Automatic** never makes the step reserve more than the limit.

The setting covers this step's script. A pipeline it
[calls](#calling-another-pipeline-from-a-script) runs its own steps under
their own limits.

### Starting heap

**Starting heap (KiB)**, also under **Advanced**, sets how much memory
each call of the script starts with. Left empty it is automatic: 256 KiB,
or more when the script turns the whole body into tables (with `xml`,
with `{lazy = false}`, or a small body with `json.decode`). Most scripts
need no change.

A script that outgrows what it starts with is paused to clear out unused
memory and grow, again and again. Starting larger saves those pauses, so
try it on a script that builds a lot from a small body:

1. Set **Starting heap** to 256, the usual start. The step's line in an
   execution now shows its peak memory for bodies of any size; without
   the setting it does so only when the script takes in more than 64 KiB.
   A [script per record](#a-script-per-record) in Stream mode shows none.
2. Set it near that peak, and compare the step's time before and after.
   The peak is never under the starting size, so a larger number than the
   script needs shows as its peak.

- Every call takes this memory at once, used or not. Over 1024 KiB it is
  reserved from the proxy's [memory bound](pipelines.md#body-size) before
  the script runs, as part of what the step reserves anyway when that is
  more. Without room the step waits, and then fails with `memory_limit`.
- It is never more than 1/32 of the call's [memory limit](#memory-limit):
  4096 KiB at the default 128 MiB, 512 KiB at a **Flat** limit of 16 MiB.
- A script close to its memory limit may reach it a little sooner with a
  larger start, since the memory then grows in larger steps. Under a
  limit of 8 MiB the difference can be a third.
- It takes 32 to 262144 KiB, and is rounded up to the next size the
  runtime has: by up to about 60 % for a small one (4096 KiB becomes
  about 6500), by 20 % at most for a large one.

In the step's settings it is `"starting_heap_kib": 2048`. A script per
record takes it too, for the one process that maps the whole body.

## The error a script handles

In a catch or On error a script reads the error it handles as `err`:
`err.type`, `err.message`, `err.status`, `err.step_id`, `err.attempt`,
`err.target`, `err.outputs`, `err.retry_after_ms` (the error answer's
`Retry-After` in milliseconds, for an error that has one, such as a call
a throttle or circuit breaker refused; nil otherwise) and
[its details](pipelines.md#the-errors-details), `err.step`,
`err.request`, `err.response` and `err.answer` (nil when the error has
none). `err.cause` is the error an On error was handling when it failed
itself, with the same fields, and `nil` otherwise. `error` stays Lua's
own function. Elsewhere `err` is `nil`.

## Failing on purpose

A script that finds something wrong fails its step with an error of its
own with `fail(type, message, status)`, as a [Fail](plugin-fail.md)
step does, without a choice and a Fail step after it:

```lua
for _, dependency in ipairs(input.health or {}) do
  if dependency.status ~= "UP" then
    fail("dependency_down", dependency.name .. " is down", 503)
  end
end
```

The script stops there and the step fails with that type, message and
status: a [try](pipelines.md#choice-and-try)'s catch or
[On error](pipelines.md#on-error) matches it by its type, and a Respond
there answers with `${error.status}`. When nothing answers it, the
client gets the [error answer](pipelines.md#the-error-answer) with that
status and message, as for a Fail step, so write the message for the
client. The type is a slug (lowercase letters, digits, `-` and `_`,
starting with a letter or digit, at most 64), `failed` when `nil`; the
message is text of at most 2000 bytes, `failed on purpose` when `nil`;
the status, optional, a number from 100 to 599. Anything else fails the
step with `script_error`, as an error in the script does. Lua's own
`error(...)` also fails the step, always as `script_error`, so `fail`
is how a script tells a deliberate failure from a fault in itself.
`pcall(fail, ...)` catches it, as `pcall` catches any error. In a
script per record the step fails with the type and message; the body is
already on its way out by then, so the status does not apply.

The editor's [list of what can arrive in On error](pipelines.md#on-error)
reads the types from the script: every `fail("type", …)` or
`fail('type', …)` whose type is written out as a quoted literal, outside
comments. A `fail` whose type is computed (`fail(kind, …)`) is listed as
a type of its own the script names when it runs, so write the type out
where you want On error to offer it.

## Calling another pipeline from a script

`pipeline.call("name")` runs another pipeline of the tenant, named or by
id, as a [Call pipeline](plugin-call.md) step would: its Before, own
Implementation steps and After, on the side the script's step stands
on. It runs on the exchange as the step started it, plus what earlier
calls in the same script wrote, not on the script's own changes to `req`
or `res`; afterwards the script reads `req` and `res` as the call left
them, and what the called pipeline wrote to them stays on the exchange
whatever the script returns. The called pipeline's variables are its
own: each call starts with none, and the script's `vars` are the same
after the call as before it.

```lua
pipeline.call("tax")
return req.headers["x-tax"]
```

A table as the second argument passes inputs, which the called pipeline
reads as [its inputs](plugin-call.md#inputs-and-the-result), and the
call returns the called pipeline's result (a table when it is JSON):

```lua
local part = pipeline.call("get item", {item_number = req.path_params.id})
return part.PartNo
```

A called pipeline with no result returns `true`, so `if
pipeline.call("tax") then … end` works either way. In a called pipeline
a script reads its inputs from the global `input` (`input.item_number`,
`nil` when the caller did not pass it; empty outside a call). A called
pipeline that
[declares its parameters](plugin-call.md#declared-parameters) checks
the table as it does a Call step's inputs: defaults filled, values
converted, and a missing required one or a name it does not declare
raised as an `input_error`. The table is checked only when the call
runs; a save cannot read it.

A name written as a literal, in `pipeline.call("tax")` or
`pcall(pipeline.call, "tax", inputs)`, counts as a call: the flow view
shows it on the step and in its panel's **Calls**, the called pipeline
lists this one under **Called by**, and the called pipeline cannot be
deleted while it does. A name the script builds at run time cannot be
seen.

A failure of the called pipeline is raised as a Lua error naming the
pipeline and its message; a script that does not catch it with `pcall`
fails with the called pipeline's error type. The call counts against
the step's time, and one made after it is spent is refused. A called
pipeline that answers (a Respond step) fails the call: a script cannot
answer, use a Call pipeline step.

## Starter scripts

When the pipeline has an exchange to
[preview](pipelines.md#previewing-against-the-recorded-exchange)
against, a new Script step starts with a script generated from its
input instead of `return req.body` (`return res.body` on the response).
A starter reads its own side, `req` on a request step and `res` on a
response step; the examples here are a response step's. The input is
the body the step will get: the exchange's body on the step's side as
the earlier enabled steps on that side leave it, run as the preview
runs them (with body transformations off for the tenant, an earlier
body step does not run, and neither does the script, so there is no
input to build from).

For a step in **Full body** mode (a new step's) the script decodes the
body into `local input`, builds `local output` with an `obj(...)` per
object, keys in the input's order, and a `map(...)` per array of
objects (`map(input, …)` for a body that is itself an array), and
returns it through `json.encode`. In **Stream** mode the script is a
[record script](#a-script-per-record) over the body's array:
`function each(item)` returns each element rebuilt with `obj(...)`; for
an object holding exactly one array of objects (reached through keys
that are plain names, as `customers` or `data.items`) its `stream` line
names that array (`as` set to its own name, ready to change), and
`head`/`tail` rebuild the keys around it. For a body with no such
array, Stream gives a record script that returns each element as it is,
saying to set `from`. In Full body the script sets no content type, and
as written it returns its input unchanged, every field there to rename,
drop or compute. Only key names go into it, never values. A key that is
not a Lua name is read with brackets (`input["temperature 2m"]`), and
each nested object is read once into a `local` with `or {}`, so a body
without it gives nulls rather than an error.

For an XML input the script decodes it with `xml.decode` and rebuilds
the document's structure with `xml.element`, element names and
attribute names only, never text or values, and returns
`xml.encode(output)`:

```
<order id="7"><customer>Ann</customer><item sku="a">1</item><item sku="b">2</item></order>
```

gives

```
local input = xml.decode(res.body)
local customer = xml.find(input, "customer")

local output = xml.element("order", obj("id", xml.attr(input, "id")), {
  customer and xml.element("customer", nil, { xml.text(customer) }),
  map(xml.findall(input, "item"), function(item)
    return xml.element("item", obj("sku", xml.attr(item, "sku")), { xml.text(item) })
  end)
})

return xml.encode(output)
```

- Attributes are `obj(...)` of `xml.attr` reads, in the document's
  order, namespace declarations included.
- An element with text gets `{ xml.text(element) }`; an empty one no
  children.
- A child element that appears once is read into a `local` and written
  as `customer and xml.element(...)`, so a body without it leaves it out
  rather than raising an error.
- Same-named elements side by side are a `map` over `xml.findall`,
  covering every attribute and child any of them has. The array `map`
  returns is spliced into the children where it stands, and a `nil`
  child is left out.
- An element whose children cannot be rebuilt in their order, text among
  its elements, or a name repeated apart (`<a/><b/><a/>`), copies them as
  they are (`p.children`), with a comment saying why.
- `{declaration = true}` is passed when the input starts with an XML
  declaration.

As written, the script returns the input as `xml.encode` writes it (see
[the normalisations](#xml-in-a-script)), with the whitespace between the
elements it rebuilds dropped: indentation goes, text inside an element
stays, and an element whose children are copied keeps its whitespace.
Elements one `map` rebuilds share one attribute list, so their
attributes come in the order first seen. A document whose script would
be over the 64 KiB a step takes gets `local output = input` instead,
which returns the tree as it is. An input that is not XML, or has a
`DOCTYPE`, gets `return res.body`. For any other input (text, a form,
bytes that are not text, JSON with no object in it) the script is
`return res.body`, which sends it on as it is, and so it is when there is
no input body at all.

**Generate from**, beside the language, builds that script again from
the body picked beside it: **step input** (the default), the step's
input as the steps before it are now, or the **recorded request body**
or **recorded response body**, the exchange's body as it was recorded.
The script reads the step's own side whichever body it is built from,
so a recorded body is a sample of the shape to expect. It asks first
when the source holds something else, and says why under the button
when there is no body to build from (none recorded, empty, over the cap,
not stored as text, or body transformations off). After **Call upstream
now**, a response step's input is the response from your call, so a
response recorded only in part still gives a full script once you have
called the upstream; the JSON field suggestions for the response follow
the same body.

On a JSON body a Script step that decodes and encodes it costs about
twice what decoding and writing the JSON costs, most of it moving the
data into Lua and back, so prefer a Transform step where its actions
are enough. A script that works on `res.body` as a string pays for no
decoding.
