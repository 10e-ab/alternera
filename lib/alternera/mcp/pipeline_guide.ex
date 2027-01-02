defmodule Alternera.Mcp.PipelineGuide do
  @moduledoc """
  The pipeline format that the MCP `create_pipeline` and `update_pipeline`
  tools take, as `get_pipeline_guide` returns it to a client: the text a
  model reads before it writes a pipeline. It is built at compile time,
  and every fact a save enforces comes from the code that enforces it
  (FR-084): the error types
  (`Runner.Error.types/0`), the limits (`Runner`, `Step`,
  `Plugin.Location`), the condition operators (`Pipelines.Matcher`,
  `Pipelines.FlowCheck`), and the plugin list with where each plugin's
  steps stand, timeout behaviour and settings keys (`Pipelines.Catalogue`).
  What the code cannot say, how the pieces fit and what a setting means,
  is written here; a plugin's own notes are in `@plugin_notes`, and a
  shipped plugin without notes is listed from its catalogue entry alone.

  The tool `describe_pipelines` returns the same facts as data.
  """

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.MigrationGuides
  alias Alternera.Assistant.PluginNotes
  alias Alternera.Editing.Document
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.StepVars
  alias Alternera.Plugin.Location
  alias Alternera.Settings.Defaults

  @side_labels %{
    request: "Before (and Implementation's own steps)",
    response: "After",
    on_error: "On error",
    pivot: "Implementation, as its pivot"
  }

  # Whole pipelines with a test each, for a model to copy rather than
  # assemble from the topics; `test/unit/mcp/pipeline_recipes_test.exs`
  # checks each and runs its test. The topic holds the sections before the
  # file's `<!-- index -->` line in full and one line for each after it
  # (the plugins' recipes among them), so it keeps its size as recipes are
  # added (`RecipeIndex`).
  @recipes_path Path.join(__DIR__, "docs/pipeline_recipes.md")
  @external_resource @recipes_path
  @recipes_intro @recipes_path |> File.read!() |> RecipeIndex.Source.intro()

  @doc """
  The recipes topic: whole pipelines for common changes, each with a
  passing test, then an index of the others, the plugins' included
  (`recipe:<slug>` serves one).
  """
  @spec recipes() :: String.t()
  def recipes, do: recipes(nil)

  @doc """
  `recipes/0` in a tenant: a shipped recipe the tenant's own replaces
  (`RecipeIndex.shadowed/1`) is served as the tenant's, in full or as its
  index line, and the tenant's other recipes
  (`RecipeIndex.tenant_entries/1`) follow, one index line each, as many
  as the topic's budget (`Assistant.ContextBudget`, `recipes_topic`)
  holds; a last line says how many more there are and how to find them. A
  tenant may keep 200, and the topic is read whole, so it keeps its size
  whatever the tenant writes. A recipe the tenant turned off
  (`RecipeIndex.disabled/1`) is left out, in full and from the index.
  """
  @spec recipes(String.t() | nil) :: String.t()
  def recipes(tenant_id) do
    # The recipes the tenant turned off are left out wherever they stand.
    off = RecipeIndex.disabled(tenant_id)
    tenant = Enum.reject(RecipeIndex.tenant_entries(tenant_id), &MapSet.member?(off, &1.slug))
    shadowed = RecipeIndex.shadowed(tenant_id)
    # A shipped slug the tenant's replace, as the tenant's entry.
    replace = fn entry ->
      if MapSet.member?(shadowed, entry.slug),
        do: Enum.find(tenant, entry, &(&1.slug == "tenant/" <> entry.slug)),
        else: entry
    end

    # In full: the recipes file's own, before its index line; as a line:
    # every index entry, the plugins' among them. The large-bodies recipe
    # stays in its own topic.
    entries = Enum.reject(RecipeIndex.entries(), &MapSet.member?(off, &1.slug))
    full = Enum.filter(entries, &(&1.topic == "recipes" and not &1.index?))
    index = Enum.filter(entries, & &1.index?)

    head =
      String.trim_trailing(@recipes_intro) <>
        "\n\n" <>
        Enum.map_join(full, "\n\n", &(&1 |> replace.() |> Map.fetch!(:text))) <>
        "\n\n#### More recipes\nRead one with get_pipeline_guide topic recipe:<slug>.\n" <>
        Enum.map_join(index, "\n", &(&1 |> replace.() |> RecipeIndex.line())) <> "\n"

    # A tenant recipe stands in its shipped twin's place; one whose twin is
    # off has no place there and is listed with the tenant's others.
    in_place = MapSet.difference(shadowed, off)

    case Enum.reject(
           tenant,
           &MapSet.member?(in_place, String.replace_prefix(&1.slug, "tenant/", ""))
         ) do
      [] -> head
      rest -> tenant_index(head <> "\n#### This tenant's recipes\n", rest)
    end
  end

  # Room for the line naming those left out.
  @recipes_tail_room 160

  defp tenant_index(head, entries) do
    room = ContextBudget.get(:recipes_topic) - @recipes_tail_room

    {text, shown} =
      Enum.reduce_while(entries, {head, 0}, fn entry, {text, shown} ->
        next = text <> RecipeIndex.line(entry) <> "\n"

        if byte_size(Jason.encode!(next)) <= room,
          do: {:cont, {next, shown + 1}},
          else: {:halt, {text, shown}}
      end)

    case length(entries) - shown do
      0 ->
        text

      left ->
        text <>
          "…and #{left} more of this tenant's: find one with get_pipeline_guide and a query.\n"
    end
  end

  # When a body is too large for a Full body script, and the Stream recipe:
  # its own topic, named only for a large body (`get_pipeline_text`'s note),
  # so that the recipes most tasks read stay small.
  @large_bodies_path Path.join(__DIR__, "docs/pipeline_large_bodies.md")
  @external_resource @large_bodies_path
  @large_bodies @large_bodies_path |> File.read!() |> RecipeIndex.strip()

  @doc "The large-bodies topic: when to stream a body, with a recipe and its passing test."
  @spec large_bodies() :: String.t()
  def large_bodies, do: @large_bodies

  # What each shipped plugin's settings mean, beyond the catalogue's keys.
  @plugin_notes %{
    "rewrite" => """
    settings: {"rewrites": [<rewrite>...]}
    In before (or implementation's own steps): headers, query, path,
    rewrite_host, protocol. In after: headers only. A value may name a variable: "${var.user}", or a
    value inside one: "${var.order.items.0.sku}"
    (a JSON value as JSON text, nothing when unset).
    """,
    "transform" => """
    settings: {"source": <location>, "target": <location>,
               "actions": [<body action>...]}
    source and target default to the side's whole body; target may
    also be given as a one-row "targets": [{"output": "body", "to": <location>}];
    no actions copies the value; an action has no "type". A value that
    is not a string goes through the actions as JSON. A source with
    nothing there skips the step. To copy a value or set a fixed one,
    use a set step.
    """,
    "set" => """
    settings: {"values": [{"to": <location>, "from": <location>, "default": <value>}
                          | {"to": <location>, "value": <value>}...]}
    each row writes one place, in order, seeing what earlier rows wrote;
    a value or default is text (a template) or any JSON, written as it is.
    A row with nothing to read and no default fails the step with
    missing_value, nothing written; give the step "on_error": "continue"
    to go on past it, as the editor does for a new set step. A row on the
    section's own body runs the whole step on the body, where the query
    and the response status cannot be written: put those in their own step.
    """,
    "script" => """
    settings: {"language": "lua", "source": "<Lua>", "target": <location>,
    "mode": "stream" | "full_body",
    "memory_limit": {"mode": "flat", "mib": 64} | {"mode": "body", "factor": 64}}
    memory_limit is the most memory one call may use; leave it out unless
    a script fails on its memory limit or should be held to less.
    mode stream: the source defines each(item), called per element as the
    body arrives (never held whole); full_body: the script runs once on
    the whole body. A source that does not fit its mode is refused, and
    so is a stream script that reads req.body/res.body or has a target
    other than its own body;
    absent, the mode follows the source.
    target defaults to the side's whole body (among implementation's own
    steps, the response body: what it returns is the response). Or a To list:
    "targets": [{"output": "body", "to": <location>} (at most one),
    {"output": "outputs", "key": "<name>", "to": <location>}...]: the
    script sets named values in its global outputs table
    (outputs.order_id = 42) and each outputs row writes one by name; a
    list of outputs rows only drops the returned value; "targets": []
    writes nothing: the step only keeps what it returns and sets in
    outputs, for later steps (steps.<id>.body, steps.<id>.outputs.<name>);
    a record script (each) takes no outputs rows. A stream script names its array with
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
    req.path_params (the values of the pipeline's path template by name,
    decoded; an empty table without one), req.allowed_methods (see
    respond), and vars. It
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
    fail(type, message, status) (ends the script and fails the step with
    that error, as a Fail step does: a catch or On error matches its type
    and can answer with its status; nil type is failed),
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
    timeout). pipeline.call("<name>", {name = value, ...}) runs another
    pipeline on the exchange with those inputs and returns its result (a
    table when it is JSON), or true when it has none; its failure raises.
    In a called pipeline the global input holds its inputs (input.<name>,
    nil when not passed). In Lua the handled
    error is err (error is Lua's function). tenant.var("NAME") and
    tenant.secret("NAME") read the tenant's variables: a plain one's
    value, a secret one's reference text, stamped with the exchange's
    token, which the proxy resolves where it sends a request; a missing
    name fails the step (unresolved_variable).
    store.get(s, k[, default]) (nil when missing), store.put(s, k, v[,
    {ttl = n, if_absent = true}]) (true, or false, "store_key_exists"),
    store.update(s, k, {mode = "replace" | "increment" | "merge", value,
    by, create_if_missing, initial, ttl}) (the new value, or false,
    "store_key_not_found"), store.delete(s, k) (true/false) and
    store.list(s[, {prefix = "u:", limit = 100}]) (a list of {key, value,
    age} and whether more matched) use the
    tenant's stores, as the store step does; other failures raise and
    fail the step with the store error type. In a preview they do not
    write. resources.get("<package>.<resource>", key) returns the
    tenant's record of a resource as a table, nil when no record has the
    key; other failures raise and fail the step with resource_error.
    """,
    "configuration" => """
    settings: {"retry_policy": "disabled|safe|idempotent|all_methods",
               "timeout_ms": 1000..600000, "protocol_preference": "http1|http2",
               "spool_threshold_bytes": 65536..1073741824,
               "large_body_recording": "file|truncate",
               "record_exchange": true|false, "record_execution": true|false,
               "response_decompression": true|false,
               "send_server_timing": true|false,
               "pipeline_calls_send_traceparent": true|false,
               "redact_headers": [names], "redact_query_params": [names],
               "redact_request_body": [regexes], "redact_response_body": [regexes],
               "error_detail": "none|pipeline|full"}
    large_body_recording replaces the tenant's large-payload file domains:
    file records a body over the inline threshold in full, truncate keeps
    its first part only. record_exchange false keeps a served exchange out
    of the recording (still counted; a failed one is recorded anyway);
    record_execution replaces the compile option; response_decompression
    the tenant's; send_server_timing the reverse site's, and does nothing
    on the forward path; pipeline_calls_send_traceparent the tenant's, for
    Request steps after it; error_detail the tenant's pipeline_error_detail,
    lower or higher, for the error answer when a step after it fails (a
    called pipeline's steps included). The redact_* lists add to the
    tenant's redaction, even while it is off, body patterns per side;
    they are combined across matched steps, every other key is
    first-wins.
    """,
    "authorize" => """
    settings: none. Sets the request's Authorization header to the token of
    the tenant's auth profile for the host the request goes to (the profile
    a replay to that URL uses: https, or http when the profile allows it,
    on the profile's port, the exact host before the longest *.suffix),
    fetched once and reused until it is about to expire. The header is
    added to the exchange's redact_headers, so the recording keeps the
    redaction marker. No profile for the URL, or no token, fails with
    auth_failed and the request is not sent. For client traffic through
    the proxy, e.g. a forward-side pipeline on an API host; it runs before
    the upstream answers, so it cannot renew a token on a 401: a request
    step with "authorize": true can.
    """,
    "pass_client_identity" => """
    settings: {"audience": "<what the upstream calls itself>" (required),
               "lifetime_seconds": 5..3600 (60), "header": "Alternera-Client",
               "anonymous": "fail|skip"}
    Request side only. Adds a short-lived ES256 JWT the tenant signs, naming
    the signed-in client: sub (client id, or an unmapped token's
    subject), auth_method, client_id, token_iss/token_sub, groups,
    scope, aud = audience, iss = the tenant's issuer. The upstream verifies
    it against the key set get_token_signing_keys names. A header of the
    same name the client sent is removed; the header written is redacted in
    the recording. An anonymous client fails with unauthenticated (401), or
    goes on without the header with "anonymous": "skip".
    """,
    "respond" => """
    settings: {"status": 200 or "${error.status}", "headers": [{"name": ..., "value": ...}],
               "body": "<template>" | "body_from": <location>,
               "content_type": "application/json" or "${error.answer.content_type}"}
    In before the upstream is not contacted, this pipeline's after is
    skipped, and the after of the pipelines outside this one run on the
    answer; among implementation's own steps it is the response, and this
    pipeline's after runs on it too; in after it replaces the response that
    came back; in a catch or On error it answers the error.
    ${allowed_methods} (and a script's req.allowed_methods, a list) gives
    the methods of the enabled pipelines that end the matched set (an
    implementation of upstream or of own steps) and whose host pattern and
    conditions hold for the request except their method condition ("GET,
    POST", empty when none; a pipeline whose implementation is continue, a
    wrapper, never counts, nor one without a method condition, with a
    negated one or with a body condition). A last-resort pipeline with no
    conditions answers 405 with Allow: ${allowed_methods} when it is not
    empty, else 404: a script step keeps the list in a variable only when
    it is not empty (if #req.allowed_methods > 0 then return
    table.concat(req.allowed_methods, ", ") end, target vars "allow"), then a
    choice on {"type": "var", "name": "allow", "operator": "exists"}
    responds 405 with that header, otherwise 404. match_test_pipelines
    reports the list as allowed_methods.
    """,
    "continue" => """
    {"type": "continue", "id"}: no plugin and no settings. Stands only in implementation, alone (or alone in a
    try): the next matched pipeline runs, then the upstream (the proxy's
    404 on a site with no upstream); after runs on what comes back.
    """,
    "upstream" => """
    {"type": "upstream", "id"}: no plugin and no settings. Stands only in implementation, alone (or alone in a
    try): the site's upstream is called now, inner pipelines are skipped
    and the matched set ends; refused on a site with no upstream.
    """,
    "fail" => """
    settings: {"type": "<slug>" (default failed), "message": "<template>", "status": 404,
               "error_target": "<template>" (optional, at most 256 bytes: what in the
               request the error is about, e.g. "q"; ${error.target})}
    Unanswered, the type, the message, the status and the target reach the client.
    """,
    "for_each" => """
    {"type": "for_each", "id", "settings": {...}}, a node of its own type.
    settings: {"pipeline_id": "<id>",
               "each": <location of a list, or of text holding a JSON array>,
               "inputs": [<as Call's; not named item or index>],
               "on_item_error": "stop" | "collect" (default stop),
               "on_empty": "run" | "skip" | "fail" (default run),
               "max_items": <1 to 1000, default 100>,
               "targets": [<To rows of outputs body, errors>]}. Runs the
    called pipeline once per element, in order, one phase only: the side's,
    or its body phase when each or an input reads that body. The callee
    reads ${input.item} and ${input.index}, from 0. What it changes on the
    message is dropped; body is the list of results. collect leaves null
    for a failed element and lists it in errors; a spent deadline or
    timeout always stops. A callee that answers fails with invalid_result.
    invalid_items and too_many_items fail before the first iteration.
    An empty array, or an each that reads nothing (blank text and JSON
    null count as nothing), is on_empty's: run
    gives an empty list as body, skip skips the step (its targets write
    nothing), fail fails it with no_items. In a preview, nothing read
    skips (a step that reaches outside gives no output there).
    Instead of pipeline_id, "steps": [<nodes>] beside "settings" on the
    node holds the steps in the loop. They run as a
    called pipeline's and see only ${input.item}, ${input.index}, the
    loop's inputs and what they write: pass a variable as an input row
    {"name": "x", "from": {"in": "vars", "name": "x"}}. No continue or
    upstream inside; steps and a pipeline_id together are refused.
    """,
    "async" => """
    {"type": "async", "id", "settings": {...}}, a node of its own type.
    settings: {"pipeline_id": "<id>",
               "inputs": [<as Call's>],
               "as_client_id": "<id>" (optional: the run is made as the
               client the request signed in as; without one, needed),
               "run_timeout_ms": <1 to 600000, default 10000>,
               "when_full": "fail" | "skip" (default fail),
               "max_parallel": <1 to 1000, optional>,
               "record_runs": true | false (default true)}. Starts the
    pipeline in an exchange of its own and goes on at once; nothing it does
    comes back, its one output is exchange_id. The run sees only the inputs.
    No free slot (the tenant's max_async_runs per node, default 50, or
    max_parallel) fails with async_full, or skips under skip; the
    pipeline metrics count both. Tests and the preview run it in place
    instead (its failure under the step, not failing it).
    Instead of pipeline_id, "steps": [<nodes>] beside "settings" holds the
    steps the run runs, on its own request wherever the step stands: they
    see only the inputs and what they write. No continue or upstream inside.
    Such a run is one execution of this pipeline on the run's exchange,
    marked summary.async_by (step_id, path, the starting exchange_id); its
    failures count as async_failed in the metrics, not as matched or failed.
    """,
    "call" => """
    settings: {"pipeline_id": "<id>",
               "inputs": [{"name": "item_number", "value": "<template>"} |
                          {"name": "who", "from": <location>}
                          (either with "omit_empty": true to pass nothing
                          when the value is empty text, so the called
                          pipeline's default applies)],
               "targets": [<To rows of output body>]}. Runs the called
    pipeline's before, implementation's own steps and after, in that order,
    on the exchange, on this step's side (a continue or upstream in its
    implementation is skipped); its failures are this step's. The inputs
    are resolved here, before the call; the called pipeline reads them as
    {"in": "input", "name": ...}, ${input.<name>}, an input condition and
    Lua's input; an input not passed is missing. A pipeline that declares
    parameters (its "parameters" field) takes only its input parameters
    (kind "input"): passing another name, or an inner parameter, is refused
    when the caller is saved, omitting a required one is
    a warning there, and at run time, before any of its steps runs, an
    omitted optional one gets its default, values are converted to their
    type, and a missing required one, a value that does not convert or an
    undeclared name fails the call with input_error. The called pipeline's
    result, what its return step names or else the default output of its
    last producing step, is this step's body output, only kept without To
    rows; among an implementation's own steps the row {"output": "body",
    "to": {"in": "response_body"}} makes it the response, so an endpoint
    can be one call step; a JSON result written as the whole response body
    makes it application/json. Each call has
    fresh step outputs; neither side reads the other's.
    A called step that reads no body and writes only variables runs in the
    first phase the Call runs in, so a shared pipeline of such steps works
    from a head step and from a choice that waits for the body alike.
    A pipeline another calls cannot be deleted.
    """,
    "throttle" => """
    settings: a throttle container's settings (name, calls, per_ms,
    max_concurrent, max_wait_ms), plus "on_refusal":
    "fail" (default) or "skip_to_after". A step in before only, with an id,
    paired with a "close" step in after (see Throttle and circuit breaker
    above). It takes no on_error but fail.
    """,
    "rate_limit" => """
    settings: "requests" (1..1000000, required) per "per_seconds"
    (1..3600, required), "burst" (1..1000000, default requests) and "key",
    a template counted apart (default "${client.ref}"; never a secret, at
    most 256 bytes; one that resolves empty is a key every such request
    shares). A request-side step: over the rate it fails "rate_limited",
    error.status 429 with Retry-After; a try's catch or on_error may answer
    otherwise. Each step counts apart, per node; a dry run, preview and
    pipeline test count nothing.
    """,
    "circuit_breaker" => """
    settings: a circuit breaker container's settings (name, failures,
    open_ms, trial_calls, on), plus "on_refusal": "fail"
    (default) or "skip_to_after". A step in before only, with an id,
    paired with a "close" step in after. It takes no on_error but fail.
    """,
    "response_cache" => """
    settings: a response cache container's keys (key, ttl, store, wait_ms,
    skip_lookup_when, store_when, limits, response) without type and
    steps, plus "on_miss": "run" (default) or "fail" (fails "cache_miss",
    504). A step in before only, with an id, paired with a "close" step in
    after: a hit skips to after below the Close, a miss runs on and the
    Close keeps the response (see the response cache step above). It
    takes no on_error but fail.
    """,
    "close" => """
    settings: {"of": "<the id of a throttle, circuit_breaker or response_cache step in before>"}.
    At the top level of after only, one per such step, in the reverse order
    of their steps. Gives the turn back / counts the status the
    Implementation answered / keeps the response as it reached it; a
    refused step set to skip_to_after, and a response cache's hit, land
    below it.
    """,
    "return" => """
    settings: {"from": <location>} or {"value": "<template>"}, one of the
    two. Ends a called pipeline's flow: its value is the result of the
    call step that ran it, and no later step runs. In a pipeline no other
    calls it only ends the steps of its side (in before the pivot still
    runs; among implementation's own steps the response is what was
    written) and the save warns.
    """,
    "resource_lookup" => """
    settings: {"resource": "<package>.<resource>", "key": "<template>" or
    <location>, "target": <location>, "default": <template or JSON>}.
    Reads the current tenant's record of a resource (spec 069; e.g.
    finance.vat_code) by its lookup key and writes it as a map (string
    keys, decimals and dates as text) to the target (output value, also
    found). A key with no record, or one resolving to nothing, writes the
    default when "default" is set (null writes nothing), else fails with
    resource_not_found, which a try catches by name; other failures fail
    with resource_error. A save refuses a resource not in this build or one
    without a lookup key; without resources in the licence the step fails
    with resource_error at run time. Example
    {"resource": "finance.vat_code", "key": "${var.vat_code}", "target":
    {"in": "vars", "name": "vat"}}, then ${var.vat.rate}.
    """,
    "store" => """
    settings: {"operation": "get" | "put" | "update" | "delete",
    "store": "<name>", "key": "<template>", ...}, "list" (no key), or
    "invalidate" ({"cache": "<cache id>", "inputs": {...}}, no store or
    key: see the cache container; outputs deleted and key). The tenant's named
    stores, shared by its pipelines and scripts, kept in memory on each
    proxy instance (not shared between instances, empty after a restart).
    get: optional "default" (template or JSON, not written back); a
    missing key without one fails with store_key_not_found. put: "value"
    (template or JSON) or "from" (<location>), "ttl" (seconds, 0 never),
    "if_absent": true fails with store_key_exists when the key is there.
    update (atomic): "mode": "replace" (existing key only), "increment"
    ("by", default 1) or "merge" (an object); "create_if_missing" with
    "initial"; without "ttl" a key keeps its expiry. delete: a missing
    key gives deleted false. list: optional "prefix" (template) and
    "limit" (1-1000, default 100); value is a list of {key, value, age},
    roughly oldest written first, plus count and truncated. Outputs value
    (default), found, age, written, created, deleted, count, truncated,
    through "target" or "targets". Other
    errors: store_value_too_large, store_full (a new key in a full
    persistent store), store_invalid_value, store_type_mismatch; a try
    catches each by name. In a preview writes
    do not happen and the summary says skipped: "dry_run". Examples: a
    per-client counter {"operation": "update", "store": "counters", "key":
    "hits:${client_ip}", "mode": "increment", "create_if_missing": true,
    "initial": 0, "ttl": 3600, "targets": [{"output": "value", "to":
    {"in": "vars", "name": "hits"}}]}; a token kept for later requests
    {"operation": "put", "store": "tokens", "key": "partner", "ttl": 3000,
    "from": {"in": "vars", "name": "login", "path": "access_token"}}, read
    back by a get inside a try whose catch on store_key_not_found fetches
    and puts a new one.
    """,
    "validate" => """
    settings: {"schema": {...}}. Checks the side's body against a JSON
    Schema (2020-12 or draft 7 by its "$schema", none meaning draft 7; also
    2019-09, 6 and 4). On a response, "schemas": {"200": {...}, "4XX":
    {...}, "default": {...}} may replace "schema": the exact status wins
    over its class, a class over default, and a status none covers is not
    checked. {"$ref": "registry:<name>"} anywhere in a schema names a
    stored schema (list_schemas, save_schema); a save refuses a name the
    tenant has none of. It fails with type validation (error.status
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
    "validate_api" => """
    settings: {"api_definition": "<name>"}. Checks the side's message against
    one of the tenant's API definitions (list_api_definitions); a save
    refuses a name the tenant has none of. In Before: the operation the
    method and path reach under the definition's base path (none: status
    404, the path there but not the method: 405), then its path, query,
    header and cookie parameters, its Content-Type (on the head) and its body. In After: that the
    definition gives a response for the status (exact, then 2XX, then
    default), its declared headers and its body; a response to a request
    the definition does not describe is not checked, and neither is a body
    the response's definition gives no content for (the execution summary
    says body_unchecked): add content to the definition to check it. A
    request sent without a body counts as an empty one. Each part is checked
    unless set to false: "path", "query", "headers", "cookies", "body" on a request,
    "status", "headers", "body" on a response. It fails with type
    validation (error.status 400 on a request, 404/405 as above, 502 on a
    response). A definition a step names cannot be deleted or renamed.
    Which version it checks against: see serve_api. Optional: "on_invalid": "fail" (default) |
    "continue" and a To list, "targets": [{"output": "valid" | "errors",
    "to": <location>}...], as for validate. Drift counts the body and
    responses the step checks as agreeing with that definition.
    """,
    "serve_api" => """
    settings: {"api_definition": "<name>", "format": "json" | "yaml"}.
    Answers the request with one of the tenant's API definitions
    (list_api_definitions): its whole OpenAPI document with every registry
    schema it refers to under components.schemas and its base path as
    servers, status 200, Content-Type application/json (default) or
    application/yaml. Before only: it answers instead of the upstream. Put
    it in a pipeline at a path such as /openapi.json, under the sign-in the
    document should have. A save refuses a name the tenant has none of; a
    definition a step names cannot be deleted or renamed. Drift does not
    list the pipeline as undocumented.
    Version (here and in validate_api): name the API and give no version.
    Live traffic reads its Active version (make_api_definition_version_active;
    under release control the one the active pipeline release recorded),
    traffic in an environment that follows saves and pipeline tests the
    stored draft. A pipeline release
    is refused while a step names an API with no Active version.
    "api_definition_version" is a rare override pinning one step: an exact
    release or a range ("^1.4"); "draft" is refused by a release.
    """,
    "api_docs" => """
    settings: {"api_definitions": ["<name>"...] (none for every one),
               "api_definitions_version": "^1" | "draft" (none: newest release),
               "try_it_out": false, "title": "<page title>"}. Answers the
    request with an HTML page of browsable API docs for the tenant's API
    definitions (list_api_definitions), their examples included. On a path
    under a definition's base path, on one of its hosts, it shows that one;
    elsewhere all of them with a picker (?api=<name> picks the first). The
    page loads its files from its own path with ?alternera-api-docs=<file>,
    so match the pipeline with GET and "starts with /docs" or "equals
    without query". Before only: it answers instead of the upstream. A save
    refuses a listed name the tenant has none of, or one with no release
    when no version is given; a listed definition cannot be deleted or
    renamed.
    """,
    "anypoint_mq" => """
    settings: {"operation": "publish|consume|ack|nack", "destination": "<queue>",
               "as_client_id": "<id>", "broker_url", "organization_id",
               "environment_id" (usually from a configuration step's plugins key)}.
    publish takes source, message_id, message_group_id, delivery_delay_ms,
    properties [{name, value}]; consume polling_time_ms, batch_size,
    lock_ttl_ms, when_empty (return|continue), ack (manual|immediate); ack and
    nack message_id and lock_id. A queue consumer runs from a continuous
    schedule: consume, then a for_each over its messages output ending in an
    ack. The token comes from the tenant's auth profile for the broker host.
    """,
    "sqs" => """
    settings: {"operation": "send|receive|delete|release|counts",
               "queue_url": "https://sqs.<region>.amazonaws.com/<account>/<queue>",
               "as_client_id": "<id>", "access_key_id": "{{VAR}}",
               "secret_access_key": "{{secret.NAME}}" (exactly one reference),
               "region" (from an AWS queue URL when left out)}; the key pair
    usually from a configuration step's plugins key. send takes source,
    message_group_id, deduplication_id, delay_s, attributes [{name,
    value}]; receive max_messages, wait_time_s, visibility_timeout_s,
    when_empty (return|continue), delete (manual|immediate); delete and
    release receipt_handle, release also visibility_timeout_s or delay
    (a template giving the seconds). A queue consumer runs from a
    continuous schedule: receive, then a for_each over its messages output
    ending in a delete of ${input.item.receipt_handle}.
    counts takes nothing more and outputs waiting, in_flight and delayed
    (integers). Each operation takes To rows only of
    its own outputs: send message_id, receive messages|message|count,
    every one status.
    """,
    "camel" => """
    settings: {"host": "<the tenant's host>", "route": "<name>",
               "definition": "<YAML of route: entries, a beans: entry>" (optional),
               "inputs": [{"name": ..., "value": "<template>", "as": "field|header|property"}],
               "source": <location> (send a body in place of the inputs object),
               "targets": [{"output": "body|headers", "to": <location>}]}
    Calls the host's route whose from is direct:<route>, or with
    "definition" the entry route of routes written in the step (only on a
    host whose written_routes allow it; the document is Camel's text, not
    a template: its ${...} is Camel's simple language, and only
    {{NAME}} and {{secret.NAME}} are filled in). Inputs reach the route as
    ${body[name]}, ${header.name} or ${exchangeProperty.name}; a SQL value
    goes as a parameter, :#name, never ${...} in the query. A connection
    picked as the call runs, #erp_${header.company}, needs a toD and a
    bean pattern erp_* in the host's rules. The route's body is the answer;
    the headers it leaves are the headers output. Errors: unavailable (no
    such host), operation_failed (the route threw, or the check refused
    the document), timeout; a route fails on purpose with the exchange
    property AlterneraErrorType (and AlterneraErrorMessage,
    AlterneraErrorStatus). camel_describe_host lists hosts, components and a
    database's tables and procedures; camel_check_route checks a document.
    """,
    "request" => """
    settings: {"method": "GET", "url": "https://host/path?q=${var.q}",
               "headers": [{"name": ..., "value": "<template>"}],
               "source": <location> (the body sent; optional),
               "targets": [{"output": "body|status|headers", "key": "<header, for headers>",
                            "to": <location>}...],
               "as_client_id": "<id>",
               "success_statuses": ["2xx"], "follow_redirects": false,
               "authorize": false,
               "retry": {"max_attempts": 1..5, "delay_ms": 0..10000,
                         "backoff": "none|linear|exponential",
                         "on": ["5xx", "409", "500-504", "connection", "timeout", "unavailable", "tls"],
                         "when": {"path": "$.error.code", "operator": "equals|contains|regex",
                                  "values": ["LOCKED"]} (optional),
                         "attempt_timeout_ms": 1..600000 (optional)}}
    Calls an HTTP(S) service through the forward side as the client
    and writes what it returned where its "targets" rows say (the To
    list; describe_pipelines lists each plugin's outputs): "body" (as it
    came to a whole body, as JSON to a JSON path or a variable; one row at
    most), "status" (the final status, to a variable or response_status)
    and "headers" (with "key" one header by name, to a variable or one
    header; without a key all of them as an object of lower-case names,
    to a variable). No row: the call is made and its response only kept,
    in every section; to answer with it among implementation's own steps,
    rows write body to response_body, status to response_status and the
    content-type header to a response header. No two rows to
    one variable or header. A gzip or deflate body is decoded first;
    another coding fails with unsupported_encoding. A single "target": <location> still works as one body row
    (never beside "targets"). A variable a headers row writes is redacted
    and masked as that header. The URL's scheme, host and
    port are fixed; only the path and query take templates (each value
    percent-encoded, a ${path.<name>} value its / too, a . or .. segment
    refused). The client must be
    the tenant's, active, with pipelines_may_act_as granted
    (update_client); forward-side pipelines matched on the service's
    host and that user add its credentials. With "authorize": true the call
    carries the token of the tenant's auth profile for its URL (the profile
    a replay to that URL uses) in its Authorization header; a 401 gets one
    more call with a token fetched then, a second 401 is http_status; no
    profile or no token fails with auth_failed and sends nothing; the call
    is recorded with its credentials redacted. Errors: http_status (a status
    not in success_statuses; error.status is it), blocked, connection,
    tls, timeout, unavailable, forward_pipeline_failed, not_found (grant
    removed), depth_exceeded, invalid_request, auth_failed. Attempts share
    the step's timeout_ms; attempt_timeout_ms cuts a held one off for a
    retry. "Once more, only on error code LOCKED" is max_attempts 2, on
    ["4xx", "5xx"] and when; list one status (409) only when it is known.
    Every attempt and redirect is an exchange of its own;
    search_http_proxy_logs takes parent_exchange_id to list a call's, and
    trace_id for the whole chain (the client's and its calls at any depth). A whole-body source held on disk is sent from the file; a
    source with a JSON path reads at most #{div(Defaults.in_memory_hold_max_bytes(), 1_048_576)} MiB (else invalid_source).
    """
  }

  @doc "The plugins with notes of their own (the rest are listed from the catalogue)."
  @spec noted_plugins() :: [String.t()]
  def noted_plugins, do: Map.keys(@plugin_notes)

  @doc """
  How an agent works on a pipeline together with the people editing it:
  the text `join_editing_session` describes the editing tools with. The
  field lists come from `Editing.Document`, which refuses any other.
  """
  @spec editing() :: String.t()
  def editing do
    """
    A pipeline open in the editor has one set of unsaved edits; people in the browser and agents over MCP make
    them at the same time and see each other's changes. Nothing is locked:
    when two clients change the same field, the later change wins. The edits
    are kept until someone saves or discards them; saving changes the
    pipeline itself, as one new version.

    1. list_editing_sessions shows what people have open.
    2. join_editing_session (pipeline_id, or none for a new pipeline;
       watch: true to only read; text: true for YAML text in place of
       the document) returns a token and the edits: document, rev, errors,
       changes (against the saved pipeline, with who), activity, participants.
       Change the text and pass it whole to apply_editing_text; the
       operations below are for what the text cannot say.
    3. Before a change that takes you a while, focus_editing_session
       (token, node, field, note: "translating the output") tells the
       people where you are and what you are doing; they see it until your
       change lands.
    4. apply_editing_ops (token, ops, base_rev: the rev you last saw)
       applies each operation on its own: applied, gone (removed in the
       meantime) or invalid with a reason. It also returns "others": what
       other participants did after base_rev. Apply them to your copy, or join
       again when the result carries a snapshot instead.
       apply_editing_text also returns "tests", the pipeline's tests on
       the unsaved edits (after ops: get_editing_changes tests: true). Fix or
       report any you broke.
    5. get_editing_changes (token, since_rev) returns what changed after
       since_rev: call it before each decision; every call keeps you in
       the editor for five minutes.
    6. Before saving, preview_editing_draft (token, exchange_id optional:
       the linked exchange by default) runs the edits as they stand against
       a recorded exchange and shows what it does, as preview_pipeline
       does for a saved pipeline; preview_editing_draft_outcomes shows only
       the match and each step's outcome, without recorded values.
    7. commit_editing_session saves the edits as the pipeline (refused as
       base_moved when it was saved outside the editor meanwhile: get the changes,
       decide, and commit again or tell the people). Then
       leave_editing_session.

    update_pipeline is refused with editing_session_open while people are
    in a pipeline's editor: join them instead, or pass force: true to write
    over their edits (they are told the pipeline changed).

    #### Operations
    Each operation is a JSON object with a "type". Steps and containers
    are addressed by their "id"; branches, catches and conditions by the
    "_eid" the document gives them. A list is "before", "implementation",
    "after", "on_error", "<choice id>/branches/<branch _eid>",
    "<choice id>/otherwise", "<try id>/steps",
    "<try id>/catches/<catch _eid>", "<cache id>/steps" or "<throttle or
    circuit breaker id>/steps".
    - insert_node: list, index, node (a step or container as in the
      pipeline format; an id is given if it has none)
    - remove_node: id
    - move_node: id, list, index
    - set_node: id, field (#{Enum.join(Document.node_fields(), ", ")}), value
    - set_settings: id, settings (the step's whole settings object)
    - add_branch / remove_branch: id (the choice), branch;
      move_branch: id, branch, index (its place among the branches once
      moved; the first branch whose conditions hold runs);
      set_branch: id, branch, field (#{Enum.join(Document.branch_fields(), ", ")}), value
    - add_otherwise / remove_otherwise: id
    - add_catch / remove_catch: id (the try), catch;
      set_catch: id, catch, field (#{Enum.join(Document.catch_fields(), ", ")}), value
    - set_cache: id (the cache), field (#{Enum.join(Document.cache_fields(), ", ")}),
      value (null removes it: the default applies; the conditions are a
      whole list, and so is response, the rules object of a cache around
      the Upstream step)
    - set_guard: id (a throttle or circuit breaker), field (a throttle's
      #{Enum.join(Document.guard_fields(:throttle), ", ")}; a breaker's
      #{Enum.join(Document.guard_fields(:circuit_breaker), ", ")}), value (null
      removes it: the default applies)
    - add_condition: owner ("match", a branch _eid or a catch _eid),
      condition; remove_condition: id; set_condition: id, field, value
    - set_meta: field (#{Enum.join(Document.meta_fields(), ", ")}), value
    - set_label: key, value; remove_label: key
    - set_parameters: parameters, set_context: context (each the whole
      declaration, as in the pipeline format)
    - set_linked_exchange: exchange_id (or null)

    Example: add a Script step at the end of Before and set a step's
    settings:
    [{"type": "insert_node", "list": "before", "index": 99,
      "node": {"plugin": "script", "settings": {"source": "return req.body"}}},
     {"type": "set_settings", "id": "tag",
      "settings": {"rewrites": [{"type": "headers", "set": {"x-tag": "1"}}]}}]
    """
  end

  @doc """
  The guide as `get_pipeline_guide` returns it for `topic`:

    * nil — the core: the opening, "The sections" (what a pipeline and a
      node are) and an index of the other topics, so a model reads a few
      thousand tokens first and fetches only the part it needs;
    * `"all"` — the whole format (`format/0`), about 75 KB. Accepted
      but named nowhere a model reads (the index, the tool's description,
      the list of topics in an error): a model told of it read the whole
      of it for a one-step change, five times the core;
    * `"recipes"` — whole pipelines with a passing test, and an index of
      the others (`recipes/0`);
    * `"recipe:<slug>"` — one recipe (`RecipeIndex.text/1`);
    * `"large-bodies"` — when a script streams a body, with a recipe
      (`large_bodies/0`);
    * `"migrate"` — the migration guides, one line each
      (`Assistant.MigrationGuides.index/1`), and `"migrate:<slug>"` one
      guide;
    * a topic's slug (`topics/0`) — that part;
    * a plugin's id — that plugin's entry, and for `script` the Lua brief
      (`brief/0` on the Script plugin).

  Answers `{:error, message}` naming the topics for any other.
  """
  @spec guide(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def guide(topic) when topic in [nil, ""], do: {:ok, core()}
  def guide("all"), do: {:ok, format()}
  def guide("recipe:" <> _slug = topic), do: guide(topic, nil, nil)
  def guide("migrate" <> _slug = topic), do: guide(topic, nil, nil)

  def guide(topic) when is_binary(topic) do
    slug = topic |> String.trim() |> String.downcase()

    case shipped_answer(slug, &topics/0) do
      text when is_binary(text) ->
        {:ok, text}

      nil ->
        {:error,
         "There is no topic #{inspect(topic)}. Topics: " <>
           Enum.map_join(topics(), ", ", &elem(&1, 0)) <>
           ", or a plugin id: " <>
           Enum.join(plugin_ids(), ", ") <>
           ", or migrate:<slug> for a migration guide (topic migrate lists them)" <>
           ". An installed plugin outside these has no notes here: call " <>
           "describe_pipelines with plugin set to its id."}
    end
  end

  @doc """
  `guide/1`'s text for each of `slugs` (lower case: a topic's slug,
  `"plugins"`, `"large-bodies"`, a plugin's id), by slug, nil for a slug
  that is none of them. The topics are cut from one `format/0`: a caller
  that reads many (`Mcp.ContextReport` measures every one) asks this once
  instead of `guide/1` per topic, which builds the whole format each time
  to find the one.
  """
  @spec shipped_topics([String.t()]) :: %{String.t() => String.t() | nil}
  def shipped_topics(slugs) do
    topics = topics()
    Map.new(slugs, &{&1, shipped_answer(&1, fn -> topics end)})
  end

  # `guide/1`'s answer for a slug, nil for none; `topics` gives `topics/0`,
  # asked only when the slug is none of the fixed ones.
  defp shipped_answer(slug, topics) do
    cond do
      slug == "plugins" ->
        plugin_index()

      slug == "recipes" ->
        recipes()

      slug in ["large-bodies", "large_bodies"] ->
        large_bodies()

      found = Enum.find(topics.(), &(elem(&1, 0) == slug)) ->
        elem(found, 2)

      plugin = shipped_plugin(slug) ->
        plugin_topic(plugin, slug)

      true ->
        nil
    end
  end

  @doc """
  `guide/1` for `topic`, or with a `query` (words saying the change) and
  no topic or topic `recipes`: the three recipes that fit it best, each
  as its index line, to read with topic `recipe:<slug>`, and after them
  the migration guides that fit it (`MigrationGuides.search/3`), to read
  with topic `migrate:<slug>`.
  """
  @spec guide(String.t() | nil, String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def guide(topic, query), do: guide(topic, query, nil)

  @doc """
  `guide/2` in a tenant: the recipes topic, topic `recipe:<slug>` and a
  query take the tenant's own recipes too (`RecipeIndex`, slugs
  `tenant/<slug>`), and the core and every topic are served as the tenant
  edited them (`Assistant.ContextOverrides`, parts `guide:core` and
  `guide:<topic>`, `part/1`). A plugin's topic ends with the tenant's
  note for the plugin under "In this tenant" (`Assistant.PluginNotes`),
  after the shipped text or the tenant's override of it, and the core's
  index marks each plugin with a note "(has notes for this tenant)". What
  `get_pipeline_guide` answers.
  """
  @spec guide(String.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def guide(topic, query, tenant_id) when is_binary(tenant_id) do
    part = part(topic, query)

    cond do
      # The core is never off: it is the guide's index.
      is_binary(part) and part != "guide:core" and
          not ContextOverrides.enabled?(tenant_id, part) ->
        {:error,
         "Topic #{inspect(topic)} is turned off in this tenant. Call get_pipeline_guide " <>
           "without a topic for the topics there are."}

      part == "guide:core" ->
        # Without an edit of its own, the core's index leaves out the
        # topics the tenant turned off and marks the plugins it has notes
        # for; an edited core is served as written, with a line naming
        # those plugins after it.
        off = ContextOverrides.disabled_names(tenant_id, "guide:")
        noted = noted_plugins(tenant_id, off)

        case ContextOverrides.get(tenant_id, part) do
          nil -> {:ok, core(off, noted)}
          %{text: text} -> {:ok, text <> noted_line(noted)}
        end

      true ->
        case {shipped_guide(topic, query, tenant_id), part} do
          {{:ok, text}, part} when is_binary(part) ->
            {:ok, ContextOverrides.text(tenant_id, part, text) <> note_block(tenant_id, part)}

          {answer, _not_a_part} ->
            answer
        end
    end
  end

  def guide(topic, query, tenant_id), do: shipped_guide(topic, query, tenant_id)

  @doc """
  What the tenant's note adds to the topic of part `part`
  (`Assistant.PluginNotes.block/1`): the note of an installed plugin
  whose topic it is, nothing for any other part.
  """
  @spec note_block(String.t() | nil, String.t() | nil) :: String.t()
  def note_block(tenant_id, "guide:" <> id) when is_binary(tenant_id) do
    if shipped_plugin(id),
      do: PluginNotes.block(ContextOverrides.plugin_note(tenant_id, id)),
      else: ""
  end

  def note_block(_tenant_id, _part), do: ""

  @doc """
  The bytes the plugin's topic, as the tenant reads it without the note
  (shipped or its override), leaves for the tenant's note on it in the
  `guide_topic` budget (`Assistant.PluginNotes.room/1`). A plugin not
  installed here has no topic: its note may take the whole room.
  """
  @spec note_room(String.t() | nil, String.t()) :: non_neg_integer()
  def note_room(tenant_id, plugin_id) do
    case shipped_plugin(plugin_id) do
      nil ->
        PluginNotes.room(0)

      plugin ->
        shipped = plugin_topic(plugin, plugin_id)

        PluginNotes.room(
          byte_size(ContextOverrides.text(tenant_id, "guide:" <> plugin_id, shipped))
        )
    end
  end

  # The installed plugins the tenant has notes for, without those whose
  # topic it turned off.
  defp noted_plugins(tenant_id, off) do
    notes = ContextOverrides.plugin_notes(tenant_id)

    plugin_ids()
    |> Enum.filter(&Map.has_key?(notes, &1))
    |> Enum.reject(&MapSet.member?(off, &1))
    |> MapSet.new()
  end

  defp noted_line(noted) do
    if Enum.empty?(noted),
      do: "",
      else:
        "\nPlugins with notes for this tenant (read their topic): " <>
          Enum.join(Enum.sort(noted), ", ") <> "\n"
  end

  @doc """
  The part (`Assistant.ContextOverrides`) a tenant may edit `topic` as:
  `guide:core` for none, `guide:<slug>` for a topic, a plugin's id or
  `large-bodies`; nil for a query, the recipes (edited on the Recipes
  sub-tab) and the whole format.
  """
  @spec part(String.t() | nil, String.t() | nil) :: String.t() | nil
  def part(topic, query) when query not in [nil, ""] and topic in [nil, "", "recipes"], do: nil
  def part(topic, _query) when topic in [nil, ""], do: "guide:core"

  def part(topic, _query) do
    case topic |> String.trim() |> String.downcase() do
      "all" -> nil
      "recipes" -> nil
      "recipe:" <> _slug -> nil
      # A migration guide is edited and turned off as one
      # (`MigrationGuides.part/1`), not as a guide topic.
      "migrate" <> _slug -> nil
      "large_bodies" -> "guide:large-bodies"
      # Any other topic, including one that `topic_or_recipe/2` serves as a
      # recipe by its slug (`tenant/x`, `throttle/y`). Such a key fails
      # `ContextOverride.Part`, so no override row can carry it and the
      # lookup finds none: the recipe is served as it is.
      slug -> "guide:" <> slug
    end
  end

  defp shipped_guide("recipe:" <> slug, _query, tenant_id) do
    case RecipeIndex.fetch(slug |> String.trim() |> String.downcase(), tenant_id) do
      nil ->
        {:error,
         "There is no recipe #{inspect(slug)}. Recipes: " <>
           Enum.map_join(RecipeIndex.entries(), ", ", & &1.slug) <>
           tenant_named(tenant_id) <> "."}

      entry ->
        {:ok, RecipeIndex.text(entry)}
    end
  end

  defp shipped_guide("migrate:" <> slug, _query, tenant_id) do
    case MigrationGuides.fetch(slug, tenant_id) do
      # The guides that are on, named in the error: a model that guessed a
      # slug from the platform's name ("migrate:portico") reads the one
      # that fits here, not on a second call.
      nil ->
        {:error,
         "There is no migration guide #{inspect(slug)}" <>
           if(tenant_id, do: " in this tenant", else: "") <>
           ". The migration guides:\n" <>
           Enum.map_join(MigrationGuides.candidates(tenant_id), "\n", &MigrationGuides.line/1)}

      entry ->
        {:ok, MigrationGuides.serve(entry)}
    end
  end

  defp shipped_guide("migrate", _query, tenant_id), do: {:ok, MigrationGuides.index(tenant_id)}

  defp shipped_guide(topic, query, tenant_id) when query in [nil, ""] do
    if topic |> to_string() |> String.trim() |> String.downcase() == "recipes",
      do: {:ok, recipes(tenant_id)},
      else: topic_or_recipe(topic, tenant_id)
  end

  defp shipped_guide(topic, query, tenant_id) when topic in [nil, "", "recipes"] do
    recipes =
      case RecipeIndex.search(query, tenant_id: tenant_id) do
        [] ->
          "No recipe fits #{inspect(query)}. Read topic recipes for the list, or the " <>
            "topic of the plugin the change needs.\n"

        found ->
          "Recipes that may fit, best first; read one with topic recipe:<slug>:\n" <>
            Enum.map_join(found, "\n", &RecipeIndex.line/1) <> "\n"
      end

    {:ok, recipes <> migration_results(query, tenant_id)}
  end

  defp shipped_guide(topic, _query, tenant_id), do: topic_or_recipe(topic, tenant_id)

  # A migration guide for the platform the query names: read it before
  # the recipes, since it says which recipe each piece maps to.
  defp migration_results(query, tenant_id) do
    case MigrationGuides.search(query, tenant_id) do
      [] ->
        ""

      found ->
        "A migration guide exists for this: read it first with topic migrate:<slug>:\n" <>
          Enum.map_join(found, "\n", &MigrationGuides.line/1) <> "\n"
    end
  end

  # A topic that is no topic but a recipe's slug, bare or with its
  # `tenant/` or `<plugin id>/`, serves that recipe: a model asked for
  # `tenant/<slug>` without the `recipe:` and, told there was no such
  # topic, wrote the pipeline from the guide instead (eval, 2026-11-08).
  defp topic_or_recipe(topic, tenant_id) do
    with {:error, message} <- guide(topic),
         nil <- RecipeIndex.fetch(topic |> String.trim() |> String.downcase(), tenant_id) do
      {:error, message}
    else
      {:ok, text} -> {:ok, text}
      entry -> {:ok, RecipeIndex.text(entry)}
    end
  end

  # The tenant's slugs are not listed in an error: a tenant may keep 200.
  defp tenant_named(tenant_id) do
    case RecipeIndex.tenant_entries(tenant_id) do
      [] -> ""
      entries -> ", and #{length(entries)} of this tenant's (find them with a query)"
    end
  end

  @doc """
  The guide's topics after its opening, in order: `{slug, title, text}`,
  one per `####` heading of `format/0`, the slug from the title (`The
  sections` is `sections`, `Conditions (array of objects)` is `conditions`).
  """
  @spec topics() :: [{String.t(), String.t(), String.t()}]
  def topics do
    format()
    |> String.split(~r/^(?=#### )/m)
    |> tl()
    |> Enum.map(fn text ->
      title = text |> String.split("\n", parts: 2) |> hd() |> String.trim_leading("#### ")
      {slug(title), title, text}
    end)
  end

  defp slug(title) do
    title
    |> String.split(" (", parts: 2)
    |> hd()
    |> String.downcase()
    |> String.replace_prefix("the ", "")
    |> String.replace(~r/[^a-z0-9]+/, "_")
  end

  # The core, its index without the topics in `off` (slugs, plugin ids and
  # `large-bodies` a tenant turned off). The shipped core, what an edit is
  # compared against, is `core/0`: the index whole.
  defp core(off \\ MapSet.new(), noted \\ MapSet.new()) do
    [opening, sections | _rest] = String.split(format(), ~r/^(?=#### )/m)

    index =
      topics()
      |> tl()
      |> Enum.reject(fn {slug, _title, _text} -> MapSet.member?(off, slug) end)
      |> Enum.map_join("\n", fn {slug, title, text} ->
        "- #{slug}: #{title} (#{div(byte_size(text), 1024) + 1} KB)"
      end)

    large_bodies =
      if MapSet.member?(off, "large-bodies"),
        do: "",
        else: "- large-bodies: when a script streams a body, with a recipe\n"

    plugin_ids =
      plugin_ids()
      |> Enum.reject(&MapSet.member?(off, &1))
      |> Enum.map(
        &if(MapSet.member?(noted, &1), do: &1 <> " (has notes for this tenant)", else: &1)
      )

    opening <>
      sections <>
      """

      #### Which step for which change
      First find a recipe: get_pipeline_guide with query (a few words of the
      change) names the recipes that fit, whole pipelines with a passing test;
      read one with topic recipe:<slug> and copy it.
      Otherwise take the first that fits; a script is for what none of the others can do.
      - set a header, query parameter, variable, body field or status to a
        value, or copy one place to another: set, as in
        {"plugin": "set", "settings": {"values": [{"to": {"in": "request_headers",
        "name": "X-Env"}, "value": "staging"}]}}
      - rename or remove a header, change the path, host or protocol: rewrite
      - change a JSON or XML body with fixed actions: transform
      - answer without the upstream: respond; fail with an error: fail
      - anything else (a value computed from several places, a body
        rebuilt): script
      Read the chosen plugin's topic before you write its step.

      #### More topics
      This is the core of the format. Call get_pipeline_guide with topic set
      to one of these for its part; ask only for what the change needs:
      - recipes: whole pipelines with their tests, to copy, and an index of more (#{div(byte_size(recipes()), 1024) + 1} KB)
      #{large_bodies}- migrate: guides for an integration from another platform (its pieces
        mapped onto these, the recipes to copy, what has no equivalent); a query
        naming the platform finds one
      #{index}
      - a plugin id, for that plugin's settings and notes: #{Enum.join(plugin_ids, ", ")}
        (topic "script" adds a brief of the Lua its steps run)
      """
  end

  defp plugin_ids, do: Enum.map(StepKinds.shipped(), &StepKinds.meta(&1).id)

  defp shipped_plugin(id), do: Enum.find(StepKinds.shipped(), &(StepKinds.meta(&1).id == id))

  defp plugin_index do
    "#### Plugins\n" <>
      Enum.map_join(StepKinds.shipped(), "\n", fn plugin ->
        meta = StepKinds.meta(plugin)
        "- #{meta.id}: #{meta.description}"
      end) <>
      "\nCall get_pipeline_guide with a plugin's id as the topic for its settings and notes.\n"
  end

  # A plugin may carry a brief for a model writing its steps (`brief/0`,
  # optional): the Script plugin's is the Lua it runs. One from another
  # package carries its notes as its guide (`guide/0`, from `use
  # Alternera.Plugin, guide: "…"`), served after the catalogue's entry.
  defp plugin_topic(plugin, _id) do
    Code.ensure_loaded(plugin)

    brief = if function_exported?(plugin, :brief, 0), do: plugin.brief()
    guide = if function_exported?(plugin, :guide, 0), do: plugin.guide()

    [plugin(plugin), brief, guide]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map_join("\n", &String.trim_trailing/1)
  end

  @doc "The pipeline format, as the MCP tool `get_pipeline_guide` returns it."
  @spec format() :: String.t()
  def format do
    """
    A pipeline matches requests by host pattern and conditions, then runs
    its steps. Matched pipelines nest by priority (lower first, outermost).
    Call describe_pipelines with a plugin's id for its settings as data,
    and validate_pipeline to check a pipeline before saving it.

    #### The sections
    A pipeline's steps are in three lists of nodes, "before",
    "implementation" and "after", plus "on_error" (run when an error no try
    caught reaches the pipeline, in the phase it happened in). Before runs
    on the request. Implementation says where the response comes from:
    either one pivot step, {"type": "continue"} (run
    the next matched pipeline, then the upstream; the proxy's 404 on a site
    with no upstream) or {"type": "upstream"} (call the site's upstream
    now, skipping inner pipelines; refused on a site with no upstream),
    optionally alone in a try whose catches handle what fails
    behind it; or the pipeline's own nodes, which make the response: what
    they write to response_status, response_headers and response_body,
    else a script's own result; a request or call step makes the response
    only through To rows to it; nothing written fails with
    no_response. A pivot stands nowhere else. A pipeline whose
    implementation is upstream or its own nodes ends the matched set.
    After runs on the response, whatever made it, inner pipelines' after
    before outer ones'. Response targets are allowed in implementation's
    own nodes and in after, not in before. A step's side is its section:
    settings carry no "direction". A node is a step:
    {"plugin": "<plugin id>", "settings": {...}, "id": "<step id>",
    "description": "<text>", "enabled": false, "on_error": "continue",
    "timeout_ms": 2000}, a typed step, {"type": "for_each" | "async" | "continue" |
    "upstream", ...}, or a container:
    {"type": "choice", "branches": [{"when": [<condition>...], "steps": [<node>...]}],
     "otherwise": [<node>...]} runs the first branch whose conditions hold
    (after a body step it waits for the body, so it sees the variables body
    steps wrote; no Rewrite or Configuration inside such a choice; a step
    that reads no body and writes only variables, a Script, Transform or
    Request, runs there in the body phase);
    {"type": "try", "steps": [<node>...], "catches": [{"errors": ["timeout", ...],
     "when": [<condition>...], "steps": [<node>...], "then": "continue|propagate"}]}
    runs the first catch that matches a failure in its steps;
    an around runs its steps in the plugin it names:
    {"type": "around", "plugin": "response_cache",
     "settings": {"key": "${method} ${path}?${query}", "ttl": 300,
      "store": "<name>", "skip_lookup_when": [<condition>...],
      "store_when": [<condition>...], "wait_ms": 5000,
      "limits": {"max_entries": n, "max_value_bytes": n, "max_bytes": n}},
     "steps": [<node>...]}
    runs its steps on a miss and keeps what they did (headers set or
    removed, variables, step outputs, a body they changed, a Respond or
    Return); a hit replays that without running them, as edits, so the
    exchange's own headers stay. Every setting is optional. The key
    is a template of ${method}, ${path}, ${query}, ${host}, ${port},
    ${scheme}, ${client_ip},
    ${header.<name>}, ${var.<name>}, ${steps.<id>.<output>},
    ${input.<name>}, ${path.<name>} and ${body} (which makes the cache wait
    for the body); a part that does not resolve (a variable no step set,
    a header not sent) bypasses the cache. In a value, the key's own
    characters and % are written as %XX, and two parts need text between
    them, so two different requests never share a key. Without "store" the entries are
    the container's own, dropped when the pipeline's steps change; with
    one they live in that tenant-wide store under "$cache/<cache id>/<key>",
    shared by a cache with the same id in another pipeline and by no other
    cache, Store step or script (those cannot write "$cache/" keys). skip_lookup_when runs the
    steps and refreshes the entry; store_when (checked after the steps)
    false stores nothing; a failure is never stored and goes on as it
    would. Misses of the same key at once wait up to wait_ms for the first
    to fill it. Its outputs: ${steps.<cache id>.status} (hit, miss or
    bypass), .key, .age (on a hit), .reason (on a bypass). A cache holds
    no continue. With upstream as its only step, alone in implementation
    (or alone in a try there), it is a response cache, keyed by default on
    "${method} ${scheme} ${host} ${port} ${path}?${query}": a GET or HEAD whose
    key (with the request's Accept-Encoding added) holds a stored response
    is answered from it with Age, the upstream not called, and before and
    after still run; on a miss the upstream's response is kept, as it
    came, when its status is in "response": {"statuses": [...]} (default
    200, 203, 204, 301, 404, 410), it has no Set-Cookie
    ("allow_set_cookie"), the request had no Authorization
    ("cache_authorized"), it is not a 206 or an event stream, and its body
    ends cleanly within the body limit ("limits": {"max_body_bytes": n},
    never above the tenant's cache_max_body_bytes, 50 MiB by default); the
    body still streams to the client, and a copy past "limits":
    {"spill_threshold_bytes": n} (else the tenant's
    cache_spill_threshold_bytes, 256 KiB) is kept in a file. "response":
    {"status_header": true} adds X-Cache-Status. Example, with after
    shaping every hit and miss alike: "implementation": [{"type": "around",
    "plugin": "response_cache", "id": "responses", "settings": {"ttl": 60,
    "response": {"status_header": true}}, "steps": [{"type":
    "upstream"}]}], "after":
    [{"plugin": "rewrite", "settings": {"rewrites": [{"type": "headers",
    "remove": ["Server"]}]}}]; the stored copy is the upstream's, before
    after. Cache-Control, Vary and Expires are not read. Entries are per
    proxy instance, lost on restart. A Store step {"operation":
    "invalidate", "cache": "<cache id>", "inputs": {"path":
    "/rates/${var.cur}"}} removes the entry the
    container would use with those parts in place of the request's (of a
    response cache, the entry of every Accept-Encoding); "cache" may name
    a response_cache step too.
    To cache whatever the rest of the exchange answers (the upstream,
    continue, or the pipeline's own steps), use a step in before:
    {"plugin": "response_cache", "id": "<required>", "settings": {<a
    response cache container's settings>, "on_miss":
    "run" | "fail"}}, paired with {"plugin": "close", "id": "<id>-close",
    "settings": {"of": "<its id>"}} at the top level of after, as for a
    throttle step below. A hit answers with the stored response (Age,
    answered_by cache) and skips the implementation and the after steps
    above its Close; the after steps below the Close run on it. A miss runs
    on, and the Close keeps the response as it reached the Close (the
    head as the after steps above it left it; store_when and the response
    rules read that head). No after step that works on the response body
    may stand above the Close (the save refuses it); its key may not read
    the body. Misses of a key at once wait at the step up to wait_ms, and
    a filled entry answers them as a hit. "on_miss": "fail" fails
    "cache_miss" (504 when nothing catches it) instead of running on, and
    waits for no fill. Put it before a throttle or circuit_breaker step
    (the save warns otherwise). A dry run reads entries and never stores.
    {"type": "around", "plugin": "throttle", "settings": {"name": "<shared
     name>", "calls": 25, "per_ms": 5000, "max_concurrent": 5,
     "max_wait_ms": 10000}, "steps": [<node>...]}
    makes the outbound calls of the Request steps inside it, in this
    pipeline and the pipelines they call, take turns: no window of per_ms
    sees more than calls start, at most max_concurrent are out at once,
    and a call that gets no turn within max_wait_ms (default 10000, and
    never past the step's time) fails "throttled" without being sent.
    Every retry and redirect hop is a call and waits its turn (a Request
    step's retry waits out a 429's or 503's Retry-After first); a step that calls nothing holds no turn. It
    needs calls with per_ms, max_concurrent or both.
    {"type": "around", "plugin": "circuit_breaker", "settings": {"name":
     "<shared name>", "failures": 5, "open_ms": 30000, "trial_calls": 1,
     "on": ["5xx", "connection", "timeout"]}, "steps": [<node>...]}
    refuses the outbound calls inside it, "circuit_open", for open_ms after
    failures calls in a row failed (on: #{Enum.join(Guards.failure_kinds(), ", ")};
    default 5xx, connection, timeout), then lets trial_calls through: a
    success closes it, a failure opens it again. Any other answer counts
    as a success; a call a throttle refused counts as neither. Containers
    with the same name share one state across the tenant's pipelines (one
    without a name has its own); the state is per proxy instance, so two
    instances each allow the full limit, and lost on restart. Put the
    breaker outside the throttle, and a try around both to answer
    "throttled" or "circuit_open" (when nothing catches them, 429 and 503,
    each with a Retry-After header saying when to try again).
    Neither holds the Upstream step.
    To guard the whole rest of the exchange rather than calls inside a
    container, use a step in before: {"plugin": "throttle" | "circuit_breaker",
    "id": "<required>", "settings": {<the container's settings>}},
    paired with {"plugin": "close", "id": "<id>-close", "settings": {"of": "<its id>"}}
    at the top level of after. The request waits for its turn at the step
    (or fails "throttled" / "circuit_open" there; with "on_refusal":
    "skip_to_after" in its settings it answers that 429 / 503 with
    Retry-After itself instead, skipping the Implementation and the after
    steps above its Close, and the after steps below the Close run on the
    answer; "fail" is the default); the Close gives the turn
    back and a breaker's Close counts the status the Implementation
    answered, before any after step changed it (an upstream failure
    counts too). Steps before it in before run
    outside the turn; after steps above the Close inside, below it
    outside. Not in a for each or a cache container. One Close per step,
    the Closes in the reverse order of their steps (scopes nest), other
    after steps anywhere between them. Put a breaker step before a
    throttle step (the save warns otherwise).
    Branch, catch and cache conditions use the conditions below (no body conditions) plus
    {"type": "var", "name": "kind", "path": "<optional dot path inside it>", "operator": "#{ops(FlowCheck.var_operators())}", "value": "x"},
    {"type": "step", "id": "<an earlier step's id>", "output": "body", "key" | "path": "<optional>", "operator": ..., "value": ...}
    (an earlier step's output, see Step outputs; a step that did not run is absent),
    {"type": "input", "name": "<input>", "path": "<optional>", "operator": ..., "value": ...}
    (an input of the call the pipeline runs in, or a wrapper's inner parameter after its Continue; absent when not passed, not written and without a default),
    {"type": "context", "name": "<context name>", "path": "<optional>", "operator": ..., "value": ...}
    (a context value this pipeline or one around it wrote; absent when not written),
    {"type": "response_status", "operator": "#{ops(FlowCheck.status_operators())}", "value": "5xx"},
    {"type": "response_header", "name": "content-type", "operator": "#{ops(FlowCheck.var_operators())}", "value": "xml"}
    (on the response side and in On error only; a header condition reads the request) and
    {"type": "error", "name": "#{ops(FlowCheck.error_fields())}", "operator": ..., "value": ...}
    ("outputs" takes a "key": a value the failed step's To rows selected, by
    the variable a row writes; templates read it as ${error.outputs.<key>};
    "step", "request" and "response" take an optional "path" inside them).

    #### Private pipelines
    #{Private.model_guidance()}
    A Call step and pipeline.call both reach a private pipeline, by id or
    by name. The labels are {"host": "<the callers' host>", "path":
    "[private]"} (set_label in a draft); its host_pattern can stay "*". It
    never wraps a pipeline and is never wrapped, and a save does not warn
    that nothing calls it yet.

    #### Errors
    "on_error" on a step is its error policy (not the continue step):
    absent means fail (the failure goes to the nearest try, else On error,
    this pipeline's first and then outward: an On error that does not
    answer passes the error on, one that fails passes its own with the
    original as ${error.cause.type}; a failure in after or in an inner
    pipeline first surfaces at the outer pipeline's pivot, where a try
    around the continue step catches it; when none answers the client
    gets an OData error: {"error": {"code": <type>, "message", "innererror":
    {"request_id", ...}}} with Content-Language: en, or OData's XML <error>
    when the failing message is XML and the client's Accept takes it, or
    the Accept asks for XML alone. Its status is a Fail step's or a script
    fail()'s status (500 without one, or for 1xx, 204, 205, 304), an
    http_status error's upstream 4xx, body_too_large's 413/502, memory_limit's
    503/502 when the proxy had no memory to spare for a body step, else by
    type: 500 for the pipeline's own failures (script_error, crashed,
    invalid_config, unresolved_variable, store errors...), 503 for
    unavailable, 504 for timeout and deadline, 502 for the upstream's
    (connection, tls, http_status 5xx, a plugin's own type).
    Its message is a Fail step's or a script fail()'s message (the client
    reads it, so never
    put an internal reason there), else a fixed sentence; the innermost
    level carries an upstream's own error code and status. The tenant's
    pipeline_error_detail (none, pipeline, full), or the error_detail of a
    Configuration step that ran before the failing step, adds the pipeline
    and step, then the call and the upstream's message; never the
    upstream's body);
    "continue" records the failure and goes
    on with the message as it was. The proxy's own error types:
    #{error_types()}.
    A Fail step may name its own type (a slug). In a catch and On error,
    ${error.type}, ${error.message}, ${error.status}, ${error.target}
    resolve in templates; ${error.answer.status}, ${error.answer.content_type}
    and ${error.answer.body} are the answer the client would get if nothing
    answered (at the tenant's detail level; empty for an upstream failure),
    so a Respond can send it as is (content_type
    ${error.answer.content_type}: JSON or XML by the client's Accept) or a
    Script can change it;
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

    A failure is the pipeline's outcome, in its execution either way; the
    proxy's log records it at the pipeline's "failure_log_level": "off",
    "debug" (default), "info", "warning" or "error". A step that crashed
    is logged as an error whatever it says.

    #### Access block
    "access_groups" (group names) and "access_clients" (client ids)
    say who may run a pipeline once it is picked: a
    client in one of the groups, or named. Anyone else, an anonymous
    client too, is answered 403 with error type "forbidden" before any of
    its steps runs; no On error or catch sees it, and no lower-priority
    pipeline runs instead. Both empty (default): anyone. A condition picks a pipeline; an access block
    refuses, so use it where a miss must not reach another pipeline.
    Under an API definition with access_check on, the API decides
    instead, per operation and before any pipeline runs
    (save_api_definition's scope_holders and the document's security),
    and a pipeline's own block steps aside for its requests: leave it
    empty there.

    #### Tenant variables
    A template may name the tenant's variables: {{NAME}} a plain one,
    {{secret.NAME}} a secret one (each checked against the variable's
    kind).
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
    (0 is the instance's ceiling on a held body, 1 GiB by default, past
    which a body is always refused); the largest among the matched
    pipelines applies. Past
    the tenant's spool threshold a held body is written to disk while the
    steps run; each step still gets it whole, in memory. "over_limit"
    says what the body steps do with a body the proxy cannot hold, over
    the limit or the tenant's cap or for any other reason (body
    transformations off, a coding it cannot decode, an event stream, a
    206): "refuse" (default) fails the first body step the walk reaches
    with body_too_large for a size (413 for a request body, 502 for a
    response body) or body_unavailable otherwise (502), which a catch or
    On error can answer; "bypass" skips the body steps and sends the body
    on untouched; "warn" holds every body whole (never streamed), runs the
    body steps on one over the limit as on any other, lets a larger body a
    step leaves go on, marks each such step's summary "over_limit" and
    raises a tenant notification, while a body it cannot hold for another
    reason is refused as under "refuse"; a body past the instance's ceiling (a limit of 0, or one
    at or above it, holds up to it) is refused whatever over_limit says. A
    message without a
    body (a request without one, HEAD/204/304) is never refused.
    "request_body_index" and "response_body_index" say when a body's JSON
    index, shared by every later JSON path read, is built: "auto"
    (default) at the first path read of a large body or the first path
    write of any body, "always" before the first body step, "off" never
    kept (a write edits through one and drops it); across pipelines always > off > auto. A body step whose working memory passes its limit fails with
    memory_limit. A side whose body steps all stream (a Transform step on
    its own body with only append, prepend and replace) is not held: the
    body passes through as it arrives, re-framed (chunked on HTTP/1.1, no
    content-length on HTTP/2), its outcome "streamed", and the body limit
    and spool threshold do not apply; validate_pipeline's streaming says
    which sides stream.

    #### Step ids and descriptions
    "id" identifies the node in its pipeline ("plugin" is the plugin id).
    It is optional: letters, digits, "-" and "_", starting with a letter
    or digit, at most #{Step.max_id_length()} characters, unique regardless of case across
    all the sections and On error (no "." or space: an id stands in
    ${steps.<id>.<output>}). A node without one gets "<plugin>-<n>" (or "choice-<n>",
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
    "user.id"), "vars" (a variable of this pipeline, by name: letters,
    digits and _, at most 64; also with "path", a dot path inside it:
    read with text read as JSON first, written into the variable, an
    unset one created as an object; a headers row writes a whole
    variable only),
    "response_status", "error" (read only:
    the error a catch or On error handles), "path" (read only, by
    name: a value of the pipeline's path template, see Path templates),
    and "outer" (write only, by name: an Outer pipeline parameter, an inner
    parameter of the pipelines around this one, written whole by a To row;
    each wrapper that declares it, a parameter of kind "inner", reads it as
    "input" after its Continue: After, On error, a catch around the
    Continue; not a variable; an execution's recorded variables, as
    list_pipeline_executions returns them, hold what was written under
    the key "@outer", which no variable name can be), and "context" (by
    name, with an optional "path" when read: a value the pipeline that
    declares it, its "context" field, writes once, whole, from a Before
    step on the request head; read by that pipeline, every pipeline
    entered after it and the pipelines they call, as ${context.<name>} in
    a template, a context condition and Lua's context table (a copy);
    missing in a pipeline entered before it; not a variable; a step's
    outcome lists what it wrote under "context"). "url" (read only: the
    request's URL as it stands at the step, an earlier rewrite included;
    with "name" one of scheme, host, port, path or query, the query string
    without its "?"), "method" (read only: the request's method) and
    "upstream" (read only, "name": "url": where the request will be sent,
    a reverse site's upstream, the URL itself on the forward proxy) read
    the request line; no step writes them. A variable belongs to one
    pipeline on one exchange: set on the request, its own steps read it on
    the response; another pipeline, or a pipeline it calls, has its own and
    never sees it (share a value with context or a parameter, and a save
    refuses a read of a variable no step of the pipeline writes); at most
    #{Location.max_vars()} per pipeline, each as large as the tenant's
    body_inspect_max_bytes as JSON (at least #{Location.max_var_bytes()} bytes), so a variable
    can hold a body; an execution records at most
    #{StepVars.recorded_bytes()} bytes of each value. A
    request step reads and writes the request and the variables; a
    response step reads everything and writes the response and the
    variables. A header or query parameter sent twice reads as its values
    joined with ", ". Content-Length and Transfer-Encoding cannot be
    written.

    #### Step outputs
    Every step leaves what it produced under its id, for the later steps
    of the same pipeline: a request step its body, status and headers
    (the body is kept only when a later step reads it; a request step
    with "targets": [] writes nothing and only keeps them), a script its
    returned value as body and its named outputs as outputs (with
    "targets": [] it too writes nothing and only keeps them; one that
    returns nil still keeps its outputs), a transform
    or map step its result as body, a validate step valid and errors, the
    continue or upstream step the status and headers that came back. A
    later step reads one as a source {"in": "steps", "id": "<step id>",
    "output": "body", "path": "value.0.No"} ("key" for a header or a named
    output: {"in": "steps", "id": "langs", "output": "headers", "key":
    "etag"}), in a template as ${steps.<id>.<output>} or
    ${steps.<id>.<output>.<key or dot path>} (a value that is not text is
    written as JSON, a missing one as nothing), in a "step" condition, and
    in a script as steps["<id>"].body (a table when the body is JSON),
    .status, .headers["etag"], .outputs.<name>; steps is read only and
    steps["<id>"] is nil for a step that did not run. Only steps before
    the reader (before, implementation, after, depth first; on_error sees
    them all) and only of the same pipeline: a save naming any other is
    refused. Step outputs stay in their pipeline; variables share a value
    between pipelines. A value over the variable cap fails its step with
    step_output_too_large. A step that reads a body step's output and
    reads no body itself runs right after that body step, in the body
    phase, when it writes only variables or, in an implementation of own
    steps, the response; any other step on the head that reads a body
    step's output is refused by the save ("reads the output of step <id>,
    which runs in the body phase, but this step runs on the head, before
    it, and would read nothing"). A call step's body output is the called
    pipeline's result; the called pipeline's own step outputs stay in it.

    #### Parameters
    A pipeline's parameters, like a function signature, are declared in
    its "parameters", in order: [{"name", "required": true or false
    (default false), "type": "text" (default), "number", "boolean" or
    "json", "kind": "input" (default) or "inner", "default": what an
    omitted optional one gets, "description"}], at most 32, each name
    once; both kinds are read as input (${input.<name>}, {"in": "input",
    "name": ...}, an input condition, Lua input.<name>), and a step may
    read only declared names. An input parameter is passed by a caller (a
    Call step's inputs, Lua pipeline.call): a caller passing another name
    or an inner parameter is refused at its save, one omitting a required
    one is warned about; at run time defaults are filled and values
    converted before any step runs, and a missing required one fails the
    Call with input_error. A caller writes a value as text, without
    quotes: true or false for a boolean, 3 or 1.5 for a number (a JSON
    true, false or number is stored as that text); a constant (no ${…}
    or {{…}}) the type cannot convert, such as "true" with its quotes, is
    refused at the caller's save. An inner parameter (only on a pipeline whose
    Implementation is a Continue) is filled by the pipelines inside it
    with a To row to {"in": "outer", "name": ...} and read only once the
    pipelines inside have answered (in After, On error, or a catch around
    the Continue), as written or else its default; save refuses an inner
    pipeline writing a name no wrapper around it declares and warns about
    an endpoint that matches and does not fill a required one; at run
    time, when the response comes back from an endpoint that fills any of
    them, a required one missing or of the wrong type fails the Continue
    with input_error before the After runs. Omit or [] to declare nothing
    (any input is passed through).

    #### Context
    The context a pipeline owns is declared in its "context", in order:
    [{"name", "type": "text" (default), "number", "boolean" or "json",
    "description"}], at most 32, each name once, none also a parameter.
    The pipeline writes a name once, with a To row (or a target) to {"in":
    "context", "name": ...} from a Before step on the request head (not
    one that reads the request body), converted to its type; a second
    write of a set name fails the step. Every pipeline entered after it in
    the cascade, the pipelines they call and its own later steps read it
    as ${context.<name>}, {"in": "context", "name": ...} (optional path),
    a context condition and Lua context.<name>; a pipeline entered before
    it reads missing. Save refuses writing an undeclared name, writing
    outside Before, two steps writing one name (two branches of one choice
    may), a read of a name no pipeline of the tenant declares, and a name
    a pipeline around or inside it declares too; it warns about a read no
    pipeline around it (or around a caller) declares. Omit or [] to
    declare none.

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

    #### Path templates
    A path condition with "operator": "template" and a "pattern" of
    literal segments and {name} parameters, like
    {"type": "path", "operator": "template", "pattern": "/orders/{id}/lines/{line}"},
    matches a path whose segments fit it: a parameter one non-empty
    segment (a letter or _, then letters, digits or _), literals
    case-sensitive, one trailing slash ignored, no catch-all. A pipeline
    takes one template. Its steps read the values, percent-decoded, as
    ${path.id} in a template, the location {"in": "path", "name": "id"}
    and req.path_params.id in a script; ${path} stays the whole request
    path. A reference to a name the template does not declare is refused
    at save. A called pipeline reads none of its caller's values.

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
      {"action": "json_rename", "field": "user.name", "to": "user.full_name"}
      (to is the new path; within one object the key keeps its place)
      {"action": "json_merge", "value": "{\\"debug\\": true}"}
      field is a dot path of object keys; a number addresses an array element.

    Body transformations (transform and script steps) apply only while the
    tenant has body_transformations_enabled on, and then cost something:
    the request or response is held in memory, up to
    body_inspect_max_bytes, decoded, rewritten, re-compressed with its own
    coding and sent with a new Content-Length. With the setting off, a body
    over that cap, a coding the proxy cannot decode, a 206 or a
    text/event-stream response, a pipeline's body steps fail
    (body_unavailable, body_too_large for a size) unless its over_limit is
    bypass, which forwards the body untouched. A HEAD/204/304 response or
    a request without a body is forwarded as it is, its body steps
    skipped. Tests and the recording see the body as the client or
    upstream sent it.

    #### Pipeline tests
    A pipeline test is one recorded request with what the pipelines should
    make of it, owned by one pipeline: the request (input), the upstream's
    answer and each Request step's call answers as recorded (stubs), and
    expectations: what went upstream, what the client got, which pipeline
    answered or forwarded, and the store writes. A run replays the request
    through the tenant's pipelines in the proxy, the stubs standing in for
    the upstream and the calls, and sends nothing, records nothing and
    leaves the stores alone. Outcomes: passed, failed, stopped_matching
    (the owner no longer applies), answered_by_another, disabled, error.
    - To write a test by hand, with or without a recorded exchange, put it
      in tests on check_pipeline_text (its description shows the YAML): a
      request, the upstream's answer (default 200 {}), and expectations.
      The check runs it on the unsaved text; save_pipeline_text with the
      same tests saves them with the pipeline once they pass. A Request or
      Camel step's call is answered by {kind: call, step_id, status_code,
      response_headers: [{name, value}], response_body} in answers
      (ordinal 1, 2... for its later calls), a step of the pipeline under
      test without naming the pipeline. An answer is one attempt of the
      step: one stub per attempt, ordinals from 0. A status outside a
      Request step's success_statuses fails it with http_status
      (error.status, error.response with the body) as on live traffic;
      when its retry's on covers the status (and its when, if any, the
      body: give the answer that body), the next attempt takes the
      next ordinal, up to max_attempts, with no wait. So 500 then 200
      with max_attempts 2 is ordinal 0 = 500, ordinal 1 = 200; an attempt
      with no answer left is the error no_stub, and a later run of the
      step (a For each) goes on from the next unused ordinal. A 401 to a
      step with authorize takes the next ordinal as the call made with a
      renewed token (once), so a 401 that should fail it needs two. A
      test saved from an exchange holds a stub for every attempt the step
      asks for, the last answer repeated when the step gave up early. An
      answer is always an HTTP answer: no test can make a call time out,
      so leave a timeout's scenario without a test and say so. The step's
      summary holds attempts and calls (step_summary, field attempts);
      step_called counts runs of the step, not attempts. A mock or a
      spy (create_test) is not a pipeline test and never stands in for
      the upstream here.
    - Write the upstream's answer as the real upstream sends it: read a
      recorded exchange (preview_pipeline shows the linked one) before
      you guess a body's shape, or the test proves only your guess.
    - create_pipeline_test (exchange_id, pipeline_id optional) saves an
      exchange as a test; the expectations come from a run on the saved
      pipelines.
    - run_pipeline_tests (scope: {"test_id"}, {"pipeline_id"},
      {"labels": [[key, value]]} or {"all": true}) runs on the saved
      pipelines and stores the run; run_pipeline_tests_on_draft
      (pipeline_id plus the fields preview_pipeline takes) tries a change
      before saving it, and stores nothing.
    - A test's expectations may name a step (pipeline_id, step_id):
      step_called (operator exactly, at_least or never, value a count; a step
      not run counts 0), step_input and step_output (a spy: side request or
      response, part method, url, status, header with header_name, or json
      with a JSON path, operator equals, contains, exists or matches; or
      part body, the whole body, with a request_body assertion's operators
      and fields), step_summary, and step_outcome, kept for saved tests. They
      are written on the flow's Tests tab and come back with the test.
    - A failure lists each expectation with its expected and actual value.
      If the change was meant, accept_pipeline_test_result takes the run's
      result; if a value changes on every run, pipeline_test_ignorable
      names what ignore_pipeline_test_field can leave out (a header, or a
      JSON body path, the latter tenant-wide for a tenant admin).
    - check_pipeline_test_staleness compares the stubs with newer traffic;
      pipeline_test_updates lists what changed, and
      update_pipeline_test_answer, ignore_pipeline_test_update_field or
      dismiss_pipeline_test_update settles it.
    - pipeline_test_history and get_pipeline_test_run read the stored
      results; set_pipeline_test_schedule runs a pipeline's or a tree
      node's tests on a cron.
    """
  end

  defp ops(values, separator \\ "|"), do: Enum.join(values, separator)

  defp error_types do
    Enum.map_join(Error.types(), "; ", fn %{type: type, description: description} ->
      "#{type} (#{String.trim_trailing(description, ".")})"
    end)
  end

  defp plugins, do: Enum.map_join(StepKinds.shipped(), "\n", &plugin/1)

  defp plugin(plugin) do
    meta = StepKinds.meta(plugin)
    sides = Enum.map_join(plugin.sides(), ", ", &Map.fetch!(@side_labels, &1))

    stop =
      if Catalogue.stoppable?(plugin),
        do: " It stops itself at its timeout and its on_error policy applies.",
        else: ""

    keys =
      plugin
      |> Catalogue.settings_fields(meta)
      |> Enum.map_join(", ", fn field ->
        if field.required, do: "#{field.key} (required)", else: field.key
      end)

    keys = if keys == "", do: "none", else: keys
    notes = @plugin_notes |> Map.get(meta.id, "") |> indent()

    "- #{meta.id}: #{meta.description} Stands on: #{sides}.#{stop}\n" <>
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

    Enum.map_join(FlowCheck.match_types() -- ["header"], "\n", fn type ->
      %{operators: operators, keys: keys} = Map.fetch!(vocabulary, type)
      keys = Enum.map_join(keys, "; ", fn {key, text} -> "#{key}: #{text}" end)
      "- #{type}: operators #{ops(operators, ", ")}; #{keys}"
    end) <> "\n  (\"header\" is the same as \"headers\")"
  end
end
