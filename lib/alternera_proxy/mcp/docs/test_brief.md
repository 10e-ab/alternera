#### Writing a mock or a spy: a brief

A test is a **mock** (the proxy answers the request itself; the upstream
never sees it) or a **spy** (the request goes through and the proxy checks
the request and the answer). create_test makes one, update_test changes
the fields you pass, get_test reads one back.

##### Which requests it takes

`host_pattern` names the host (`api.shop.example`, `*.shop.example`; leave
it out for any host). `conditions` say what else a request must have: an
object of numbered rows, every row must hold. **A test without conditions
matches only a request that names it in its `alternera-proxy-test-id`
header**, so give a mock or spy at least a method and a path.

```json
{"0": {"type": "method", "operator": "equals", "value": "GET"},
 "1": {"type": "path", "operator": "starts_with", "pattern": "/orders/"},
 "2": {"type": "header", "field": "X-Env", "operator": "equals", "value": "staging"}}
```

- `method` takes a `value`.
- `path`, `url` and `host` take a `pattern`, with the operator `equals`,
  `starts_with`, `contains`, `regex` or `wildcard` (`/orders/*`).
- `header` and `query` take the name in `field` and the `value`, with
  `equals`, `exists`, `contains`, `starts_with` or `regex`.
- `request_body` takes a `value` with `contains`, `equals` or `regex`.

A row without a known `type` is refused, and the error names the row.

##### A mock

```json
{"type": "mock", "name": "Order 42",
 "host_pattern": "api.shop.example",
 "conditions": {"0": {"type": "method", "operator": "equals", "value": "GET"},
                "1": {"type": "path", "operator": "equals", "pattern": "/orders/42"}},
 "status_code": 200,
 "response_headers": {"content-type": "application/json"},
 "response_text_body": "{\"id\": 42, \"status\": \"open\"}"}
```

- `status_code` is 200..599. `response_text_body` is the body as text:
  a JSON body is a string of JSON. Set its `content-type` in
  `response_headers`.
- `response_delay_ms` waits before answering.
- When several mocks match, the lowest `priority` wins (default 100).

A mock whose answer depends on the request takes a `response_script` in
Lua. It reads `req` (`method`, `path`, `query`, `headers`, `body`) and
`res` (the stored `status`, `headers`, `body`), and returns the body as a
string, or a table for the whole answer. This one answers any order with
its own id:

```lua
local id = tonumber(string.match(req.path, "/orders/(%d+)"))
return {status = 200, body = json.encode(obj("id", id, "status", "open"))}
```

Return `nil` to send the stored answer. A table's missing fields keep the
stored ones; `body` is always a string.

For a mock of a recorded exchange, call create_test_from_exchange first
(type mock): its result has `response_script_starter`, the recorded
answer written out as such a script. Change only the values that depend
on the request, keep the rest as recorded, and save it as
`response_script` with update_test, with conditions that leave out the
test-id header the result's warning names. Its path row is `equals` the
recorded path: to answer other paths too, make it `starts_with` (or
`regex`), since `equals` matches that one path only.

##### A spy

A spy has conditions like a mock and, instead of an answer, `assertions`:
a group with a `combinator` (`and` or `or`) and a list of checks. Each
request it matches is recorded as a pass or a failure.

```json
{"combinator": "and",
 "assertions": [
   {"type": "status_code", "operator": "in_range", "value": [200, 299]},
   {"type": "response_header", "header_name": "content-type",
    "operator": "contains", "value": "json"},
   {"type": "response_body", "operator": "json_path_equals",
    "path": "$.status", "value": "open"},
   {"type": "response_time", "operator": "less_than", "value": 500}]}
```

- `status_code`: `equals` or `not_equals` a number, `one_of` a list,
  `in_range` `[min, max]`.
- `response_header` and `request_header`: `header_name` with `exists`,
  `equals`, `contains` or `matches_regex`.
- `response_body` and `request_body`: `equals`, `contains`,
  `json_path_equals` (with `path`) or `json_schema` (with `schema`).
- `response_time`: `less_than` a number of milliseconds.
- `request_method`, `request_url` and `request_query` check the request.
- A group may hold `groups` of its own; `"not": true` turns one around.

list_test_executions shows a test's recent results.
