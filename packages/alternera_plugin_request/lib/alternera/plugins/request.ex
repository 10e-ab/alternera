defmodule Alternera.Plugins.Request do
  @moduledoc """
  Calls an HTTP or HTTPS service and writes what it returned into the
  exchange (FR-040 to FR-057). Settings:

      %{"method" => "POST",
        "url" => "https://api.example.com/v2/translate?lang=${var.lang}",
        "headers" => [%{"name" => "Accept", "value" => "application/json"}],
        "source" => %{"in" => "request_body"},
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => "translation"}},
          %{"output" => "status", "to" => %{"in" => "vars", "name" => "translation_status"}},
          %{"output" => "headers", "key" => "etag",
            "to" => %{"in" => "vars", "name" => "translation_etag"}}
        ],
        "as_client_id" => "0192…",
        "success_statuses" => ["2xx"],
        "follow_redirects" => false,
        "retry" => %{"max_attempts" => 3, "delay_ms" => 200, "backoff" => "exponential",
                     "on" => ["5xx", "connection", "timeout"]}}

  ## The call

  The URL's scheme, host and port take no template (FR-041) and no
  secret, only a plain tenant variable (`{{API_HOST}}`), resolved in the
  request's environment and refused unless it gives a host and port; its
  path and query may hold templates (`${var.lang}`), resolved against the
  exchange. Header values may hold templates too (FR-040). The
  `source`, when set, is the body sent; a value that is not text is sent
  as JSON. What the call returned goes where the To list says
  (`"targets"`, `Plugin.Targets`): the step registers `body`, `status`
  and `headers` (`outputs/0`). The body is written as a Transform step
  writes its result: a whole body as it came, a JSON path or a variable
  as JSON when the body is JSON (FR-042), to one place at most. The
  status is the final response's, after redirects and retries; a headers
  row writes one header by its key, or all of them to a variable as an
  object of lower-case names. A single `"target"` is one body row. The
  direction bounds every location (`Location.allowed/3`). The summary
  marks the variables header rows write (`header_vars`) so the recording
  redacts them as those headers (`Pipelines.StepVars`).

  The call goes to the forward side as the client `as_client_id`
  names, in process (`Plugin.Provisional.Outbound`): forward-side pipelines matched
  on the service's host and that user run on it and add the service's
  credentials, so the step holds none (FR-045, FR-047); the outbound
  controls apply (FR-043); the call is recorded as an exchange of its own,
  linked to this one (FR-050). The user must be of the tenant, active and
  granted to pipelines ("pipelines may act as this client"), checked at
  save; a grant removed later fails the step with `not_found` (FR-045a).

  ## Results and errors

  A status in `success_statuses` (default `["2xx"]`; entries are `"2xx"`,
  `"201"` or `"200-204"`) writes the To list. Any other status fails with
  `http_status`, the status in `error.status` (FR-048). A failed call
  keeps its type: `blocked`, `connection`, `tls`, `timeout`,
  `unavailable`, `forward_pipeline_failed`, `not_found`,
  `depth_exceeded`, `invalid_request` (a resolved header holds a line
  break or NUL, or a URL value a `.` or `..` segment) (FR-055). A redirect is a status like any other unless
  `follow_redirects` is on, which follows at most five redirects to the
  same origin, each a call of its own (FR-044).

  A failure carries the call on the error (`error.request`: method, URL
  and query, a secret as its reference) and, on `http_status`, the
  response that failed it (`error.response`: status, headers, content
  type, body, the call's exchange id). A service may echo the request
  back (an error page or a `Location` quoting the URL), so a credential a
  forward-side pipeline sends belongs in a header, not the URL.

  `retry` re-sends the call: at most `max_attempts` attempts, `delay_ms`
  between them growing by `backoff`, on the outcomes `on` lists
  (`connection`, `timeout`, `unavailable`, `tls` and statuses: `5xx`,
  `409`, `500-504`), a status only when the answer's JSON body says what
  `when` asks for, if it is set (`Request.Retry`). Every attempt and delay counts against the step's timeout (FR-046). `attempt_timeout_ms`,
  when set, also ends each attempt (its redirects included) after that
  long, as a `timeout`, so a call the service holds does not take the time
  the next attempt needs; without it an attempt may take all the step's
  time that is left. The forward side does not retry a call again (one
  level).

  The summary carries `calls` (each call's exchange id, method, URL,
  status, time and attempt) and `attempts` (FR-050). A failed step keeps
  its `calls` on its summary too (`error.calls`), and a call that failed
  after the forward side took it names the exchange it was recorded under,
  so what the called side did is found from the step either way.

  The calls end a moment before the step's own time (`call_reserve_ms/1`):
  the forward side's pipelines get less still (`Proxy.ForwardCall`), so a
  slow step there fails there and the call comes back as a failure with
  its exchange, instead of the runner stopping this step with the call
  unrecorded.

  ## The trace

  Every call joins the exchange's trace (`Proxy.TraceContext`): the
  exchange's own id, or the trace it is in. `trace_context` decides whether
  the call also carries it on the wire as a W3C `traceparent`: `"tenant"`
  (the default) follows the `pipeline_calls_send_traceparent` of a
  Configuration step that ran before it in the exchange, else the tenant's,
  `"send"` always, `"off"` never. When sent, the proxy owns `traceparent`
  and `tracestate`: a value the step's headers give them is replaced
  (`Proxy.ForwardCall`).

  ## In the preview

  The step reaches outside (`side_effect?/0`). In the editor's preview
  (`dry_run?`) it sends nothing and says what it would call, as whom, and
  the call's `fingerprint`: a keyed HMAC of the method, the URL, the
  resolved headers (names lowercased, sorted), the body and the
  client, the values a real run sends. Played (the preview's Play) it runs
  for real and also returns `record`, a copy of the request as built and
  of the response as it came, bodies cut at 64 KB
  (`Plugin.Provisional.SavedOutput.copy_body/1`).
  `replay_recorded/2` builds the same from the exchange a live run
  recorded.

  ## Running

  The step waits on the network, so it runs in a task of its own
  (`run_in_task: true`) that the runner kills at the step's time left
  (`stoppable: true`). In a request phase that runs provisionally, to decide
  from the head whether the body must be read, it sends nothing and asks
  for the deciding pass (FR-057): a Request step in Before costs the
  body read when the tenant matches on bodies.

  ## The plugin model

  The step is a `call/3` step. Its signature reads `source` and writes
  every To row's place; the URL is a template labelled `URL`, and each
  header value one labelled `header <name>` (`signature/2`), all of them
  secret: the call goes to the service. The URL's path and query are
  resolved a reference at a time (`Plugin.Inputs.resolve_each/2`), so each
  value is encoded on its own. The step reads the exchange as a whole
  besides (`exchange: true`, a template may read any of it), a whole-body
  source as a handle (`body_handles: true`), and may write the URL from a
  row (`writes_url: true`).

  The call goes out through `Plugin.Provisional.Outbound`, one attempt and
  one redirect at a time, so the Throttle and Circuit breaker containers
  around the step see every attempt; `authorize` takes its token from
  `Plugin.Provisional.Credentials.for_call/3`. The status and headers are
  the step's outputs, which the SDK writes through the rows that take them;
  the body row the step writes itself (a whole body as it came, a spooled
  one as its file; elsewhere JSON when it is), and the body is an output
  only when a later step reads it (`context.outputs_read`), JSON when it
  is. A played preview gets the call's `record` in the result's extra.
  """

  use Alternera.Plugin,
    id: "request",
    docs: "request/docs/user.md",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    exchange: true,
    writes_url: true,
    name: "Request",
    settings: :cast,
    description:
      "Calls an HTTP or HTTPS service as a client and writes its response body, status and headers into the exchange, each where its To row says. It reaches outside the proxy: in the editor's preview it sends nothing until you play it, and a played call's output is kept for later previews."

  require Logger

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Error
  alias Alternera.Plugin.Host
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Analysis
  alias Alternera.Plugin.Provisional.Credentials
  alias Alternera.Plugin.Provisional.Outbound
  alias Alternera.Plugin.Provisional.SavedOutput
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugin.StepOutputs
  alias Alternera.Plugin.Targets
  alias Alternera.Plugins.Request.ContentCoding
  alias Alternera.Plugins.Request.Retry
  alias Alternera.Plugins.Request.Statuses

  @behaviour Alternera.Plugin.Provisional.Analysis

  # Its To rows may write the response; without one it only keeps its outputs.
  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Analysis.rows_write_response?(settings)

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)
  @backoffs ~w(none linear exponential)
  @max_attempts 5
  @max_delay_ms 10_000
  # A step's own timeout is at most this long (`Pipelines.Step`).
  @max_attempt_timeout_ms 600_000
  @max_redirects 5
  @redirect_statuses [301, 302, 303, 307, 308]

  # A plain tenant variable, the one reference the URL's origin may hold.
  @plain_variable ~r/\{\{[A-Z0-9_]+\}\}/

  # A secret reference as `resolve_path/2` percent-encodes it, unstamped.
  @encoded_reference ~r/%7[Bb]%7[Bb]secret\.([A-Z0-9_]+)%7[Dd]%7[Dd]/

  @impl true
  def settings_opts(%Settings{values: values} = cast) do
    {direction, access} = sides(cast.direction)
    retry = Retry.parse(values["retry"], cast.skipped)

    checks = %{
      url: {["url"], url(values["url"])},
      headers: {["headers"], headers(Settings.rows(cast, ["headers"]))},
      source: {["source"], source(cast, access)},
      targets: {["targets"], checked_rows(cast.targets || [], direction)},
      as_client_id: {["as_client_id"], client(values["as_client_id"])},
      success_statuses: {["success_statuses"], success_statuses(values, cast.raw)},
      retry: {["retry", "on"], retry}
    }

    case for({_name, {key, {:error, error}}} <- checks, do: setting_error(key, error)) do
      [] ->
        ok = Map.new(checks, fn {name, {_key, result}} -> {name, ok_value(result)} end)
        {origin, path} = ok.url

        {:ok,
         %{
           direction: direction,
           answer?: access == :answer,
           method: values["method"],
           origin: origin,
           path: path,
           headers: ok.headers,
           source: ok.source,
           target: body_target(ok.targets),
           targets: ok.targets,
           as_client_id: ok.as_client_id,
           success_statuses: ok.success_statuses,
           follow_redirects: values["follow_redirects"],
           retry: ok.retry,
           trace_context: values["trace_context"],
           authorize: values["authorize"]
         }}

      errors ->
        {:error, errors}
    end
  end

  defp ok_value({:ok, value}), do: value

  defp setting_error(_key, %SettingError{} = error), do: error
  defp setting_error(key, message), do: SettingError.new(key, message)

  # `answer` (an Implementation of own steps) runs as a request step whose
  # rows may write the response its flow makes; a step with no direction
  # is a request step.
  defp sides(nil), do: {:request, :request}
  defp sides(:answer), do: {:request, :answer}
  defp sides(direction), do: {direction, direction}

  # The cast checks a location against the step's direction only when it
  # has one: without, it is read as a request step's.
  defp source(%Settings{locations: locations, direction: direction}, access) do
    case {Map.get(locations, ["source"]), direction} do
      {nil, _direction} ->
        {:ok, nil}

      {location, nil} ->
        case Location.allowed(location, access, :read) do
          :ok -> {:ok, location}
          {:error, message} -> {:error, "source: #{message}"}
        end

      {location, _direction} ->
        {:ok, location}
    end
  end

  # The scheme, host and port take no `${…}` template (FR-041) and no
  # secret: only a plain tenant variable (`{{API_HOST}}`), so an
  # environment can point the call at its own service, and a value chosen
  # by the request never can. The rest is kept as a template. Required, but a Configuration
  # step may fill it: the runner fails the step `not_configured` when it is
  # still empty.
  defp url(empty) when empty in [nil, ""], do: {:ok, {nil, nil}}

  defp url(url) do
    with url when is_binary(url) <- url,
         [_, scheme, authority, rest] <-
           Regex.run(~r{\A(https?)://([^/?#]+)(.*)\z}s, url) || :not_http,
         bare = Regex.replace(@plain_variable, authority, "1"),
         false <- String.contains?(bare, ["${", "{{"]),
         false <- String.contains?(bare, "@") && :userinfo,
         {:ok, %URI{host: host}} when is_binary(host) and host != "" <-
           URI.new("#{scheme}://#{bare}/") do
      {:ok, {"#{scheme}://#{authority}", if(rest == "", do: "/", else: rest)}}
    else
      true ->
        {:error,
         "the url's scheme, host and port take no ${…} and no secret: " <>
           "only the path and query do, and a plain variable ({{NAME}}) may name the host or port"}

      :userinfo ->
        {:error,
         "the url carries user:password@: a forward-side pipeline adds the service's credentials"}

      _ ->
        {:error, "url must be an http:// or https:// URL with a host"}
    end
  end

  @doc """
  The origin of a URL the settings hold, as written (a plain variable in
  it kept as its reference), or nil (the editor's check).
  """
  @spec origin(term()) :: String.t() | nil
  def origin(url) do
    case url(url) do
      {:ok, {origin, _rest}} -> origin
      {:error, _message} -> nil
    end
  end

  # The cast has checked each is a {name, value} object of text; the name
  # must be a token, and not one the call is framed with. Each keeps its
  # stored index (`Settings.rows/2`), where its value's template is.
  defp headers(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, acc} ->
      name = String.trim(entry["name"])

      cond do
        not Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, name) ->
          {:halt,
           {:error,
            SettingError.new(["headers", index, "name"], "name #{inspect(name)} is not a token")}}

        String.downcase(name) in Outbound.framing_headers() ->
          {:halt,
           {:error, SettingError.new(["headers", index, "name"], "#{name} is the proxy's to set")}}

        true ->
          {:cont, {:ok, [{name, entry["value"] || "", index} | acc]}}
      end
    end)
    |> case do
      {:ok, headers} -> {:ok, Enum.reverse(headers)}
      error -> error
    end
  end

  @impl true
  def outputs do
    [
      %{
        name: "body",
        label: "Response body",
        description:
          "The response body: as it came to a whole body, as JSON (when it is) to a variable or a JSON path",
        kind: :body,
        keyed?: false,
        default?: true
      },
      %{
        name: "status",
        label: "Status",
        description: "The status of the final response, after redirects and retries",
        kind: :status,
        keyed?: false,
        default?: false
      },
      %{
        name: "headers",
        label: "Headers",
        description:
          "The final response's headers: one by name (any case), or all of them to a variable " <>
            "as an object of lower-case names; a header sent twice is its values joined with \", \"",
        kind: :headers,
        keyed?: true,
        default?: false
      }
    ]
  end

  # The To rows the cast parsed (`Plugin.Targets`, a single `"target"`
  # read as the body's row). The response body to one place at most,
  # since a spooled body is consumed by the write. No row at all:
  # the call's response is only kept (the step's outputs), in every
  # section. To make the response, rows name it: body to the response body,
  # and the status and Content-Type where wanted.
  defp checked_rows(rows, direction) do
    cond do
      Enum.count(rows, &(&1.output == "body")) > 1 ->
        {:error, "targets: the response body goes to one place"}

      body_phase?(rows, direction) and
          Enum.any?(rows, &match?(%{to: %{in: :response_status}}, &1)) ->
        {:error,
         "targets: a step that writes the response body runs in the body phase, " <>
           "where the response status is no longer written; write the status to a variable"}

      true ->
        {:ok, rows}
    end
  end

  defp body_phase?(rows, direction) do
    case body_target(rows) do
      nil -> false
      target -> Location.body(target) == own_body(direction)
    end
  end

  defp body_target(rows) do
    Enum.find_value(rows, fn
      %{output: "body", to: to} -> to
      _row -> nil
    end)
  end

  # A step prepared (and embedded by a compile) before the To list: its one
  # target.
  defp rows(%{targets: rows}) when is_list(rows), do: rows
  defp rows(%{target: %{} = target}), do: [%{output: "body", key: nil, kind: :body, to: target}]
  defp rows(_opts), do: []

  # What one response gives the rows: the body only when a row takes it
  # (as `written_value/2` reads it for that row's location), else its
  # spooled file is removed.
  defp written(opts, response),
    do: opts |> written_and_values(response, false) |> all_writes(opts)

  defp all_writes({own, values}, opts),
    do: own ++ Targets.writes(Enum.reject(rows(opts), &(&1.output == "body")), values)

  # The body row's write, which the step makes itself, and the step's
  # outputs (`extras.values`, `Plugin.StepOutputs`), which the SDK writes
  # through the other rows: the status and the headers always, the body
  # only when a later step reads it (`kept?`, `context.outputs_read`): JSON
  # when it is, as a variable takes it, else the text. Reading it for an
  # output reads a spooled body into memory.
  defp written_and_values(opts, response, kept?) do
    {own, kept} =
      case {opts.target, kept?} do
        {nil, false} ->
          release_body(response)
          {[], nil}

        {target, false} ->
          {[{target, written_value(target, response)} | carried_type(opts, response)], nil}

        {target, true} ->
          bytes = response_bytes(response)

          own =
            if target,
              do: [
                {target, written_value(target, %{response | body: bytes})}
                | carried_type(opts, response)
              ],
              else: []

          {own, decoded_or_text(bytes)}
      end

    outputs = %{"status" => response.status, "headers" => Location.headers(response)}
    {own, if(kept == nil, do: outputs, else: Map.put(outputs, "body", kept))}
  end

  # A body written whole, as it came, takes the upstream's Content-Type
  # with it to the message it goes into, replacing the one there: the type
  # describes those bytes, and an answer that has a body and no type is
  # refused by a response check (Alternera Store finding F49). A JSON path
  # or a variable takes no type; an upstream that sent none leaves the
  # message's own, and so does a row of the step's own that writes that
  # Content-Type: what a row names wins, and the SDK would drop that row's
  # write behind one the step made itself (`CallAdapter.unwritten/2`). A
  # later step (Set) may still change it. In a body phase the SDK makes
  # the write the body's content type (`CallAdapter.content_typed/2`).
  defp carried_type(%{target: %{in: kind, path: nil}} = opts, response)
       when kind in [:request_body, :response_body] do
    location = content_type_location(kind)

    with false <- Enum.any?(rows(opts), &writes_content_type?(&1, location)),
         {:ok, type} <- Map.fetch(Location.headers(response), "content-type") do
      [{location, type}]
    else
      _named_or_none -> []
    end
  end

  defp carried_type(_opts, _response), do: []

  defp writes_content_type?(%{to: %{in: kind, name: name}}, %{in: kind})
       when is_binary(name),
       do: String.downcase(name) == "content-type"

  defp writes_content_type?(_row, _location), do: false

  # A constant name: its lower-case form written out (`Location.header/2`),
  # so no call lower-cases it.
  defp content_type_location(:request_body),
    do: %{in: :request_headers, name: "Content-Type", lower: "content-type"}

  defp content_type_location(:response_body),
    do: %{in: :response_headers, name: "Content-Type", lower: "content-type"}

  defp response_bytes(%{body: {:file, _path, _size} = body}) do
    bytes = Body.read(body)
    Body.release(body)
    bytes
  end

  defp response_bytes(%{body: body}), do: body

  defp decoded_or_text(bytes) do
    case JsonPath.decode(bytes) do
      {:ok, json} -> json
      {:error, _reason} -> bytes
    end
  end

  # A client's id: a UUID in its hyphenated form, either case.
  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/

  defp client(id) do
    id = String.trim(id)

    if Regex.match?(@uuid, id),
      do: {:ok, String.downcase(id)},
      else: {:error, "as_client_id is not a client's id"}
  end

  # The cast reads an empty list as unset and fills the default, but a
  # stored empty list says no status is a success, which no call can meet:
  # whether one was stored is the stored settings' (`raw`). The editor
  # leaves the key out when the field is cleared.
  defp success_statuses(_values, %{"success_statuses" => empty}) when empty in [[], nil],
    do: {:error, "success_statuses is a non-empty list"}

  defp success_statuses(values, _raw), do: success_statuses(values["success_statuses"])

  defp success_statuses([_ | _] = entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case Statuses.range(entry) do
        {:ok, range} -> {:cont, {:ok, acc ++ [range]}}
        :error -> {:halt, {:error, "success status #{inspect(entry)} is not 2xx, 201 or 200-204"}}
      end
    end)
  end

  defp success_statuses(_other), do: {:error, "success_statuses is a non-empty list"}

  @trace_contexts ~w(tenant send off)

  # Whether the call carries the trace on the wire: the step's choice, or
  # for "tenant" the exchange's (`OutboundCall.send_traceparent?/2`).
  defp trace_choice(%{trace_context: "send"}), do: true
  defp trace_choice(%{trace_context: "off"}), do: false
  defp trace_choice(_opts), do: :tenant

  ## The runner's view of the step

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  @impl true
  def side_effect?, do: true

  @doc """
  Its calls go through the proxy (`Plugin.Provisional`'s call), so a
  simulation's rules decide what answers them; the step itself runs in one.
  """
  def calls_through_proxy?, do: true

  # The step's templates beside what the schema derives: each header value,
  # labelled by its header as the editor names it (`header Accept`), secret
  # as the URL is. A value without a name is a template still, unlabelled.
  @impl Alternera.Plugin
  def signature(settings, derived) do
    headers =
      settings
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.get("headers")
      |> List.wrap()
      |> Enum.with_index()

    templates =
      for {%{"value" => value} = header, index} <- headers, is_binary(value) do
        label =
          case Map.get(header, "name") do
            name when is_binary(name) -> "header #{name}"
            _none -> nil
          end

        %{text: value, at: ["headers", index, "value"], secrecy: :secret, label: label}
      end

    %{
      derived
      | templates: derived.templates ++ templates,
        writes: derived.writes ++ carried(derived)
    }
  end

  # The Content-Type a whole-body row carries (`carried_type/2`), declared
  # beside the body it goes with, as Authorize declares its header; not
  # when a row of the step writes that header itself, in any case, since
  # the step then carries none.
  defp carried(derived) do
    for %{location: %{in: kind, path: nil}} <- derived.writes,
        kind in [:request_body, :response_body],
        location = content_type_location(kind),
        not Enum.any?(derived.writes, &writes_content_type?(%{to: &1.location}, location)),
        uniq: true,
        do: %{location: location, at: []}
  end

  # In a request phase that runs provisionally the step waits for the
  # deciding pass; in a preview it says what it would call; else it calls.
  @impl true
  def call(inputs, opts, context) do
    cond do
      Map.get(context, :provisional?) == true ->
        {:ok, [], %{deferred: true, needs_body: true}}

      # The runner has an answer for the call this run builds
      # (`Testing.RecordedAnswers`), so it is given the call whole,
      # and one that cannot be built fails as a live one does.
      is_function(Map.get(context, :call_answers)) ->
        with {:ok, request} <- resolve_call(inputs, opts),
             do:
               {:ok, [],
                inputs |> would_call(opts) |> Map.put(:built_call, built_call(request, opts))}

      Map.get(context, :dry_run?) == true ->
        {:ok, [], would_call(inputs, opts)}

      true ->
        run(inputs, Map.put(opts, :phase, Map.get(context, :phase)), context)
    end
  end

  ## The record of a call, and a recorded call replayed

  # The record is what a preview saves of the step it plays
  # (`Pipelines.Runner` reads the `:record` extra under `play?` only); on
  # live traffic nothing reads it, and building it walked both bodies
  # (`String.valid?/1` over up to 16 MiB) and base64-encoded their copies
  # on every call. A saved output from live traffic comes from the call's
  # own recorded exchange instead (`replay_recorded/2`).
  defp record_if_played(request, response, context) do
    if Map.get(context, :play?) == true, do: record(request, response)
  end

  # The request as the step built it and the response as it came, JSON-ready.
  defp record(request, response) do
    %{
      "request" => %{
        "method" => request.method,
        "url" => Map.get(request, :shown_url, request.url),
        "headers" => header_pairs(request.headers),
        "body" => SavedOutput.copy_body(request.body)
      },
      "response" => %{
        "status" => response.status,
        "headers" => header_pairs(response.headers),
        "body" => SavedOutput.copy_body(response.body),
        "exchange_id" => response.exchange_id
      }
    }
  end

  defp header_pairs(headers), do: Enum.map(headers, fn {name, value} -> [name, value] end)

  @impl true
  def replay_recorded(opts, exchange) do
    with {:ok, response_body} <- replayed_body(opts, exchange) do
      request_body =
        case recorded_body(exchange, :request) do
          {:ok, body} -> body
          {:error, _reason} -> <<>>
        end

      status = Map.get(exchange, :status_code)
      response_headers = header_list(Map.get(exchange, :response_headers))

      response = %{
        status: status,
        headers: response_headers,
        body: response_body,
        exchange_id: exchange |> Map.get(:id) |> to_string()
      }

      request = %{
        method: exchange |> Map.get(:method) |> to_string() |> String.upcase(),
        url: Map.get(exchange, :url),
        headers: header_list(Map.get(exchange, :request_headers)),
        body: request_body
      }

      summary = %{
        calls: [
          %{
            exchange_id: response.exchange_id,
            method: request.method,
            url: request.url,
            status: status,
            attempt: 1
          }
        ],
        attempts: 1,
        status: status
      }

      {:ok, written(opts, response), with_marks(summary, opts), record(request, response)}
    end
  end

  @doc """
  What a live call answered as `exchange` fails the step with, or nil when
  the step takes the answer: a status outside `success_statuses` (and no
  redirect the step would follow) is the `http_status` failure a live call
  gives, `extra` the map that failure carries (the status, the outputs
  the rows pick from, `request` and `response`, its body within the error
  body cap). `retry?` says whether the step's `retry` covers the answer,
  `max_attempts` how many attempts it allows, and `renews?` whether a live
  step would renew its token and call once more (a 401 to a step that
  authorizes, `renewed/8`).

  A pipeline test's run asks it of each call stub
  (`Pipelines.ApiActions.call_failure/4`) and takes the step's next stub
  for each attempt; `replay_recorded/2`, which the editor's preview and
  "Use the recorded call" share, replays any status as it was recorded. No
  token is fetched and no redirect is followed.
  """
  @spec replay_failure(map(), map()) ::
          nil
          | %{
              type: String.t(),
              message: String.t(),
              extra: map(),
              retry?: boolean(),
              max_attempts: pos_integer(),
              renews?: boolean()
            }
  def replay_failure(opts, exchange) do
    status = Map.get(exchange, :status_code)

    cond do
      not is_integer(status) -> nil
      success?(status, opts.success_statuses) -> nil
      status in @redirect_statuses and opts.follow_redirects -> nil
      true -> replayed_failure(opts, exchange, status)
    end
  end

  @doc """
  The call a live step would make after `request` was answered as
  `exchange`, a redirect it follows: `{:ok, request}`, nil when the answer is
  none it follows, or `{:error, message}` when it would fail there. `hops` is
  how many it has followed. For a run whose calls a recording answers.
  """
  @spec replay_redirect(map(), map(), map(), non_neg_integer()) ::
          {:ok, map()} | {:error, String.t()} | nil
  def replay_redirect(opts, request, exchange, hops) do
    status = Map.get(exchange, :status_code)

    if status in @redirect_statuses and opts.follow_redirects and
         not success?(status, opts.success_statuses),
       do: next_hop(request, header_list(Map.get(exchange, :response_headers)), status, hops)
  end

  defp next_hop(request, headers, status, hops) do
    with true <- hops < @max_redirects,
         {:ok, url} <- redirect_url(request.url, headers),
         true <- same_origin?(url, request.url) do
      {:ok, redirected(request, url, status)}
    else
      false -> {:error, redirect_refused(status)}
      :error -> {:error, "the call answered #{status} without a usable Location"}
    end
  end

  defp replayed_failure(opts, exchange, status) do
    body =
      case recorded_body(exchange, :response) do
        {:ok, body} -> body
        {:error, _reason} -> <<>>
      end

    response =
      keep_error_body(
        %{
          status: status,
          headers: header_list(Map.get(exchange, :response_headers)),
          body: body,
          exchange_id: with(id when not is_nil(id) <- Map.get(exchange, :id), do: to_string(id))
        },
        opts
      )

    # A recording holds the body decoded beside the headers it came with.
    judged = %{response | headers: ContentCoding.decoded_headers(response.headers)}
    result = {:error, "http_status", "the call answered #{status}", status, judged}

    extra =
      opts
      |> failed_outputs(status, response)
      |> Map.put(:response, response_details(response))
      |> with_replayed_request(exchange)

    %{
      type: "http_status",
      message: "the call answered #{status}",
      extra: extra,
      retry?: Retry.again?(result, opts.retry),
      max_attempts: opts.retry.max_attempts,
      renews?: status == 401 and Map.get(opts, :authorize) == true
    }
  end

  # The call as the stub holds it, when it holds one (`error.request`).
  defp with_replayed_request(extra, exchange) do
    case {Map.get(exchange, :method), Map.get(exchange, :url)} do
      {method, url} when not is_nil(method) and is_binary(url) and url != "" ->
        request = %{method: method |> to_string() |> String.upcase(), url: url}
        Map.put(extra, :request, call_details(request))

      _no_call ->
        extra
    end
  end

  # A step no row of which takes the body replays without it when the
  # recorded body cannot be read.
  defp replayed_body(opts, exchange) do
    case {recorded_body(exchange, :response), opts.target} do
      {{:error, _reason}, nil} -> {:ok, <<>>}
      {result, _target} -> result
    end
  end

  defp recorded_body(exchange, side) do
    case Outbound.recorded_body(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, message} -> {:error, "the recorded #{side} body " <> message}
    end
  end

  defp header_list(headers) when is_map(headers),
    do: Enum.flat_map(headers, fn {name, value} -> header_values(name, value) end)

  defp header_list(headers) when is_list(headers),
    do: Enum.flat_map(headers, fn {name, value} -> header_values(name, value) end)

  defp header_list(_headers), do: []

  defp header_values(name, values) when is_list(values),
    do: Enum.map(values, &{to_string(name), to_string(&1)})

  defp header_values(name, value), do: [{to_string(name), to_string(value)}]

  # A preview sends nothing: the step says what it would call, as whom, and
  # the call's fingerprint, so a saved output can be told stale.
  defp would_call(inputs, opts) do
    {url, fingerprint, call} =
      case resolve_call(inputs, opts) do
        {:ok, request} ->
          {request.shown_url, fingerprint(request),
           %{method: request.method, url: request.shown_url}}

        {:error, _type, message} ->
          {"(#{message})", nil, nil}

        {:error, _type, message, _extras} ->
          {"(#{message})", nil, nil}
      end

    with_marks(
      %{
        would_call: "#{opts.method} #{url}",
        as_client_id: opts.as_client_id,
        targets: Enum.map(rows(opts), &describe_row/1),
        writes_response: writes_response?(rows(opts)),
        fingerprint: fingerprint,
        call: call
      },
      opts
    )
  end

  # `authorize?`: a live call would also carry the token of the tenant's
  # auth profile, which a dry run does not fetch.
  defp built_call(request, opts) do
    request
    |> Map.take([:method, :url, :headers, :body])
    |> Map.put(:authorize?, Map.get(opts, :authorize) == true)
  end

  # Whether a row writes the response: the call that would fill it is not
  # made, so a flow that answers with it must not read as having no answer
  # (`Runner.building_answer/2`).
  defp writes_response?(rows) do
    Enum.any?(rows, &(&1.to.in in [:response_status, :response_headers, :response_body]))
  end

  # The variables the step's header rows write, for the header's own
  # redaction and masking (`Pipelines.StepVars.header_marks/1`): variable
  # name to the header's lower-case name, `"*"` for all of them.
  defp with_marks(summary, opts) do
    case header_marks(rows(opts)) do
      marks when marks == %{} -> summary
      marks -> Map.put(summary, :header_vars, marks)
    end
  end

  defp header_marks(rows) do
    for %{output: "headers", key: key, to: %{in: :vars, name: name}} <- rows,
        into: %{},
        do: {name, key || "*"}
  end

  # What an `http_status` failure carries: the status, the outputs the
  # rows pick from (the SDK selects them, `Targets.selected/2`; the body is
  # released and none of them takes it) and the marks of the header rows.
  defp failed_outputs(opts, status, response) do
    %{
      status: status,
      outputs: %{"status" => response.status, "headers" => Location.headers(response)},
      header_vars: header_marks(rows(opts))
    }
  end

  defp describe_row(%{output: output, key: nil, to: to}),
    do: "#{output} → #{Location.describe(to)}"

  defp describe_row(%{output: output, key: key, to: to}),
    do: "#{output} #{key} → #{Location.describe(to)}"

  @doc """
  The fingerprint of a resolved call (`Plugin.Provisional.SavedOutput.fingerprint/1`, a keyed
  HMAC) of its method, URL, headers (names lowercased, sorted with their
  values), body and client. The dry run and the real run compute it from the
  same request, so equal fingerprints mean the same call. A secret reference
  counts as the setting writes it, without the exchange's token
  (`Plugin.Provisional.Outbound.unstamp/1`), which differs on every exchange. A
  body held in a file is hashed as its bytes, streamed from the file, and
  not unstamped: it is the client's body as it came, which no step
  stamped (a step's result is in memory).
  """
  @spec fingerprint(map()) :: String.t()
  def fingerprint(request) do
    headers =
      request.headers
      |> Enum.map(fn {name, value} -> {String.downcase(name), Outbound.unstamp(value)} end)
      |> Enum.sort()

    SavedOutput.fingerprint([
      request.method,
      Outbound.unstamp(request.url),
      headers,
      fingerprint_body(request.body),
      request.as_client_id
    ])
  end

  defp fingerprint_body({:file, _path, _size} = body), do: body
  defp fingerprint_body(body), do: body |> Body.wrap() |> Body.read() |> Outbound.unstamp()

  ## The call

  # The call as the step sends it, resolved against the exchange: the
  # request `Outbound.call/3` sends, the URL as the step's records show it
  # (a secret reference as written where the URL holds it percent-encoded)
  # and the templates it was built from, so the call's exchange starts out
  # knowing which of its parts may hold a stamped secret reference
  # (`references`).
  defp resolve_call(inputs, opts) do
    with {:ok, origin, path} <- resolve_path(inputs, opts),
         {:ok, body, content_type} <- outgoing_body(inputs, opts) do
      {:ok,
       %{
         method: opts.method,
         url: origin <> path,
         shown_url: origin <> shown_path(path),
         headers: outgoing_headers(inputs, opts.headers, content_type),
         body: body,
         as_client_id: opts.as_client_id,
         redact_credentials?: false,
         references: %{
           url: opts.origin <> opts.path,
           header_values: Enum.map(opts.headers, fn {_name, value, _index} -> value end),
           source: opts.source
         }
       }}
    end
  end

  defp run(inputs, opts, context) do
    time_left = Map.get(context, :time_left_ms, 10_000)
    deadline = System.monotonic_time(:millisecond) + time_left - call_reserve_ms(time_left)

    with {:ok, request} <- resolve_call(inputs, opts),
         {:ok, sent, authorized?, token_us} <- with_token(request, opts, context, nil) do
      opts =
        opts
        |> Map.put(:response_cap, response_cap(opts.target, context))
        |> Map.put(:tenant_id, Map.get(context, :tenant_id))

      {result, calls, token_us} =
        sent
        |> attempts(opts, context, deadline, 1, [])
        |> renewed(request, sent, opts, context, authorized?, deadline, token_us)

      outbound_us = outbound_us(calls) + token_us
      calls = Enum.reverse(calls)

      summary = %{
        calls: calls,
        attempts: length(calls),
        fingerprint: fingerprint(request),
        outbound_us: outbound_us
      }

      case result do
        {:ok, response} ->
          kept? = StepOutputs.reads?(Map.get(context, :outputs_read), "body")
          {writes, outputs} = written_and_values(opts, response, kept?)
          record = record_if_played(request, response, context)
          summary = summary |> Map.put(:status, response.status) |> with_marks(opts)
          {:ok, writes, summary, %{outputs: outputs, record: record}}

        # A status the step does not take: what the To rows select from
        # that response, but its body, goes on the error (`error.outputs`);
        # the call and the response, its body bounded, go on it too
        # (`error.request`, `error.response`).
        {:error, type, message, status, response} ->
          extra =
            opts
            |> failed_outputs(status, response)
            |> Map.merge(%{
              request: call_details(request),
              response: response_details(response),
              outbound_us: outbound_us,
              calls: calls
            })

          {:error, type, message, extra}

        # A call a container refused carries its status and when to try
        # again (`CallAdapter.enter_all/2`).
        {:error, type, message, %{} = refusal} ->
          {:error, type, message,
           Map.merge(refusal, %{
             request: call_details(request),
             outbound_us: outbound_us,
             calls: calls
           })}

        # A failure without a response (`connection`, `timeout`, …) carries
        # the call it was making, and its status when it has one.
        {:error, type, message, status} ->
          {:error, type, message,
           with_status(
             %{request: call_details(request), outbound_us: outbound_us, calls: calls},
             status
           )}
      end
    else
      {:error, "auth_failed", message, request} ->
        {:error, "auth_failed", message, %{request: call_details(request)}}

      {:error, "auth_failed", message, request, token_us} ->
        {:error, "auth_failed", message, %{request: call_details(request), outbound_us: token_us}}

      other ->
        other
    end
  end

  defp with_status(extra, status) when is_integer(status), do: Map.put(extra, :status, status)
  defp with_status(extra, _none), do: extra

  # With `authorize`, the call carries the token of the tenant's auth profile
  # for its URL (`Plugin.Provisional.Credentials.for_call/3`, the profile a
  # replay to that URL would use) in its `Authorization` header, and is
  # recorded with its credentials redacted (`redact_credentials?`). Only the
  # copy that is sent holds the token: the step's records, its fingerprint
  # and its error take the request as the step built it. No profile, no
  # licence for profiles, no token, or a call made on the profile's own
  # token request, and the call is not sent: `auth_failed`. `rejected`, the
  # Authorization value a first call was answered 401 with, renews the
  # token. The time a fetch took comes back too, as the call's outbound
  # time.
  defp with_token(request, %{authorize: true}, context, rejected) do
    case Credentials.for_call(context, Outbound.unstamp(request.url), renew: rejected) do
      {:ok, %{value: value, outbound_us: time_us}} ->
        sent = %{
          request
          | headers: put_authorization(request.headers, value),
            redact_credentials?: true
        }

        {:ok, sent, true, time_us}

      {:error, message} ->
        {:error, "auth_failed", message, request}

      {:error, message, time_us} ->
        {:error, "auth_failed", message, request, time_us}
    end
  end

  defp with_token(request, _opts, _context, _rejected), do: {:ok, request, false, 0}

  # The token's value in the first Authorization header, kept as the step
  # spelled it; any other Authorization header dropped; added when there
  # is none.
  defp put_authorization(headers, value) do
    {reversed, replaced?} =
      Enum.reduce(headers, {[], false}, fn {name, current}, {acc, replaced?} ->
        cond do
          not authorization?(name) -> {[{name, current} | acc], replaced?}
          replaced? -> {acc, true}
          true -> {[{name, value} | acc], true}
        end
      end)

    headers = Enum.reverse(reversed)
    if replaced?, do: headers, else: headers ++ [{"Authorization", value}]
  end

  defp authorization?(name), do: String.downcase(name) == "authorization"

  # A 401 to a call that carried a profile's token: the token may have been
  # revoked before it expired, so the call is made once more with a new one
  # (`renew`, the rejected value), as an OAuth client refreshes on a 401.
  # The renewed call is a fresh round of the step's retry policy; a 401 to
  # it is the step's `http_status` failure. A 401 the forward side already
  # renewed for, its Authorize step on the call's host having sent the call
  # once more (`auth_renewal`, `Proxy.ForwardCall`), is not renewed again.
  # A new token's fetch, failed or not, adds to `token_us`.
  defp renewed(
         {{:error, "http_status", _message, 401, %{auth_renewal: _outcome}} = result, calls},
         _request,
         _sent,
         _opts,
         _context,
         _authorized?,
         _deadline,
         token_us
       ),
       do: {result, calls, token_us}

  defp renewed(
         {{:error, "http_status", _message, 401, _response} = result, calls},
         request,
         sent,
         opts,
         context,
         true = _authorized?,
         deadline,
         token_us
       ) do
    case with_token(request, opts, context, authorization_value(sent.headers)) do
      {:ok, renewed, _authorized?, time_us} ->
        {result, calls} = renewed_attempts(renewed, opts, context, deadline, calls)
        {result, calls, token_us + time_us}

      {:error, "auth_failed", _message, _request, time_us} ->
        {result, calls, token_us + time_us}

      _no_token ->
        {result, calls, token_us}
    end
  end

  defp renewed(
         {result, calls},
         _request,
         _sent,
         _opts,
         _context,
         _authorized?,
         _deadline,
         token_us
       ),
       do: {result, calls, token_us}

  # The renewed call's attempts are numbered after the first round's in the
  # step's calls, and get the retry policy's attempts of their own.
  defp renewed_attempts(request, opts, context, deadline, calls) do
    {result, renewed_calls} = attempts(request, opts, context, deadline, 1, [])
    offset = length(calls)
    renumbered = Enum.map(renewed_calls, &Map.update!(&1, :attempt, fn n -> n + offset end))
    {result, renumbered ++ calls}
  end

  defp authorization_value(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == "authorization", do: value
    end)
  end

  # Each `${…}` in the path and query is resolved on its own and
  # percent-encoded, so a `#`, `?`, a space, `&` or `=` in a value stays
  # data and cannot end the path or start a query parameter. `/` is kept,
  # so `${path}` reads as a path; a path value (`${path.<name>}`) encodes
  # its `/` as well, since it was one segment. A value with a `.` or `..` segment is
  # refused (`invalid_request`): encoding its dots would not stop a service
  # that decodes before it resolves them from reaching another path. The
  # text around the templates is sent as written.
  # A `${…}` placeholder or a tenant variable (`{{NAME}}`,
  # `{{secret.NAME}}`): each resolved and encoded on its own.
  #
  # The origin comes first: a plain variable in it (`init/1`) resolved in
  # the request's environment, and refused unless what it gives is still
  # one scheme, host and port (`invalid_request`).
  defp resolve_path(inputs, opts) do
    {origin_parts, parts} =
      inputs
      |> Inputs.resolve_each(["url"])
      |> split_origin(opts.origin)

    with {:ok, origin} <- resolved_origin(origin_parts, opts.origin),
         {:ok, path} <- resolved_path(parts) do
      {:ok, origin, path}
    end
  end

  defp resolved_path(parts) do
    parts =
      Enum.map(parts, fn
        {:reference, "${path." <> _, value} -> {:segment, value}
        {:reference, _reference, value} -> {:value, value}
        {:text, text} -> {:text, text}
      end)

    if Enum.any?(parts, &dot_segment?/1) do
      {:error, "invalid_request", "a template value in the URL holds a . or .. segment"}
    else
      resolved =
        Enum.map_join(parts, fn
          {:segment, value} -> encode_segment(value)
          {:value, value} -> encode_value(value)
          {:text, text} -> text
        end)

      {:ok, if(String.starts_with?(resolved, ["/", "?"]), do: resolved, else: "/" <> resolved)}
    end
  end

  # The URL's parts split where its origin as written ends: the parts that
  # spell it, and the path and query after. A text part may hold the end
  # of the origin and the start of the path.
  defp split_origin(parts, origin), do: split_origin(parts, byte_size(origin), [])

  defp split_origin(rest, 0, taken), do: {Enum.reverse(taken), rest}
  defp split_origin([], _left, taken), do: {Enum.reverse(taken), []}

  defp split_origin([{:text, text} | rest], left, taken) when byte_size(text) > left do
    <<head::binary-size(^left), tail::binary>> = text
    {Enum.reverse([{:text, head} | taken]), [{:text, tail} | rest]}
  end

  defp split_origin([{:text, text} = part | rest], left, taken),
    do: split_origin(rest, left - byte_size(text), [part | taken])

  defp split_origin([{:reference, reference, _value} = part | rest], left, taken),
    do: split_origin(rest, left - byte_size(reference), [part | taken])

  defp resolved_origin([{:text, origin}], origin), do: {:ok, origin}

  defp resolved_origin(parts, written) do
    origin =
      Enum.map_join(parts, fn
        {:text, text} -> text
        {:reference, _reference, value} -> to_string(value)
      end)

    case Regex.run(~r{\A(https?)://([^/?#@\s]+)\z}, origin) do
      [_, scheme, authority] ->
        case URI.new("#{scheme}://#{authority}/") do
          {:ok, %URI{host: host}} when is_binary(host) and host != "" -> {:ok, origin}
          _invalid -> bad_origin(written, origin)
        end

      nil ->
        bad_origin(written, origin)
    end
  end

  defp bad_origin(written, origin) do
    {:error, "invalid_request",
     "the url's origin #{written} resolves to #{inspect(origin)}, not a scheme, host and port"}
  end

  # The path as the step's records show it: a secret reference percent-
  # encoded by `resolve_path/2` shown as the setting writes it,
  # `{{secret.NAME}}`, without the exchange's token. The call itself goes
  # out stamped and encoded; the door it reaches resolves either form
  # (`Pipelines.WireSecrets`).
  defp shown_path(path),
    do: Regex.replace(@encoded_reference, Outbound.unstamp(path), "{{secret.\\1}}")

  # A path value is one segment, sent with its `/` encoded, but a service
  # that decodes before it resolves reads `..%2Fadmin` as `../admin`: it
  # is split on `/` as any other value is.
  defp dot_segment?({kind, value}) when kind in [:value, :segment],
    do: Enum.any?(String.split(value, "/"), &(&1 in [".", ".."]))

  defp dot_segment?({:text, _text}), do: false

  defp encode_value(value), do: URI.encode(value, &(URI.char_unreserved?(&1) or &1 == ?/))

  # A path value (`${path.<name>}`) was one segment of the request path,
  # decoded: written into the URL it is one segment again, its `/`
  # encoded too (`x/y` goes out as `x%2Fy`, decision D4).
  defp encode_segment(value), do: URI.encode(value, &URI.char_unreserved?/1)

  defp outgoing_body(_inputs, %{source: nil}), do: {:ok, <<>>, nil}

  # A whole body held in a file goes as its handle: `ForwardCall` sends it
  # a chunk at a time. The file is the exchange's held body, released by
  # the codec that spooled it, never by the call.
  defp outgoing_body(inputs, %{source: source} = opts) do
    case Inputs.read(inputs, source) do
      {:ok, {:file, _path, _size} = body} ->
        {:ok, body, nil}

      {:ok, text} when is_binary(text) ->
        {:ok, text, nil}

      {:ok, value} ->
        {:ok, Jason.encode!(value), "application/json"}

      :missing ->
        {:ok, <<>>, nil}

      # No room to read a JSON path of a spooled body: the application's
      # load (503 with a `Retry-After` for a request) or a body that could
      # never fit, answered as the application answers its own.
      {:error, {:claim_refused, kind, message}} ->
        {type, extras} = Map.pop!(Host.claim_refusal(kind, Map.get(opts, :phase)), :type)
        {:error, type, "the #{Location.describe(source)} cannot be read: #{message}", extras}

      {:error, reason} ->
        {:error, "invalid_source", "the #{Location.describe(source)} cannot be read: #{reason}"}
    end
  end

  # Each value resolved by its stored place, the template `signature/2`
  # declares; a value without a reference is sent as it is.
  defp outgoing_headers(inputs, headers, content_type) do
    resolved =
      Enum.map(headers, fn {name, value, index} ->
        if references?(value),
          do: {name, Inputs.resolve(inputs, ["headers", index, "value"])},
          else: {name, value}
      end)

    has_type? = Enum.any?(resolved, fn {name, _} -> String.downcase(name) == "content-type" end)

    if content_type && not has_type?,
      do: resolved ++ [{"content-type", content_type}],
      else: resolved
  end

  # The most of the response body the call reads. A whole-body target
  # becomes the body the exchange holds (spooled past the threshold), so
  # the step's pipeline's body limit raises it (the application's ceiling
  # when the pipeline sets none, never without end); a JSON path
  # or a variable is read whole into memory, so it stays at
  # `Outbound.max_response_bytes/0` (16 MiB), as does a pipeline
  # without a limit or with a smaller one.
  defp references?(value), do: String.contains?(value, "${") or String.contains?(value, "{{")

  defp response_cap(target, context) do
    default = Outbound.max_response_bytes()

    case {whole_body?(target), Map.get(context, :body_max_bytes)} do
      {true, limit} when is_integer(limit) -> max(limit, default)
      _ -> default
    end
  end

  defp whole_body?(%{in: kind, path: nil}) when kind in [:request_body, :response_body],
    do: true

  defp whole_body?(_target), do: false

  # A whole body takes the response as it came (a spooled one as its file,
  # `Plugin.Body`, which the exchange then holds); a JSON path or a
  # variable takes JSON when the body is JSON, a spooled one read whole,
  # bounded by the call's cap, and its file removed.
  defp written_value(%{in: kind, path: nil}, response)
       when kind in [:request_body, :response_body],
       do: response.body

  defp written_value(target, %{body: {:file, _path, _size} = body} = response) do
    bytes = Body.read(body)
    Body.release(body)
    written_value(target, %{response | body: bytes})
  end

  defp written_value(_target, %{body: body}) do
    case JsonPath.decode(body) do
      {:ok, json} -> json
      {:error, _reason} -> body
    end
  end

  ## Attempts, statuses and redirects

  defp attempts(request, opts, context, deadline, attempt, calls) do
    {result, calls} =
      case attempt_deadline(opts.retry, deadline) do
        ^deadline ->
          follow(request, opts, context, deadline, attempt, 0, calls)

        own ->
          request
          |> follow(opts, context, own, attempt, 0, calls)
          |> attempt_timed_out(own, opts.retry.attempt_timeout_ms)
      end

    if attempt < opts.retry.max_attempts and Retry.again?(result, opts.retry) do
      delay = max(delay_ms(opts.retry, attempt), retry_after_ms(result))

      if remaining(deadline) > delay do
        Process.sleep(delay)
        attempts(request, opts, context, deadline, attempt + 1, calls)
      else
        {result, calls}
      end
    else
      {result, calls}
    end
  end

  # When an attempt has a time of its own (`attempt_timeout_ms`), it ends
  # at that or at the step's, whichever comes first; the step's deadline
  # itself when the step's comes first, so a timeout then is the step's.
  defp attempt_deadline(%{attempt_timeout_ms: nil}, deadline), do: deadline

  defp attempt_deadline(%{attempt_timeout_ms: ms}, deadline),
    do: min(deadline, System.monotonic_time(:millisecond) + ms)

  # A timeout of an attempt cut off by its own time says so: the step's
  # time may be far from over, and the next attempt goes ahead. A timeout
  # that came back before then (the service's own) keeps its message.
  defp attempt_timed_out({{:error, "timeout", message, status}, calls} = result, own, ms) do
    if remaining(own) == 0,
      do: {{:error, "timeout", attempt_message(message, ms), status}, calls},
      else: result
  end

  defp attempt_timed_out(result, _own, _ms), do: result

  # The forward side and `follow/7` word a timeout by the time they were
  # given, which here is the attempt's; any other reason (a guard's turn
  # waited for) keeps its words, with the attempt's time added.
  defp attempt_message("no complete response" <> _, ms),
    do: "no complete response within the attempt's #{ms} ms"

  defp attempt_message("the step's time ran out" <> _, ms),
    do: "the attempt's #{ms} ms ran out before the call"

  defp attempt_message(message, ms), do: "#{message}, within the attempt's #{ms} ms"

  # One attempt (`Outbound.call/3`), past the guards of the containers
  # around the step (`Pipelines.Guards`): what came back is reported to
  # them, and the time waiting for a turn is on the call's record. A call
  # that never left (refused, or out of time waiting for its turn) is no
  # call of the step's.
  defp follow(request, opts, context, deadline, attempt, hops, calls) do
    case remaining(deadline) do
      0 ->
        {{:error, "timeout", "the step's time ran out before the call", 504}, calls}

      left ->
        started = System.monotonic_time(:microsecond)

        result =
          Outbound.call(context, request,
            as: {:client, request.as_client_id},
            timeout_ms: left,
            cap: opts.response_cap,
            send_traceparent: trace_choice(opts),
            redact_credentials?: request.redact_credentials?,
            references: request.references
          )

        spent_us = System.monotonic_time(:microsecond) - started
        sent(result, request, opts, context, deadline, {attempt, hops}, calls, spent_us)
    end
  end

  defp sent(
         {:error, "timeout", _message, %{sent: false}},
         _request,
         _opts,
         _context,
         _deadline,
         _at,
         calls,
         _us
       ),
       do: {{:error, "timeout", "the step's time ran out before the call", 504}, calls}

  defp sent(
         {:error, type, message, %{sent: false} = refusal},
         _request,
         _opts,
         _context,
         _deadline,
         _at,
         calls,
         _us
       ),
       do: {{:error, type, message, Map.take(refusal, [:status, :retry_after_ms])}, calls}

  defp sent(result, request, opts, context, deadline, {attempt, hops}, calls, spent_us) do
    waited_us = waited_us(result)
    record = call_record(request, result, attempt, spent_us - waited_us)

    record =
      if waited_us >= 1000,
        do: Map.put(record, :waited_ms, div(waited_us, 1000)),
        else: record

    calls = [record | calls]

    case result do
      {:ok, response} ->
        settle(
          Map.delete(response, :waited_us),
          request,
          opts,
          context,
          deadline,
          {attempt, hops},
          calls
        )

      {:error, type, message} ->
        {{:error, type, message, error_status(type)}, calls}

      {:error, type, message, %{}} ->
        {{:error, type, message, error_status(type)}, calls}
    end
  end

  defp waited_us({:ok, response}), do: Map.get(response, :waited_us, 0)
  defp waited_us({:error, _type, _message, details}), do: Map.get(details, :waited_us, 0)
  defp waited_us(_result), do: 0

  # The pause a 429 or 503 asks for before the next attempt; 0 for any other.
  defp retry_after_ms({:error, "http_status", _message, status, response}),
    do: Outbound.retry_after_ms(status, response.headers) || 0

  defp retry_after_ms(_result), do: 0

  # A response that is not the step's result gives up its body: one the
  # call spooled to a file (`Proxy.ForwardCall`) is removed.
  defp settle(%{status: status} = response, request, opts, context, deadline, at, calls) do
    cond do
      success?(status, opts.success_statuses) ->
        {decoded(response, opts, context), calls}

      status in @redirect_statuses and opts.follow_redirects ->
        release_body(response)
        redirect(response, request, opts, context, deadline, at, calls)

      true ->
        response = keep_error_body(response, opts)
        release_body(response)
        {{:error, "http_status", "the call answered #{status}", status, response}, calls}
    end
  end

  # The step's result decoded (`Request.ContentCoding`): a coding it cannot
  # decode fails the step `unsupported_encoding`, logged, and the body goes.
  defp decoded(response, opts, context) do
    cap = Map.get(opts, :response_cap) || Outbound.max_response_bytes()

    case ContentCoding.decode(response, cap, Map.get(context, :body_spool)) do
      {:ok, response} ->
        {:ok, response}

      {:error, type, message} ->
        Logger.warning("Request step to #{inspect(Map.get(opts, :origin))}: #{message} (#{type})")
        release_body(response)
        {:error, type, message, response.status}
    end
  end

  # The call as the error names it (`error.request`): the URL as the step's
  # records show it, so a secret reference is the reference, split into
  # scheme, host, port and path, and the query by name.
  defp call_details(request) do
    uri = request |> Map.get(:shown_url, request.url) |> Outbound.unstamp() |> URI.parse()
    host = if uri.host && String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host

    %{
      "method" => request.method,
      "url" => "#{uri.scheme}://#{host}#{port_part(uri.port)}#{uri.path || "/"}",
      "query" => query_params(uri.query)
    }
  end

  # The step's URL is http(s) with a host (`init/1`), so the port is always
  # known; a URL without one is written without it rather than as `:`.
  defp port_part(port) when is_integer(port), do: ":#{port}"
  defp port_part(_port), do: ""

  # The query by name, as `Plugin.Location` reads one: a parameter sent
  # twice is its values joined with ", ". Built while the step reports a
  # failure, so it never raises: a component that is not valid
  # percent-encoding (`%zz`, from the setting or a template) is kept as
  # sent.
  defp query_params(nil), do: %{}

  defp query_params(query) do
    query
    |> String.split("&", trim: true)
    |> Enum.reduce(%{}, fn pair, acc ->
      {name, value} =
        case String.split(pair, "=", parts: 2) do
          [name, value] -> {decode_component(name), decode_component(value)}
          [name] -> {decode_component(name), ""}
        end

      Map.update(acc, name, value, &(&1 <> ", " <> value))
    end)
  end

  defp decode_component(text) do
    URI.decode_www_form(text)
  rescue
    ArgumentError ->
      Logger.warning(
        "Request step: a query component of a failed call is not valid percent-encoding; " <>
          "error.request keeps it as sent"
      )

      text
  end

  # The response that is the failure as the error carries it
  # (`error.response`): its status, headers, content type, the call's
  # exchange id and its body as `keep_error_body/2` read it, JSON when it
  # parses, else text; a body that is not UTF-8 text is left out.
  defp response_details(response) do
    headers = Location.headers(response)

    {body, truncated?} =
      case Map.get(response, :error_body) do
        {kept, truncated?} -> {kept, truncated?}
        nil -> {inline_body(response.body), false}
      end

    %{
      "status" => response.status,
      "headers" => headers,
      "content_type" => Map.get(headers, "content-type"),
      "body" => decoded_error_body(body, truncated?),
      "body_truncated" => truncated?,
      # A body that is not UTF-8 text is left out of `"body"`; this says
      # there was one, so a handler can tell it from an empty response.
      "body_binary" => is_binary(body) and body != "" and not String.valid?(body),
      "exchange_id" => Map.get(response, :exchange_id)
    }
  end

  defp inline_body(body) when is_binary(body), do: body
  defp inline_body({:inline, body}) when is_binary(body), do: body
  defp inline_body(_body), do: nil

  defp decoded_error_body(nil, _truncated?), do: nil

  defp decoded_error_body(body, truncated?) do
    cond do
      not String.valid?(body) -> nil
      truncated? -> body
      true -> written_value(%{in: :vars}, %{body: body})
    end
  end

  # The response body an `http_status` error keeps, read before the body
  # is released: at most the error body cap, cut on a character boundary,
  # and whether it was cut.
  defp keep_error_body(response, opts) do
    cap = error_body_cap(Map.get(opts, :tenant_id))

    bytes =
      case response.body do
        {:file, path, _size} -> read_prefix(path, cap + 1)
        body -> inline_body(body)
      end

    case bytes do
      nil ->
        response

      bytes when byte_size(bytes) > cap ->
        Map.put(response, :error_body, {valid_prefix(binary_part(bytes, 0, cap)), true})

      bytes ->
        Map.put(response, :error_body, {bytes, false})
    end
  end

  defp read_prefix(path, count) do
    case File.open(path, [:read, :binary], &IO.binread(&1, count)) do
      {:ok, data} when is_binary(data) ->
        data

      {:ok, :eof} ->
        <<>>

      other ->
        Logger.warning(
          "Request step could not read a failed call's response body: #{inspect(other)}"
        )

        nil
    end
  end

  # Drops a character the cut split (at most three bytes of one).
  defp valid_prefix(bytes), do: valid_prefix(bytes, 0)

  defp valid_prefix(bytes, dropped) when dropped < 4 do
    if String.valid?(bytes) or bytes == <<>>,
      do: bytes,
      else: valid_prefix(binary_part(bytes, 0, byte_size(bytes) - 1), dropped + 1)
  end

  defp valid_prefix(bytes, _dropped), do: bytes

  # Read only for a failure, so a call that succeeds looks up no setting.
  defp error_body_cap(nil), do: Error.max_body_bytes(nil)

  # Read while a failure is reported, so it never raises: a tenant whose
  # setting cannot be read gets the default cap.
  defp error_body_cap(tenant_id) do
    Error.max_body_bytes(Host.body_inspect_max_bytes(tenant_id))
  rescue
    error ->
      Logger.warning(
        "Request step: the body inspection cap of tenant #{tenant_id} could not be read " <>
          "for a failed call's error (#{Exception.message(error)}); using the default"
      )

      Error.max_body_bytes(nil)
  end

  defp release_body(%{body: {:file, _path, _size} = body}), do: Body.release(body)
  defp release_body(_response), do: :ok

  # Only to the same origin: a call that carries an auth profile's token
  # (`authorize`) sends the token with every hop, so a redirect elsewhere
  # must never be followed.
  defp redirect(response, request, opts, context, deadline, {attempt, hops}, calls) do
    case next_hop(request, response.headers, response.status, hops) do
      {:ok, request} ->
        follow(request, opts, context, deadline, attempt, hops + 1, calls)

      {:error, message} ->
        {{:error, "http_status", message, response.status, response}, calls}
    end
  end

  defp redirect_refused(status),
    do: "the call redirected #{status} past #{@max_redirects} hops or to another origin"

  # The service writes `Location`: one that does not parse is no redirect.
  defp redirect_url(base, headers) do
    case Enum.find(headers, fn {name, _} -> String.downcase(name) == "location" end) do
      {_name, location} -> merge_location(base, location)
      nil -> :error
    end
  end

  defp merge_location(base, location) do
    case URI.new(location) do
      {:ok, _uri} ->
        {:ok, base |> URI.merge(location) |> URI.to_string()}

      {:error, _part} ->
        # The Location is not logged: a service may put a token in it.
        Logger.warning(
          "[Request] unusable redirect Location (#{byte_size(location)} bytes): not a valid URI"
        )

        :error
    end
  rescue
    error in ArgumentError ->
      Logger.warning(
        "[Request] unusable redirect Location (#{byte_size(location)} bytes): " <>
          Exception.message(error)
      )

      :error
  end

  defp same_origin?(a, b) do
    {ua, ub} = {URI.parse(a), URI.parse(b)}
    ua.scheme == ub.scheme and ua.host == ub.host and ua.port == ub.port
  end

  # 303, and 301/302 after a POST, are re-sent as a GET without a body.
  defp redirected(request, url, status) do
    # The new URL is the service's, not the step's template: shown as it is.
    request = Map.put(request, :shown_url, url)

    if status == 303 or (status in [301, 302] and request.method == "POST"),
      do: %{
        request
        | url: url,
          method: "GET",
          body: <<>>,
          headers: without_body_headers(request.headers)
      },
      else: %{request | url: url}
  end

  # A redirect re-sent without a body no longer describes one.
  defp without_body_headers(headers) do
    Enum.reject(headers, fn {name, _} ->
      String.downcase(name) in ["content-type", "content-encoding", "content-language"]
    end)
  end

  defp success?(status, ranges), do: Enum.any?(ranges, &(status in &1))

  defp delay_ms(%{delay_ms: delay, backoff: "none"}, _attempt), do: delay
  defp delay_ms(%{delay_ms: delay, backoff: "linear"}, attempt), do: delay * attempt

  defp delay_ms(%{delay_ms: delay, backoff: "exponential"}, attempt),
    do: delay * Integer.pow(2, attempt - 1)

  # The status On error reads from `error.status` for each type.
  defp error_status("blocked"), do: 403
  defp error_status("timeout"), do: 504
  defp error_status(type) when type in ["unavailable", "circuit_open"], do: 503
  defp error_status("throttled"), do: 429

  defp error_status(type)
       when type in ["connection", "response_too_large", "tls", "forward_pipeline_failed"],
       do: 502

  defp error_status(_type), do: nil

  defp call_record(request, result, attempt, time_us) do
    {status, exchange_id} =
      case result do
        {:ok, response} -> {response.status, response.exchange_id}
        {:error, _type, _message, %{exchange_id: exchange_id}} -> {nil, exchange_id}
        {:error, _type, _message, _details} -> {nil, nil}
        {:error, _type, _message} -> {nil, nil}
      end

    %{
      exchange_id: exchange_id,
      method: request.method,
      url: Map.get(request, :shown_url, request.url),
      status: status,
      time_ms: div(time_us, 1000),
      time_us: time_us,
      attempt: attempt
    }
  end

  # The time the step waited on its calls, every attempt and redirect
  # included: the pipeline time's outbound part (`StepOutcomes.outbound_time/1`).
  defp outbound_us(calls), do: calls |> Enum.map(&Map.get(&1, :time_us, 0)) |> Enum.sum()

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # How long before the step's own time is up its calls must be done: a
  # tenth of that time, at most `@call_reserve_ms`, for the step to read
  # what came back and return before the runner stops it.
  @call_reserve_ms 500

  @doc false
  @spec call_reserve_ms(non_neg_integer()) :: non_neg_integer()
  def call_reserve_ms(time_left_ms), do: min(@call_reserve_ms, div(time_left_ms, 10))

  ## The editor and the reference

  @impl true
  def editor, do: {:builtin, :request}

  # The call's own failures (`error_status/1`), its refusals before sending
  # and, with the settings that make them possible, a status outside
  # success_statuses, an unreadable source and an auth profile that fails.
  @impl true
  def raises(settings) when is_map(settings) do
    ["connection", "response_too_large", "tls", "timeout", "unavailable", "blocked"] ++
      ["http_status"] ++
      ["invalid_request", "forward_pipeline_failed", "not_found", "depth_exceeded"] ++
      if(Map.get(settings, "source"), do: ["invalid_source"], else: []) ++
      if Map.get(settings, "authorize", false) in [false, nil], do: [], else: ["auth_failed"]
  end

  def raises(_settings), do: []

  @impl true
  def describe(settings) when is_map(settings) do
    method = Map.get(settings, "method", "GET")
    url = Map.get(settings, "url") || "?"
    "Request: #{method} #{url}"
  end

  def describe(_settings), do: "Request"

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        # A step stored without one is a request step.
        required: false,
        allows: [:request, :response, :answer],
        description:
          "The section the step runs in: request (the default), response, or answer (an Implementation's, a request step whose rows may write the response its flow makes)."
      },
      %{
        key: "method",
        type: :enum,
        required: false,
        values: @methods,
        default: "GET",
        description: "The call's method."
      },
      %{
        key: "url",
        type: :string,
        required: true,
        # The whole URL is one template: its path and query take the
        # tenant's variables, secrets included, and its authority holds
        # none (`init/1`).
        role: :template,
        template_label: "URL",
        description:
          "The URL called, http:// or https://. Its scheme, host and port take only a plain tenant variable (`{{API_HOST}}`), never a template or a secret; the path and query may hold templates (`${var.name}`, `${path}`, `${path.name}` for a value of the pipeline's path template, its `/` encoded too) and tenant variables (`{{NAME}}`, `{{secret.NAME}}`), each value percent-encoded."
      },
      %{
        key: "headers",
        type: :list,
        required: false,
        description:
          "Headers sent with the call; values may hold templates and tenant variables, a credential as a secret one (`Bearer {{secret.API_KEY}}`), which the call's recording shows as the reference. The framing headers (Host, Content-Length, Connection, …) are the proxy's. A credential's value does not belong here: name a secret variable, or let a forward-side pipeline matched on the service's host and the client add it.",
        item: %{
          fields: [
            %{
              key: "name",
              type: :string,
              required: true,
              description: "The header name."
            },
            %{
              key: "value",
              type: :string,
              required: false,
              description: "The value; empty when absent."
            }
          ]
        }
      },
      Location.schema_field(
        "source",
        "The body sent with the call. A value that is not text is sent as JSON. Without one the call has no body.",
        required: false,
        role: :location
      ),
      # As `Location.schema_field/3`, without repeating the shape of a location
      # that `source` and `targets` give (the entry's size, `ContextBudget`).
      %{
        key: "target",
        type: :map,
        required: false,
        configurable: false,
        description:
          "Where the response body is written: a whole body as it came, a JSON path or a variable as JSON when the body is JSON. Required unless `targets` is given. A location, as the `to` of a `targets` row."
      },
      Targets.schema_field(
        outputs(),
        "At least one row; the response body to one place at most. A step whose body row writes its direction's body runs in the body phase, where the response status is no longer written."
      ),
      %{
        key: "as_client_id",
        # Who the call is made as: the step's own choice.
        configurable: false,
        type: :string,
        required: true,
        description:
          "The client the call is made as: one of the tenant's, active, with \"Pipelines may act as this client\" granted. Forward-side pipelines matched on this user run on the call."
      },
      %{
        key: "success_statuses",
        # A list of ranges (`2xx`, `200-204`) and statuses, as text or as
        # numbers (`201`), which no list item says: read by
        # `success_statuses/1`.
        type: :json,
        required: false,
        default: ["2xx"],
        description:
          "The statuses that count as success: `2xx`, `201` or `200-204`; any other status fails the step with `http_status`."
      },
      %{
        key: "follow_redirects",
        type: :boolean,
        required: false,
        default: false,
        description:
          "Whether a redirect is followed: at most #{@max_redirects}, to the same origin, each a call of its own; when off, a redirect is a status like any other."
      },
      %{
        key: "authorize",
        # It changes what the step raises (`auth_failed`): the step's own
        # choice, as the contract asks of such a setting.
        configurable: false,
        type: :boolean,
        required: false,
        default: false,
        description:
          "Whether the call carries, in its Authorization header, the token of the tenant's auth profile for its URL; a 401 gets one more call with a fresh token. No profile, no token, or a call on the profile's own token request fails the step with auth_failed and sends nothing. The credentials are redacted in the recording."
      },
      %{
        key: "retry",
        type: :map,
        required: false,
        fields: [
          %{
            key: "max_attempts",
            type: :integer,
            required: false,
            range: {1, @max_attempts},
            default: 1,
            description: "Attempts, the first included."
          },
          %{
            key: "delay_ms",
            type: :integer,
            required: false,
            range: {0, @max_delay_ms},
            default: 0,
            description: "Wait before the second attempt, ms."
          },
          %{
            key: "backoff",
            type: :enum,
            required: false,
            values: @backoffs,
            default: "none",
            description: "How the wait grows."
          },
          %{
            key: "on",
            # A list of texts, a status also as a number (`409`), which no
            # list item says: read by `Request.Retry.parse/1`.
            type: :json,
            required: false,
            default: ["5xx", "connection", "timeout"],
            description:
              "What is retried: `connection`, `timeout`, `unavailable`, `tls` and statuses (`5xx`, `409`, `500-504`)."
          },
          %{
            key: "when",
            type: :map,
            required: false,
            fields: [
              %{
                key: "path",
                type: :string,
                required: true,
                min_length: 1,
                description: "Where in the body: `$.error.code`, `$.errors.0.message`."
              },
              %{
                key: "operator",
                type: :enum,
                required: false,
                values: Retry.operators(),
                default: "equals",
                description: "As text; case counts."
              },
              %{
                key: "values",
                # A list of texts, a code also as a number, as `on`.
                type: :json,
                required: true,
                description: "One of these must match."
              }
            ],
            description:
              "Retries a status in `on` only when the answer's JSON body holds one of `values` at `path`; a body that is not JSON or too large is not retried. The other outcomes go by `on` alone."
          },
          %{
            key: "attempt_timeout_ms",
            type: :integer,
            required: false,
            range: {1, @max_attempt_timeout_ms},
            description: "One attempt's limit; a `timeout` outcome past it."
          }
        ],
        description:
          "Re-sends the call when an attempt's outcome is in `on`. Every attempt and delay counts against the step's timeout."
      },
      %{
        key: "trace_context",
        type: :enum,
        required: false,
        values: @trace_contexts,
        default: "tenant",
        description:
          "Whether the call carries the exchange's trace as W3C `traceparent` and `tracestate` (replacing the step's own), to match the called service's logs to the recordings: `tenant` follows an earlier Configuration step's `pipeline_calls_send_traceparent`, else the tenant setting; `send` always; `off` never."
      }
    ]
  end
end
