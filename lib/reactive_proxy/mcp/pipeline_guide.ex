defmodule ReactiveProxy.Mcp.PipelineGuide do
  @moduledoc """
  The pipeline format as the MCP `create_pipeline` and `update_pipeline`
  tools describe it to a client: the text a model reads before it writes a
  pipeline. It is built at compile time, and every fact a save enforces
  comes from the code that enforces it (FR-084): the error types
  (`Runner.Error.types/0`), the limits (`Runner`, `Step`,
  `Plugins.Location`), the condition operators (`Pipelines.Matcher`,
  `Pipelines.SectionsCheck`), and the plugin list with each plugin's
  sections, timeout behaviour and settings keys (`Pipelines.Catalogue`).
  What the code cannot say, how the pieces fit and what a setting means,
  is written here; a plugin's own notes are in `@plugin_notes`, and a
  shipped plugin without notes is listed from its catalogue entry alone.

  The tool `describe_pipelines` returns the same facts as data.
  """

  alias ReactiveProxy.Pipelines.Catalogue
  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Runner.Error
  alias ReactiveProxy.Pipelines.SectionsCheck
  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.Pipelines.StepVars
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Settings.Defaults

  @section_labels %{on_receive: "On receive", on_send: "On send", on_error: "On error"}

  # What each shipped plugin's settings mean, beyond the catalogue's keys.
  @plugin_notes %{
    "rewrite" => """
    settings: {"rewrites": [<rewrite>...]}
    In On receive: headers, query, path, rewrite_host, protocol. In On
    send: headers only. A value may name a variable: "${var.user}", or a
    value inside one: "${var.order.items.0.sku}"
    (a JSON value as JSON text, nothing when unset).
    """,
    "transform" => """
    settings: {"source": <location>, "target": <location>,
               "actions": [<body action>...]}
    source and target default to the section's whole body; target may
    also be given as a one-row "targets": [{"output": "body", "to": <location>}];
    no actions copies the value; an action has no "type". A value that
    is not a string goes through the actions as JSON. A source with
    nothing there skips the step.
    """,
    "script" => """
    settings: {"language": "lua", "source": "<Lua>", "target": <location>,
    "mode": "stream" | "full_body"}
    mode stream: the source defines each(item), called per element as the
    body arrives (never held whole); full_body: the script runs once on
    the whole body. A source that does not fit its mode is refused, and
    so is a stream script that reads req.body/res.body or has a target
    other than its own body;
    absent, the mode follows the source.
    target defaults to the section's whole body. Or a To list:
    "targets": [{"output": "body", "to": <location>} (at most one),
    {"output": "outputs", "key": "<name>", "to": <location>}...]: the
    script sets named values in its global outputs table
    (outputs.order_id = 42) and each outputs row writes one by name; a
    list of outputs rows only drops the returned value; a record script
    (each) takes no outputs rows. A stream script names its array with
    a top-level line stream { from = "$.customers", as = "people" }
    (literal strings; from is object keys, "$" or no line is the body
    itself; as renames it, "$" sends the array alone): each runs per
    element of it, the rest of the body goes on as it came; with the
    array inside the body the script may also define head(h) and
    tail(t, stats, h), given the keys before and after the array and
    returning what goes in their place (nil, or no function, leaves them
    out). The script reads
    req (the request) and, on a response step, res (the response), each
    with headers (lower-case names), body (a string, nil when not held)
    and content_type, req.query (parameters by name), the request
    facts templates resolve (req.path as ${path}, no query and after any
    earlier Rewrite; req.method, req.request_id, req.timestamp in Unix
    seconds as a number, req.client_ip; read-only copies like the rest),
    and vars. It
    returns a string for a body, a header or a query parameter, any
    JSON value for a variable; a body target is the whole body, never a
    path in it; nil leaves the target unchanged; anything else fails the
    step. JSON is the script's own job: local input = json.decode(req.body)
    ... return json.encode(value). For a body target, a second return
    value, a string, replaces the message's Content-Type
    (return json.encode(v), "application/json"); without one it is
    unchanged; for any other target it is ignored. A script that defines
    a top-level function each(record) is called once per element of a
    JSON array body instead: its other top-level code runs once first,
    each returns the element's replacement (nil leaves it out), the body
    becomes the array of results, and it streams (the array is never
    held); its state goes back to after setup every 1000 records, and it
    cannot use pipeline.call. On an XML body the records are the root's
    child elements (as xml.decode gives them): each returns an element,
    a string or nil, and the rest of the document stays as it came. An invalid value
    (control characters, empty, over 256 bytes) fails the step. The
    bodies a step holds follow from what its text reads: a request
    script that never names req.body holds no request body.
    Helpers: obj(k1, v1, ...) (ordered object, nil is null), arr(...),
    blank(v) (nil, json.null or a whitespace-only string), omit_blank(v)
    (v, or for a blank v a value obj and arr leave out: obj("pushed",
    omit_blank(b.pushed)) writes the key only when it has a value),
    map(list, fn) (nil drops the element), merge(a, b, ...) (a new
    object, a's keys first; later values win, objects merged deep),
    json.null, json.decode,
    json.encode (json.encode(v, {omit_nulls = "none" | "objects" |
    "arrays" | "all", omit_empty = true}) leaves nulls and empty
    objects/arrays out; the same two keys on a stream line apply to what
    each, head and tail return). XML: xml.decode(s) gives an element {name, attrs,
    children} (attrs ordered, children elements and strings; a DOCTYPE is
    refused), xml.encode(node[, {declaration = true}]),
    xml.element(name, attrs, children), xml.find(node, "a/b") and
    xml.findall(node, "a/*") (child-name paths), xml.text(node),
    xml.attr(node, name), xml.totable(node[, {arrays = {"item"}}]) (for
    JSON: "@attr", "#text", repeated names as arrays).
    Limits: the step's timeout_ms and a memory cap per call; a script
    stopped by either, or that errors, fails the step (script_error or
    timeout). pipeline.call("<name>") runs another pipeline on the
    exchange and returns true; its failure raises; in Lua the handled
    error is err (error is Lua's function). tenant.var("NAME") and
    tenant.secret("NAME") read the tenant's variables: a plain one's
    value, a secret one's reference text, stamped with the exchange's
    token, which the proxy resolves where it sends a request; a missing
    name fails the step (unresolved_variable).
    """,
    "configuration" => """
    settings: {"retry_policy": "disabled|safe|idempotent|all_methods",
               "timeout_ms": 1000..600000, "protocol_preference": "http1|http2",
               "spool_threshold_bytes": 65536..1073741824,
               "large_body_recording": "file|truncate",
               "record_exchange": true|false, "record_execution": true|false,
               "response_decompression": true|false,
               "redact_headers": [names], "redact_query_params": [names],
               "redact_request_body": [regexes], "redact_response_body": [regexes]}
    large_body_recording replaces the tenant's large-payload file domains:
    file records a body over the inline threshold in full, truncate keeps
    its first part only. record_exchange false keeps a served exchange out
    of the recording (still counted; a failed one is recorded anyway);
    record_execution replaces the compile option; response_decompression
    the tenant's. The redact_* lists add to the tenant's redaction, even
    while it is off, body patterns per side; they are combined across
    matched steps, every other key is first-wins.
    On an installation without its licence feature a new or changed
    configuration step is refused, and stored ones are not applied.
    """,
    "respond" => """
    settings: {"status": 200 or "${error.status}", "headers": [{"name": ..., "value": ...}],
               "body": "<template>" | "body_from": <location>, "content_type": "..."}
    In On receive the upstream is not contacted (every matched
    pipeline's On send runs on the answer); in On send it replaces the
    upstream's response; in a catch or On error it answers the error.
    """,
    "fail" => """
    settings: {"type": "<slug>" (default failed), "message": "<template>", "status": 404}
    """,
    "call" => """
    settings: {"pipeline_id": "<id>"}. Runs the called pipeline's section
    for the current phase on the exchange; its failures are this step's.
    A called step that reads no body and writes only variables runs in the
    first phase the Call runs in, so a shared pipeline of such steps works
    from a head step and from a choice that waits for the body alike.
    A pipeline another calls cannot be deleted.
    """,
    "validate" => """
    settings: {"schema": {...}}. Checks the section's body against a JSON
    Schema (draft 4, 6 or 7) and fails with type validation (error.status
    400 on a request, 502 on a response, for On error to answer with) when
    it does not match or is not JSON; the message names where it failed,
    never a value. A body the proxy could not hold (body transformations
    off, over the body inspection cap, an undecodable coding) fails it too.
    Optional: "on_invalid": "fail" (default) | "continue" and a To list,
    "targets": [{"output": "valid" | "errors", "to": <location>}...]:
    valid is true/false, errors a list of {path, message} (at most 50).
    With continue a mismatch is written and the walk goes on; with fail
    the step fails and the rows' values are on error.outputs.
    """,
    "request" => """
    settings: {"method": "GET", "url": "https://host/path?q=${var.q}",
               "headers": [{"name": ..., "value": "<template>"}],
               "source": <location> (the body sent; optional),
               "targets": [{"output": "body|status|headers", "key": "<header, for headers>",
                            "to": <location>}...],
               "proxy_user_id": "<id>",
               "success_statuses": ["2xx"], "follow_redirects": false,
               "retry": {"max_attempts": 1..5, "delay_ms": 0..10000,
                         "backoff": "none|linear|exponential",
                         "on": ["5xx", "4xx", "connection", "timeout", "unavailable", "tls"]}}
    Calls an HTTP(S) service through the forward side as the proxy user
    and writes what it returned where its "targets" rows say (the To
    list; describe_pipelines lists each plugin's outputs): "body" (as it
    came to a whole body, as JSON to a JSON path or a variable; one row at
    most), "status" (the final status, to a variable or response_status)
    and "headers" (with "key" one header by name, to a variable or one
    header; without a key all of them as an object of lower-case names,
    to a variable). At least one row; no two rows to one variable or
    header. A single "target": <location> still works as one body row
    (never beside "targets"). A variable a headers row writes is redacted
    and masked as that header. The URL's scheme, host and
    port are fixed; only the path and query take templates (each value
    percent-encoded, a . or .. segment refused). The proxy user must be
    the tenant's, active, with pipelines_may_act_as granted
    (update_proxy_user); forward-side pipelines matched on the service's
    host and that user add its credentials. Errors: http_status (a status
    not in success_statuses; error.status is it), blocked, connection,
    tls, timeout, unavailable, forward_pipeline_failed, not_found (grant
    removed), depth_exceeded, invalid_request. The call is an exchange of
    its own; search_http_proxy_logs takes parent_exchange_id to list a
    call's, and trace_id for every exchange of the chain (the client's and
    its calls at any depth share one). A whole-body source held on disk is sent from the file; a
    source with a JSON path reads at most #{div(Defaults.in_memory_hold_max_bytes(), 1_048_576)} MiB (else invalid_source).
    """
  }

  @doc "The plugins with notes of their own (the rest are listed from the catalogue)."
  @spec noted_plugins() :: [String.t()]
  def noted_plugins, do: Map.keys(@plugin_notes)

  @doc "The text `create_pipeline` describes the pipeline format with."
  @spec format() :: String.t()
  def format do
    """
    A pipeline matches requests by host pattern and conditions, then runs
    its steps. Pipelines are evaluated by priority (lower first); the first
    match ends evaluation unless continue is true. Call describe_pipelines
    for the plugins and the vocabulary as data, and validate_pipeline to
    check a pipeline before saving it.

    #### Sections
    The steps sit in three sections, each a list of nodes:
    "on_receive" (run on the request, before the upstream), "on_send"
    (run on the response, also on an answer a pipeline gave) and
    "on_error" (run when an error no try caught reaches the pipeline, in
    the phase it happened in). The section is a step's phase: settings
    carry no "direction". A node is a step:
    {"plugin": "<plugin id>", "settings": {...}, "id": "<step id>",
    "description": "<text>", "enabled": false, "on_error": "continue",
    "timeout_ms": 2000}, or a container:
    {"type": "choice", "branches": [{"when": [<condition>...], "steps": [<node>...]}],
     "otherwise": [<node>...]} runs the first branch whose conditions hold
    (after a body step it waits for the body, so it sees the variables body
    steps wrote; no Rewrite or Configuration inside such a choice; a step
    that reads no body and writes only variables, a Script, Transform or
    Request, runs there in the body phase);
    {"type": "try", "steps": [<node>...], "catches": [{"errors": ["timeout", ...],
     "when": [<condition>...], "steps": [<node>...], "then": "continue|propagate"}]}
    runs the first catch that matches a failure in its steps. Branch and
    catch conditions use the conditions below (no body conditions) plus
    {"type": "var", "name": "kind", "path": "<optional dot path inside it>", "operator": "#{ops(SectionsCheck.var_operators())}", "value": "x"},
    {"type": "response_status", "operator": "#{ops(SectionsCheck.status_operators())}", "value": "5xx"},
    {"type": "response_header", "name": "content-type", "operator": "#{ops(SectionsCheck.var_operators())}", "value": "xml"}
    (both On send and On error only; a header condition reads the request) and
    {"type": "error", "name": "#{ops(SectionsCheck.error_fields())}", "operator": ..., "value": ...}
    ("outputs" takes a "key": a value the failed step's To rows selected, by
    the variable a row writes; templates read it as ${error.outputs.<key>};
    "step", "request" and "response" take an optional "path" inside them).

    #### Errors
    "on_error" on a step is its error policy: absent means fail (the
    failure goes to the nearest try, else the On error section of this
    pipeline or of an earlier matched one, else the client gets 502
    {"error": "pipeline_failed"}, or <error>pipeline_failed</error> as XML
    when the failing message is XML and the client's Accept takes it, or
    the Accept asks for XML alone);
    "continue" records the failure and goes
    on with the message as it was. The proxy's own error types:
    #{error_types()}.
    A Fail step may name its own type (a slug). In a catch and On error,
    ${error.type}, ${error.message}, ${error.status} resolve in templates,
    and so do the failed step and its call, each whole or at a dot path:
    ${error.step.<path>} (id, plugin, description, pipeline_id,
    pipeline_name), ${error.request.<path>} (a Request step's call: method,
    url as scheme://host:port/path, query; a secret stays its reference)
    and ${error.response.<path>} (the response that failed it: status,
    headers, content_type, body as JSON when it parses, at most the
    tenant's body inspection cap and 1 MiB, body_truncated, body_binary
    (true when a non-text body was left out), exchange_id; templates write
    them unredacted;
    a service may echo the request back, so send credentials in headers);
    Lua reads them as err.step, err.request, err.response. A catch or On
    error runs in the phase of the error: a Respond, a Fail and a step that
    reads no body and writes only variables run whichever it is. A Call
    runs such a step of the called pipeline in the first phase the Call
    runs in.

    #### Tenant variables
    A template may name the tenant's variables: {{NAME}} a plain one,
    {{secret.NAME}} a secret one (each checked against the variable's
    kind; the variables licence feature is needed to save a new one).
    A plain one resolves when the step runs, never in the stored
    pipeline. A secret one stays a reference through every step, stamped
    with the exchange's token: the value goes in only as the proxy
    writes the request to the upstream, so recordings, executions,
    previews, step outputs and the match tester show {{secret.NAME}},
    never the value, and a step cannot compute with a secret. Only a
    step's reference resolves: a {{secret.NAME}} the client sends itself
    goes upstream as text. Plain references go in every template and in
    condition values; secret ones where the text may feed a request:
    Rewrite request header and query values, Transform action values and
    scripts on either side (what they write may feed a Request step; in
    a response it goes to the client as text), Request URL path and
    query and header values. A Respond, a Fail, a response-header rewrite
    and a condition never take a secret. A reference that does not
    resolve fails the step with unresolved_variable.

    #### Time
    "timeout_ms" (1..#{Runner.max_timeout_ms()}, default #{Runner.default_timeout_ms()}) bounds
    one step; the pipeline's "deadline_ms" (default #{Runner.default_deadline_ms()}) is a budget
    of step time per exchange (the upstream wait is not counted). Overrunning
    fails with timeout or deadline. Pipeline calls nest at most
    #{Runner.max_call_depth()} deep.

    #### Body size
    Body steps take a body up to the tenant's body inspection cap. A
    pipeline's "body_max_bytes" raises that for the exchanges it matches
    (0 is no limit); the largest among the matched pipelines applies. Past
    the tenant's spool threshold a held body is written to disk while the
    steps run; each step still gets it whole, in memory. Over the limit,
    "over_limit": "refuse" (default) fails the body phase with
    body_too_large (413 for a request body, 502 for a response body; a
    catch or On error can answer instead), "bypass" sends the body on
    untouched; a limit above 16 MiB must refuse. A body step whose working memory passes its limit fails with
    memory_limit. A side whose body steps all stream (a Transform step on
    its own body with only append, prepend and replace) is not held: the
    body passes through as it arrives, re-framed (chunked on HTTP/1.1, no
    content-length on HTTP/2), its outcome "streamed", and the body limit
    and spool threshold do not apply; validate_pipeline's streaming says
    which sides stream.

    #### Step ids and descriptions
    "id" identifies the node in its pipeline ("plugin" is the plugin id).
    It is optional: a slug of lowercase letters, digits and "-", starting
    with a letter or digit, at most #{Step.max_id_length()} characters, unique across all
    sections. A node without one gets "<plugin>-<n>" (or "choice-<n>",
    "try-<n>"), n the smallest number not already used ("rewrite-1",
    "transform-1", "transform-2"); a step without an id identical to a
    stored step keeps that step's id. A step id is kept when steps move
    and is recorded on every execution of the step. "description" is
    optional free text about the node, at most #{Step.max_description_length()} characters, no
    control characters but the line break; it is not recorded on executions.

    #### Disabling a step
    "enabled" is optional, true or false (default true). A step with
    "enabled": false is kept but never runs: it changes nothing, holds no
    body, and its executions list it with outcome "disabled". Its settings
    are still checked, so it can be enabled again as it is. A disabled
    step is stored as "enabled": false; an enabled one without the key.

    #### Locations and variables
    A Transform, Script or Respond step reads and writes places of the
    exchange, each an object {"in": <kind>, "name" | "path": ...}; the kinds
    are #{ops(Location.kinds(), ", ")}. "query" (a query parameter, by name;
    without a name all of them as one JSON object, as a source only),
    "request_headers" / "response_headers" (a header, by name, any case;
    without a name all of them, likewise), "request_body" / "response_body"
    (the whole body, or with "path" the JSON value at a dot path like
    "user.id"), "vars" (a variable of the exchange, by name: letters,
    digits and _, at most 64; also with "path", a dot path inside it:
    read with text read as JSON first, written into the variable, an
    unset one created as an object; a headers row writes a whole
    variable only),
    "response_status", and "error" (read only:
    the error a catch or On error handles). A variable lives for one
    exchange: set on the request, it is read on the response; at most
    #{Location.max_vars()} per exchange, each as large as the tenant's
    body_inspect_max_bytes as JSON (at least #{Location.max_var_bytes()} bytes), so a variable
    can hold a body; an execution records at most
    #{StepVars.recorded_bytes()} bytes of each value. A
    request step reads and writes the request and the variables; a
    response step reads everything and writes the response and the
    variables. A header or query parameter sent twice reads as its values
    joined with ", ". Content-Length and Transfer-Encoding cannot be
    written.

    #### Plugins
    #{plugins()}
    This list is the same on every installation.

    #### Host Pattern
    Use regex format starting with ^: "^.*example\\.com.*$"
    Or simple glob: "*example.com*"

    #### Conditions (array of objects)
    #{match_conditions()}
    - request body: {"type": "request_body", "operator": "contains", "value": "needle"}
      (operators equals, contains, regex)
    - request body JSON: {"type": "request_body_json", "json_path": "$.kind",
      "expected_value": "order"} (omit expected_value to test that the path exists)
    - request body XML: {"type": "request_body_xml", "xpath": "//kind",
      "expected_value": "order"}

    Any other operator is read as equals. Add "negate": true to a condition
    to require that it does NOT hold. Body conditions serve the pipeline
    match only, never a branch or a catch. They hold only while the tenant
    has body_matching_enabled on, and then cost something: the proxy reads
    the request body, up to body_match_max_bytes, before applying
    pipelines, for the requests the pipeline's other conditions match, and
    holds them until the client has sent all of it. A pipeline with body
    conditions only is refused unless its host pattern names one host.

    #### Rewrites (a rewrite step's "rewrites")
    - Add headers: {"type": "headers", "add": {"X-New": "value", "X-Other": "val2"}}
    - Remove headers: {"type": "headers", "remove": ["X-Old", "X-Remove"]}
    - Add query params: {"type": "query", "add": {"key": "value"}}
    - Rewrite path: {"type": "path", "action": "rewrite", "value": "/new/path"}
    - Path prefix: {"type": "path", "action": "prefix", "value": "/api/v2"}
    - Rewrite host: {"type": "rewrite_host", "target_host": "new.example.com:8080"}

    #### Body actions (a transform step's "actions", either section)
      {"action": "replace" | "append" | "prepend", "value": "text"}
      {"action": "regex_replace", "pattern": "a+", "replacement": "b"}
      {"action": "json_set", "field": "user.name", "value": "\\"Ada\\""}
      (value is JSON; text that is not JSON is set as a string)
      {"action": "json_remove", "field": "user.password"}
      {"action": "json_merge", "value": "{\\"debug\\": true}"}
      field is a dot path of object keys; a number addresses an array element.

    Body transformations (transform and script steps) apply only while the
    tenant has body_transformations_enabled on, and then cost something:
    the request or response is held in memory, up to
    body_inspect_max_bytes, decoded, rewritten, re-compressed with its own
    coding and sent with a new Content-Length. A body over that cap, a
    coding the proxy cannot decode, a 206, a HEAD/204/304 or
    text/event-stream response, or a request without a body is forwarded
    untouched. Tests and the recording see the body as the client or
    upstream sent it.
    """
  end

  defp ops(values, separator \\ "|"), do: Enum.join(values, separator)

  defp error_types do
    Enum.map_join(Error.types(), "; ", fn %{type: type, description: description} ->
      "#{type} (#{String.trim_trailing(description, ".")})"
    end)
  end

  defp plugins, do: Enum.map_join(Plugins.shipped(), "\n", &plugin/1)

  defp plugin(plugin) do
    meta = plugin.__plugin__()
    sections = Enum.map_join(plugin.sections(), ", ", &Map.fetch!(@section_labels, &1))
    stop = if Catalogue.stoppable?(plugin), do: " A timeout stops it.", else: ""
    gate = if meta.feature, do: " Licence-gated (#{meta.feature}).", else: ""

    keys =
      plugin
      |> Catalogue.settings_fields(meta)
      |> Enum.map_join(", ", fn field ->
        if field.required, do: "#{field.key} (required)", else: field.key
      end)

    keys = if keys == "", do: "none", else: keys
    notes = @plugin_notes |> Map.get(meta.id, "") |> indent()

    "- #{meta.id}: #{meta.description} Sections: #{sections}.#{stop}#{gate}\n" <>
      "  settings keys: #{keys}\n" <> notes
  end

  defp indent(""), do: ""

  defp indent(text) do
    text
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.map_join("\n", &("  " <> &1))
    |> Kernel.<>("\n")
  end

  defp match_conditions do
    vocabulary = Matcher.match_vocabulary()

    Enum.map_join(SectionsCheck.match_types() -- ["header"], "\n", fn type ->
      %{operators: operators, keys: keys} = Map.fetch!(vocabulary, type)
      keys = Enum.map_join(keys, "; ", fn {key, text} -> "#{key}: #{text}" end)
      "- #{type}: operators #{ops(operators, ", ")}; #{keys}"
    end) <> "\n  (\"header\" is the same as \"headers\")"
  end
end
