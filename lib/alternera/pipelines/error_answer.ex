defmodule Alternera.Pipelines.ErrorAnswer do
  @moduledoc """
  The answer to a pipeline failure that no try and no On error answered:
  an error in the OData format (OData JSON Format 4.01 §21.1, or OData
  Atom Format 4.0 §19 for a client of XML), built from the error and the
  tenant's `pipeline_error_detail`.

      {"error": {"code": "http_status",
                 "message": "The upstream answered 404 Not Found.",
                 "innererror": {"request_id": "0199f0c4-…",
                                "innererror": {"code": "ODP_RESOURCE_NOTFOUND",
                                               "status": 404}}}}

  * `code` is the error's type. `message` is the own message of an error
    raised on purpose (a Fail step, a script's `fail(...)`:
    `Runner.Error`'s `on_purpose`) at every level; for any other error it
    is a fixed sentence per type at
    `:none` (`sentence/2`) and the error's own message at `:pipeline` and
    `:full`. `target` is the Fail step's `error_target`, when it resolved
    to text, and never names a pipeline, a step or a URL.
  * `innererror` nests outermost first, each level the cause of the one
    above: the top error's context (`request_id`); the error an On error
    or catch was handling when it failed itself (`Runner.Error.cause`),
    followed to the end; the upstream's response of the innermost error,
    when it has one (`http_status`): its own error code (read from an
    OData, Google or Problem Details body, else its status text) and
    status.
  * `:pipeline` adds the pipeline and step (`id`, `plugin`) to the
    context and cause levels; `:full` also the call a Request step made
    (`method`, `url`, a secret as its reference) and the upstream's own
    message.

  The upstream's body is read for its code and message only; no other
  byte of it, and no header, reaches the answer. A code, a target and a
  pipeline's or step's name are cut at 256 bytes, a message at 1024 and a
  URL at 2048, each on a character boundary and ending in `…`. Invalid
  UTF-8 is repaired, and the XML form drops the control characters XML
  1.0 does not allow.

  The status is `status/1`'s. Pure: the caller passes the level, the
  request id and the content type (`LocalAnswer.fail_closed_type/2`).
  """

  alias Alternera.MediaType
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.Streaming.LocalAnswer
  alias Plug.Conn.Status

  @levels [:none, :pipeline, :full]
  @odata_namespace "http://docs.oasis-open.org/odata/ns/metadata"

  @max_code_bytes 256
  @max_message_bytes 1024
  @max_url_bytes 2048

  # The control characters XML 1.0 does not allow, even escaped.
  @xml_illegal ~r/[\x{0}-\x{8}\x{B}\x{C}\x{E}-\x{1F}\x{FFFE}\x{FFFF}]/u

  @type level :: :none | :pipeline | :full

  @doc "The most bytes of a target the answer carries."
  @spec max_target_bytes() :: pos_integer()
  def max_target_bytes, do: @max_code_bytes

  @doc "The detail levels, least first."
  @spec levels() :: [level()]
  def levels, do: @levels

  @doc """
  The answer for `error` at `level`, its body in the kind `content_type`
  names (XML or JSON): status (`status/1`), `Content-Type` and
  `Content-Language: en` headers (with `Retry-After` and, on a 401,
  `WWW-Authenticate` when the error carries them), the body, the content
  type.
  """
  @spec build(Error.t(), level(), String.t(), String.t()) :: LocalAnswer.answer()
  def build(%Error{} = error, level, request_id, content_type) when level in @levels do
    tree = tree(error, level, request_id)

    body =
      if MediaType.kind(content_type) == :xml,
        do: xml(tree),
        else: Jason.encode!(%{"error" => tree})

    %{
      status: status(error),
      headers:
        [{"Content-Type", content_type}, {"Content-Language", "en"}] ++
          retry_after(error) ++ challenge(error),
      body: body,
      content_type: content_type
    }
  end

  # When a refused call may try again (a throttle's or a breaker's,
  # `Pipelines.Guards.refusal/2`), in whole seconds rounded up (RFC 9110
  # §10.2.3).
  defp retry_after(%Error{retry_after_ms: ms}) when is_integer(ms) and ms > 0,
    do: [{"Retry-After", Integer.to_string(div(ms + 999, 1000))}]

  defp retry_after(%Error{}), do: []

  # How to sign in, on a 401 that says (RFC 9110 §11.6.1 requires it):
  # an API that checks access refusing a request no client signed in
  # (`Pipelines.Engine`), with the challenge its site's own 401 sends.
  defp challenge(%Error{challenge: challenge} = error) when is_binary(challenge) do
    if status(error) == 401, do: [{"WWW-Authenticate", challenge}], else: []
  end

  defp challenge(%Error{}), do: []

  @doc """
  The answer's status: the `status` a Fail step or a script's `fail(...)`
  sets, or the one the failed step's plugin declares for the type
  (`Runner.Error`'s `declared_status`: `{type, status}` in its `raises/1`,
  a refusal's `refuses:`, such as 429 for `rate_limited`, 503 for
  `circuit_open`, 504 for `cache_miss`), when it can carry the answer's
  body (not 1xx, 204, 205 or 304); for `http_status`, an upstream 4xx as
  it is and anything else 502; for `body_too_large`, 413 for a request
  body and 502 for a response body; 503 for `body_unavailable` when a
  full budget refused a request body (`Unheld.status/2`, with its
  `Retry-After`); for `memory_limit` when the budget refused a step's
  claim for the instance's load (`Pipelines.BodyClaim.answer/2`), 503
  with its `Retry-After` for a request and 502 for a response (a step
  stopped at its own memory limit has no status and is 500); for
  `pipelines_unavailable`, 503 (the proxy could not
  read the tenant's pipelines, and the client may retry); for
  `pipelines_off`, 503 (the tenant turned Pipelines off and an access
  check guards the request); for
  `forbidden`, 403 (a pipeline's access block refused the caller,
  `Pipelines.Access`). Otherwise the type's own (`default_status/1`): 500
  when the pipeline failed itself (a script, a step's settings or result,
  a store, an error raised on purpose without a status that can carry the
  body), 503 when no connection, store or Async run slot was available, 504 when the
  upstream or the pipeline ran out of time, and 502, the upstream's
  fault, for the rest.
  """
  @spec status(Error.t()) :: 100..599
  def status(%Error{status: status} = error) when is_integer(status) do
    if keeps_status?(error, status), do: status, else: default_status(error)
  end

  def status(%Error{} = error), do: default_status(error)

  # The pipeline's own failures: its script, its steps' settings, results
  # and writes, its stores, a call it could not make. Not the upstream's,
  # so not a bad gateway.
  @internal_types ~w(script_error crashed invalid_result write_refused memory_limit
                     not_configured invalid_config unresolved_variable input_error
                     missing_value unreadable_value depth_exceeded not_found
                     invalid_request blocked failed store_key_not_found
                     store_key_exists store_value_too_large store_full
                     store_invalid_value store_type_mismatch resource_not_found
                     resource_error no_response invalid_items no_items too_many_items
                     no_client)
  @unavailable_types ~w(unavailable store_unavailable async_full)
  @timeout_types ~w(timeout deadline)

  @doc """
  The status of an error whose own status is not the answer's
  (`status/1`): 500 for the pipeline's own failures, and for an error
  raised on purpose (a Fail step, `fail(...)`) whose status cannot carry
  the body or that has none; 503 for `unavailable`, `store_unavailable`
  and `async_full`; 504 for `timeout` and `deadline`; 502 otherwise:
  the upstream's answer (`http_status` 5xx and 3xx, `connection`, `tls`,
  `response_too_large`), a response refused (`validation`) or a type a
  plugin raises of its own, such as a plugin host's `operation_failed`.
  """
  @spec default_status(Error.t()) :: 500 | 502 | 503 | 504
  def default_status(%Error{on_purpose: true}), do: 500
  def default_status(%Error{type: type}) when type in @internal_types, do: 500
  def default_status(%Error{type: type}) when type in @unavailable_types, do: 503
  def default_status(%Error{type: type}) when type in @timeout_types, do: 504
  def default_status(%Error{}), do: 502

  # Whether the error's own status is the answer's (the doc of `status/1`).
  defp keeps_status?(%Error{on_purpose: true}, status)
       when status in 200..599 and status not in [204, 205, 304],
       do: true

  defp keeps_status?(%Error{declared_status: true}, status)
       when status in 200..599 and status not in [204, 205, 304],
       do: true

  defp keeps_status?(%Error{type: "http_status"}, status), do: status in 400..499
  defp keeps_status?(%Error{type: "body_too_large"}, status), do: status in [413, 502]
  defp keeps_status?(%Error{type: "body_unavailable"}, status), do: status == 503
  # A step's claim on the held-bytes budget refused for the instance's
  # load (`Pipelines.BodyClaim.answer/2`): 503 for a request, which may be
  # retried, 502 for a response, whose upstream answer is gone.
  defp keeps_status?(%Error{type: "memory_limit"}, status), do: status in [502, 503]

  defp keeps_status?(%Error{type: "pipelines_unavailable"}, status), do: status == 503
  defp keeps_status?(%Error{type: "pipelines_off"}, status), do: status == 503
  defp keeps_status?(%Error{type: "forbidden"}, status), do: status == 403
  defp keeps_status?(%Error{type: "unauthenticated"}, status), do: status == 401

  defp keeps_status?(%Error{}, _status), do: false

  @doc """
  The fixed English sentence for an error of `type` at level `:none`,
  which names nothing internal; `status` is an `http_status` error's. nil
  for a type that is not the proxy's own (`Runner.Error.types/0`).
  """
  @spec sentence(String.t(), integer() | nil) :: String.t() | nil
  def sentence("http_status", status) when is_integer(status),
    do: "The upstream answered #{status_line(status)}."

  def sentence("http_status", _status), do: "The upstream answered with an error status."
  def sentence("timeout", _status), do: "The upstream or a pipeline step did not answer in time."
  def sentence("deadline", _status), do: "The pipeline ran out of time."
  def sentence("script_error", _status), do: "A pipeline script failed."
  def sentence("crashed", _status), do: "A pipeline step failed unexpectedly."
  def sentence("pipelines_unavailable", _status), do: "The pipelines could not be read."
  def sentence("pipelines_off", _status), do: "This service is turned off."
  def sentence("forbidden", _status), do: "The caller may not use this resource."
  def sentence("unauthenticated", _status), do: "The caller must sign in to use this resource."
  def sentence("memory_limit", 503), do: "The proxy is busy; try again later."
  def sentence("memory_limit", _status), do: "A pipeline step ran out of memory."
  def sentence("body_too_large", _status), do: "The body is too large for the pipeline."
  def sentence("body_unavailable", _status), do: "The pipeline could not read the body."
  def sentence("malformed_body", _status), do: "The body could not be read."
  def sentence("invalid_result", _status), do: "A pipeline step returned an invalid result."
  def sentence("write_refused", _status), do: "A pipeline step's write was refused."

  def sentence("not_found", _status),
    do: "A pipeline or resource the pipeline needs was not found."

  def sentence("depth_exceeded", _status), do: "Pipeline calls nested too deep."
  def sentence("missing_value", _status), do: "A value a pipeline step reads is missing."

  def sentence("unreadable_value", _status),
    do: "A value a pipeline step reads could not be read."

  def sentence("input_error", _status), do: "A value a pipeline takes is missing or not valid."
  def sentence("not_configured", _status), do: "A pipeline step is missing a setting."
  def sentence("invalid_config", _status), do: "A pipeline step's settings are not valid."
  def sentence("step_unavailable", _status), do: "A pipeline step is not available."
  def sentence("failed", _status), do: "The pipeline failed."
  def sentence("no_response", _status), do: "The pipeline made no response."
  def sentence("no_upstream", _status), do: "The site has no upstream to call."
  def sentence("invalid_items", _status), do: "A pipeline loop's list could not be read."
  def sentence("no_items", _status), do: "A pipeline loop's list is empty."
  def sentence("too_many_items", _status), do: "A pipeline loop's list is too long."
  def sentence("async_full", _status), do: "The proxy is busy; try again later."
  def sentence("no_client", _status), do: "The pipeline has no user to run its work as."
  def sentence("store_key_not_found", _status), do: "A stored value was not found."
  def sentence("store_key_exists", _status), do: "A stored value already exists."
  def sentence("store_value_too_large", _status), do: "A stored value is too large."
  def sentence("store_full", _status), do: "A store is full."
  def sentence("store_invalid_value", _status), do: "A value could not be stored."
  def sentence("store_type_mismatch", _status), do: "A stored value has the wrong type."
  def sentence("store_unavailable", _status), do: "The store did not answer in time."
  def sentence("resource_not_found", _status), do: "A resource record was not found."
  def sentence("resource_error", _status), do: "A resource record could not be read."
  # Validate JSON and Validate API: 404 and 405 are Validate API's path and
  # method refusals, 400 any other request check, 502 the response's (or a
  # part of the message the step could not read).
  def sentence("validation", 404), do: "The API has no operation at this path."
  def sentence("validation", 405), do: "The API does not take this method at this path."
  def sentence("validation", 400), do: "The request does not match what the pipeline expects."
  def sentence("validation", _status), do: "The message did not pass the pipeline's checks."
  def sentence("connection", _status), do: "The upstream could not be reached."
  def sentence("tls", _status), do: "The secure connection to the upstream failed."

  def sentence("response_too_large", _status),
    do: "The upstream's response was too large for the pipeline to read."

  def sentence("unavailable", _status), do: "The upstream is not available."
  def sentence("blocked", _status), do: "The call was refused by the proxy."
  def sentence("forward_pipeline_failed", _status), do: "The pipeline failed."
  def sentence("invalid_request", _status), do: "The pipeline's call could not be sent."
  def sentence("auth_failed", _status), do: "The pipeline could not authorize its call."
  def sentence("unresolved_variable", _status), do: "A pipeline variable has no value."

  def sentence("throttled", _status),
    do: "The pipeline's call was held back to spare the upstream."

  def sentence("rate_limited", _status),
    do: "Too many requests; try again later."

  def sentence("circuit_open", _status),
    do: "The upstream keeps failing; the pipeline is not calling it for now."

  def sentence("cache_miss", _status),
    do: "The response is not in the pipeline's cache, and the pipeline answers from it only."

  def sentence(_type, _status), do: nil

  # ── the tree ──────────────────────────────────────────────────────────

  # The OData error as ordered objects, so `code` and `message` come
  # first as in the OData examples.
  defp tree(error, level, request_id) do
    context =
      [{"request_id", text(to_string(request_id))}]
      |> Kernel.++(where(error, level))
      |> put_inner(inner_levels(error.cause, innermost(error), level))

    ordered(
      [{"code", cut(error.type, @max_code_bytes)}, {"message", message(error, level)}] ++
        target(error) ++ [{"innererror", ordered(context)}]
    )
  end

  # The cause levels, outermost first, then the upstream's.
  defp inner_levels(%Error{} = cause, innermost, level) do
    fields =
      [{"code", cut(cause.type, @max_code_bytes)}, {"message", message(cause, level)}] ++
        where(cause, level)

    ordered(put_inner(fields, inner_levels(cause.cause, innermost, level)))
  end

  defp inner_levels(nil, innermost, level), do: upstream_level(innermost, level)

  defp put_inner(fields, nil), do: fields
  defp put_inner(fields, inner), do: fields ++ [{"innererror", inner}]

  defp innermost(%Error{cause: %Error{} = cause}), do: innermost(cause)
  defp innermost(%Error{} = error), do: error

  # Where the error happened, at `:pipeline` and `:full`.
  defp where(_error, :none), do: []

  defp where(%Error{step: %{} = step} = error, level) do
    [
      {"pipeline", name(Map.get(step, "pipeline_name"))},
      {"step",
       ordered([{"id", name(Map.get(step, "id"))}, {"plugin", name(Map.get(step, "plugin"))}])}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Kernel.++(call(error, level))
  end

  defp where(error, level), do: call(error, level)

  defp call(%Error{request: %{"method" => method, "url" => url} = request}, :full)
       when is_binary(method) and is_binary(url) do
    url = cut(url <> query(Map.get(request, "query")), @max_url_bytes)
    [{"request", ordered([{"method", text(method)}, {"url", url}])}]
  end

  defp call(_error, _level), do: []

  # The query as the error keeps it (by name), written back unencoded: a
  # secret reference reads as the reference.
  defp query(%{} = params) when map_size(params) > 0 do
    "?" <>
      (params
       |> Enum.sort()
       |> Enum.map_join("&", fn {name, value} -> "#{scalar(name)}=#{scalar(value)}" end))
  end

  defp query(_params), do: ""

  # A query value as text, whatever it holds: the answer to a failure must
  # not fail itself.
  defp scalar(value) when is_binary(value), do: value
  defp scalar(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp scalar(value), do: inspect(value)

  defp target(%Error{target: target}) when is_binary(target) and target != "",
    do: [{"target", cut(target, @max_code_bytes)}]

  defp target(_error), do: []

  defp message(%Error{} = error, level) do
    text =
      cond do
        on_purpose?(error) -> error.message
        level != :none -> error.message
        true -> sentence(error.type, error.status) || "The pipeline failed."
      end

    cut(text, @max_message_bytes)
  end

  # Raised by the pipeline's author (a Fail step, a script's `fail(...)`):
  # its message and status are the client's.
  defp on_purpose?(%Error{on_purpose: true}), do: true
  defp on_purpose?(_error), do: false

  # ── the upstream's level ──────────────────────────────────────────────

  defp upstream_level(
         %Error{type: "http_status", response: %{"status" => status} = response},
         level
       )
       when is_integer(status) do
    {code, message} = response |> Map.get("body") |> object() |> upstream_error()

    fields = [
      {"code", if(code, do: cut(code, @max_code_bytes), else: status_code(status))},
      {"status", status}
    ]

    fields =
      if level == :full and message,
        do: fields ++ [{"message", cut(message, @max_message_bytes)}],
        else: fields

    ordered(fields)
  end

  defp upstream_level(_error, _level), do: nil

  # The upstream's own code and message, from a decoded JSON body in the
  # OData, Google or Problem Details shape. A value that is not a string
  # is ignored; a body kept as text (not JSON, or cut at the error's body
  # cap) gives neither.
  defp upstream_error(%{"error" => error}) when is_map(error) do
    error = object(error)
    code = string(Map.get(error, "code")) || string(Map.get(error, "status"))
    {code, string(Map.get(error, "message"))}
  end

  defp upstream_error(%{} = body) do
    type = string(Map.get(body, "type"))
    title = string(Map.get(body, "title"))

    if type || title do
      code = if type && type != "about:blank", do: type, else: title
      {code, string(Map.get(body, "detail")) || title}
    else
      {nil, nil}
    end
  end

  defp upstream_error(_body), do: {nil, nil}

  # A decoded JSON object keeps its keys' order (`Jason.OrderedObject`)
  # when the error's body was read that way; its fields by name.
  defp object(%Jason.OrderedObject{values: values}), do: Map.new(values)
  defp object(other), do: other

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  # The status text in Google's style: `NOT_FOUND`, `SERVICE_UNAVAILABLE`.
  defp status_code(status) do
    case reason_phrase(status) do
      nil ->
        "HTTP_#{status}"

      phrase ->
        phrase
        |> String.upcase()
        |> String.replace(~r/[^A-Z0-9]+/, "_")
        |> String.trim("_")
    end
  end

  defp status_line(status) do
    case reason_phrase(status) do
      nil -> Integer.to_string(status)
      phrase -> "#{status} #{phrase}"
    end
  end

  defp reason_phrase(status) do
    Status.reason_phrase(status)
  rescue
    ArgumentError -> nil
  end

  # ── cuts and encoders ─────────────────────────────────────────────────

  # Text the answer carries is UTF-8, whatever the error held: a message a
  # script or a Fail step built from body bytes may not be, and would
  # otherwise fail the encoding. An invalid sequence becomes U+FFFD.
  defp text(value) when is_binary(value), do: String.replace_invalid(value)
  defp text(value), do: value

  # A pipeline's or a step's name, as long as its author made it: cut as a
  # code is.
  defp name(value) when is_binary(value), do: cut(value, @max_code_bytes)
  defp name(value), do: value

  @doc """
  At most `max` bytes of `text`, made valid UTF-8 and cut on a character
  boundary, ending in `…` when cut; nil is `""`.
  """
  @spec cut(String.t() | nil, pos_integer()) :: String.t()
  def cut(nil, _max), do: ""
  def cut(text, max), do: text |> text() |> cut_valid(max)

  defp cut_valid(text, max) when byte_size(text) <= max, do: text

  defp cut_valid(text, max) do
    ellipsis = "…"
    keep = max - byte_size(ellipsis)
    prefix = binary_part(text, 0, keep)
    trim_partial(prefix) <> ellipsis
  end

  defp trim_partial(prefix) do
    if String.valid?(prefix),
      do: prefix,
      else: trim_partial(binary_part(prefix, 0, byte_size(prefix) - 1))
  end

  defp ordered(fields), do: Jason.OrderedObject.new(fields)

  defp xml(%Jason.OrderedObject{values: fields}) do
    ~s(<?xml version="1.0" encoding="UTF-8"?><error xmlns="#{@odata_namespace}">) <>
      xml_fields(fields) <> "</error>"
  end

  defp xml_fields(fields) do
    Enum.map_join(fields, fn {name, value} -> "<#{name}>#{xml_value(value)}</#{name}>" end)
  end

  defp xml_value(%Jason.OrderedObject{values: fields}), do: xml_fields(fields)
  defp xml_value(value) when is_integer(value), do: Integer.to_string(value)

  defp xml_value(value) when is_binary(value),
    do: value |> String.replace(@xml_illegal, "") |> ProxyHelpers.escape_xml()
end
