#### Writing a Script step: a brief

A Script step runs Lua on one side of the exchange and writes what the
script returns to its target. Write the smallest script that does the
job, then check it with validate_pipeline and a preview before you save.

A step, as create_pipeline, update_pipeline and apply_editing_ops take it:

```json
{"id": "path-length", "plugin": "script",
 "settings": {"language": "lua",
              "source": "return tostring(#req.path)",
              "target": {"in": "request_headers", "name": "X-Path-Length"}}}
```

- Put it in "before" to work on the request, in "after" for the
  response. Leave "target" out to write the side's whole body.
- The script reads `req` (headers with lower-case names, `query`,
  `path`, `method`, `body`, `content_type`), on a response step `res`
  (`headers`, `body`, `content_type`), and `vars`. Changing these tables
  changes nothing: only what
  the script returns is written.
- It returns a **string** for a body, header or query parameter. Turn a
  number into text with `tostring(n)`. Return `nil` to leave the target
  as it was. A table cannot be returned to a body or a header: encode it
  with `json.encode(t)`.
- A body is a string. JSON is the script's own job: `json.decode`, change
  the table, `json.encode`. Setting a field to `nil` removes it.
- `res.json` (`req.json` on the request) is the body already as tables;
  `return res.json` after changing it writes only the changes, the rest
  of the body byte for byte. Prefer it for a field edit of a large body:
  it never loads the whole body. It is nil when the body is not JSON.
- There is no `print`, `io` or `require`, and `os` has only `os.date`,
  `os.time`, `os.difftime` and `os.clock`, always in UTC: write a date
  with `os.date("%Y-%m-%d", seconds)` (`now("unix")` is the time now),
  never a hand-written calendar conversion. Errors name the line: a
  save refused with "does not compile: line 2: …" points at line 2 of
  `source`.

Example: a response body with one JSON field removed (in "after", no
target, so the whole response body):

```lua
local body = json.decode(res.body)
body.internal_id = nil
return json.encode(body)
```

Example: a query parameter in upper case into a request header (in
"before", target `{"in": "request_headers", "name": "X-Name"}`):

```lua
return string.upper(req.query.name or "")
```

Example: a header from a JSON request field, falling back when the
body is not JSON (in "before", target
`{"in": "request_headers", "name": "X-Customer"}`):

```lua
local ok, body = pcall(json.decode, req.body)
if not ok or blank(body.customer_id) then return nil end
return tostring(body.customer_id)
```

To change an existing script, read the step with get_pipeline first,
change only what the user asked for, and keep the step's id and target.
