defmodule Alternera.Testing.TestFromExchange do
  @moduledoc """
  Builds the attributes for a mock, spy or probe created from a recorded exchange.

  Four surfaces create tests this way — the monitor's HTTP tab, Search, the
  `Test.create_from_exchange` action behind JSON:API, and the MCP
  `create_test_from_exchange` tool, which does not route through that action.
  Each had grown its own copy, so the same exchange produced a materially
  different test depending on where the operator clicked. All four build here now.

  `AutoMockCreator` is a fifth producer and still builds its own params: it is
  driven by control headers rather than an operator, so it resolves a response
  delay and merges the labels its control header carried. It shares the test-id
  rules (`TestIdHeader`) and the default labels (`default_labels/2`) but not this
  builder — a field added here has to be considered there too.

  All five store the recorded request headers as recorded, credentials included.
  Which headers are too sensitive to keep is the tenant's call and is made once,
  before storage, by `Alternera.DataRedactor`: a test built from a redacted
  exchange inherits `[REDACTED]`, and one built from an unredacted exchange
  copies a value the tenant chose to store. `Alternera.DataMasker` then
  decides what the editor shows. Auto mode used to apply a sixth rule of its own
  — a hardcoded six-name strip list — which only made it disagree with the four
  operator-driven surfaces about the same exchange while protecting nothing the
  source row did not already hold.

  What the four copies disagreed on, and what this module settles:

    * **Conditions** — method, URL, the test-id header for mocks and spies (see
      `Alternera.Testing.TestIdHeader`), then every other `alternera-*`
      header the request carried, except creation instructions and
      `alternera-migration-*`. Two surfaces special-cased only `TEST-SEQ` and
      one dropped the lot. Probes get no conditions at all: `TestMatcher` skips
      them, so conditions on a probe are dead data.
    * **Assertions** — a probe asserts the recorded status code, which is what
      makes one runnable the moment it is created; three surfaces left probes
      with nothing to assert. Mocks and spies assert nothing until edited.
    * **Probe targets** — `target_url`/`target_method` are always set. The
      resource refuses a probe without a target, so creating one from Search
      failed outright and reported "Failed to create assertion".
    * **The source snapshot** — every staleness and drift check reads
      `source_exchange_snapshot`; only the Ash action wrote it, so tests made
      from the UI or MCP were invisible to those checks.
    * **Long metadata** — `user_agent` and the content types are capped to the
      column width. Only the Ash action did this; the others could fail the
      insert on a long header.
    * **Response headers** — a flat map minus the headers the proxy manages
      itself and the `alternera-*` control headers.
    * **Labels** — the same host / method / test-id / test-seq labels auto mode
      attaches (`default_labels/2`). None of the four set any, so a test made by
      hand was invisible to the labels tree and to every label filter beside the
      one the proxy created from the same call.
  """

  require Logger

  alias Alternera.Compression
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.HostPattern
  alias Alternera.HostPattern.Upgrade
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Proxy.ControlHeaders
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalResponse
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Settings
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestIdHeader
  alias Alternera.Testing.Validations.StatusCode

  # Headers the proxy owns on the wire — serving a recorded copy of these would
  # contradict the response actually being sent.
  @proxy_managed_headers [
    "content-length",
    "transfer-encoding",
    "date",
    "connection",
    "keep-alive",
    "host",
    "upgrade",
    "te",
    "trailer",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization"
  ]

  # `alternera-test-*` headers that tell the proxy to create, update or
  # scope a test. They describe the act of creation, not the request's identity,
  # so a test conditioned on one could only ever match another creation request —
  # and `ALTERNERA-TEST-DELETE` would demand a delete instruction to match.
  # Everything else (`TEST-SEQ`, and the labels `TestMatcher` reads) identifies
  # the call and stays.
  @creation_instruction_headers MapSet.new([
                                  "alternera-test-create",
                                  "alternera-test-update",
                                  "alternera-test-delete",
                                  "alternera-test-create-include-url",
                                  "alternera-test-create-exclude-url",
                                  "alternera-test-create-max-depth",
                                  "alternera-test-spy-url",
                                  "alternera-test-mock-url",
                                  "alternera-test-spy-seq",
                                  "alternera-test-exclude-path",
                                  "alternera-test-labels",
                                  "alternera-test-delay",
                                  "alternera-test-assert-request-body",
                                  "alternera-test-assert-request-body-skip"
                                ])

  @doc """
  Whether `name` is one of the headers that instruct the proxy to create,
  update or delete a test (any case): what a test's own request leaves out.

  The call depth header counts too: the door reads it and hides it from
  matching, so a condition on it could never hold, and a recorded H2 request
  still shows it.
  """
  @spec creation_instruction_header?(String.t() | atom()) :: boolean()
  def creation_instruction_header?(name) do
    downcased = String.downcase(to_string(name))

    MapSet.member?(@creation_instruction_headers, downcased) or
      downcased == ForwardCall.depth_header()
  end

  # `alternera-migration-*` headers name one migration run and the call's place
  # in it. The next run sends other values, or none once the migration is over,
  # so a test conditioned on them would only ever match the run it was made from.
  @migration_header_prefix "alternera-migration-"

  @default_priority 100

  # The call's position within a scripted sequence. Carried as a label rather
  # than only as a condition so the tests of one run group together.
  @seq_header "ALTERNERA-TEST-SEQ"

  @doc """
  Attributes for a test of `type` built from `exchange`.

  Accepts `:name` (defaults to the method and URL), `:enabled` (default `true`)
  and `:priority` (default `#{@default_priority}`); a nil or blank option falls
  back to its default. These three are what the create-from-exchange modal lets
  an operator set, and they are the only options that change the result — every
  other attribute is derived from the exchange.

  Also accepts `:test_id`, which pins the mock's or spy's test id instead of
  resolving it from the request. Resolving mints a fresh UUID for a request that
  carried no id, so a caller that shows the id before creating — the modal shows
  it, because a minted id is the reason a new mock matches nothing yet — must
  pin the one it displayed or it would create a test bound to a different id
  than the operator just copied. Ignored for a probe, which carries no test id.
  """
  @spec params(struct() | map(), atom(), String.t() | nil, keyword()) :: map()
  def params(exchange, type, tenant_id, opts \\ []) do
    url = exchange.url || "/"
    test_id = test_id(exchange, type, opts)
    {host_pattern, conditions} = host_and_conditions(exchange, type, test_id)

    base = %{
      tenant_id: tenant_id,
      name: name(exchange, opts[:name]),
      description: "Created from exchange #{exchange.id}",
      enabled: boolean_opt(opts, :enabled, true),
      type: type,
      priority: opts[:priority] || @default_priority,
      host_pattern: host_pattern,
      labels: default_labels(exchange, adopted_test_id(exchange, test_id)),
      conditions: conditions,
      assertions: assertions(exchange, type),
      request_headers: request_headers(exchange, test_id),
      query_params: exchange.query_params,
      request_text_body: exchange.request_text_body,
      request_binary_body: exchange.request_binary_body,
      request_body_file_path: exchange.request_body_file_path,
      request_content_type: Test.cap_metadata(exchange.request_content_type),
      request_body_size: exchange.request_body_size,
      request_storage_type: exchange.request_storage_type,
      request_is_truncated: exchange.request_is_truncated,
      status_code: exchange.status_code,
      response_headers: response_headers(exchange, type, tenant_id),
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: Test.cap_metadata(exchange.response_content_type),
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      response_delay_ms: 0,
      response_content_encoding: response_content_encoding(exchange, type),
      client_ip: exchange.client_ip,
      # `HttpExchange.user_agent` is derived from `request_headers`; read it
      # from the same headers so no caller has to load the calculation.
      user_agent: Test.cap_metadata(HttpExchange.user_agent(exchange.request_headers)),
      created_from_request_id: exchange.id,
      source_exchange_snapshot: ExchangeSnapshot.build_snapshot(exchange),
      source_exchange_snapshot_at: DateTime.utc_now()
    }

    if type == :probe do
      Map.merge(base, %{target_url: url, target_method: exchange.method || "GET"})
    else
      base
    end
  end

  @doc """
  The labels a test built from `exchange` carries.

  The five `AutoMockCreator` attaches in auto mode — the host, the path
  (without its query, which would make a label per call and could carry a
  value the tenant masks; `/` for a URL without one, as the path condition
  reads it), the method, the test id and the call's
  `ALTERNERA-TEST-SEQ` — so a mock created by hand
  from the monitor lands in the same labels tree and answers the same label
  filters as one the proxy created from a control header. Shared with that
  module so the two cannot drift apart again.

  Nil and blank values are dropped rather than stored empty: a probe has no test
  id and a request without the sequence header has no position, and an empty
  label is a filterable value nothing means. `test_id` is whatever the caller
  wants labelled — auto mode labels the id its control header carried, while
  `params/4` labels only an id the request actually sent (see
  `adopted_test_id/2`).
  """
  @spec default_labels(struct() | map(), String.t() | nil) :: map()
  def default_labels(exchange, test_id) do
    uri = URI.parse(exchange.url || "/")

    %{
      "host" => uri.host,
      "path" => if(uri.path in [nil, ""], do: "/", else: uri.path),
      "method" => exchange.method,
      "test-id" => test_id,
      "test-seq" => HeaderUtils.get_header_case_insensitive(exchange.request_headers, @seq_header)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) or value == "" end)
  end

  @doc """
  Whether `name` is a header a test must not carry.

  Either one the proxy owns on the wire — serving a recorded `content-length` or
  `connection` would contradict the response actually being sent — or a
  `alternera-*` control header, which instructs the proxy rather than
  describing the call.

  Shared with the test editor so a header this module drops when building a test
  cannot be typed back in by hand, and so the two lists cannot drift apart.

  ## Examples

      iex> Alternera.Testing.TestFromExchange.reserved_header?("Content-Length")
      true
      iex> Alternera.Testing.TestFromExchange.reserved_header?("ALTERNERA-TEST-ID")
      true
      iex> Alternera.Testing.TestFromExchange.reserved_header?("Accept")
      false
  """
  @spec reserved_header?(String.t() | atom()) :: boolean()
  def reserved_header?(name) do
    downcased = String.downcase(to_string(name))

    downcased in @proxy_managed_headers or ControlHeaders.control?(downcased)
  end

  # The id to label, which is the resolved one only when the request actually
  # carried it. `TestIdHeader.resolve/1` mints a UUID for a request that sent no
  # test-id header — the ordinary case here, since these four surfaces create
  # from whatever traffic the operator clicked. That minted id belongs on the
  # condition and the stored request, where it is the suggestion to start
  # sending, but as a label it would be a value unique to one test: the
  # organize-by picker would offer `test-id` and grouping by it would return a
  # node per test, named by a raw UUID.
  defp adopted_test_id(exchange, test_id) do
    header =
      HeaderUtils.get_header_case_insensitive(
        exchange.request_headers,
        TestIdHeader.header_name()
      )

    if is_binary(test_id) and header == test_id, do: test_id
  end

  # Resolving mints a new UUID whenever the request carried none, so the id is
  # resolved once in `params/4` and threaded through — resolving it again per
  # field would bind the condition to a different id than the stored request's.
  #
  # `resolve_for/2` decides first so a probe still gets `nil` whatever the
  # caller passed: a pinned id on a probe would put a header condition on a type
  # `TestMatcher` never consults.
  defp test_id(exchange, type, opts) do
    case TestIdHeader.resolve_for(exchange.request_headers, type) do
      nil -> nil
      resolved -> pinned_test_id(opts) || resolved
    end
  end

  defp pinned_test_id(opts) do
    case Keyword.get(opts, :test_id) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  @doc "The priority a test built from an exchange carries unless the caller chooses one."
  @spec default_priority() :: pos_integer()
  def default_priority, do: @default_priority

  # The default test name: the method and the URL without its query string.
  defp name(_exchange, custom) when is_binary(custom) and custom != "", do: custom

  defp name(exchange, _custom) do
    "#{exchange.method} #{strip_query(exchange.url || "/")}"
  end

  # The exchange's host, so the test is indexed by host rather than checked
  # on every request; a port other than the scheme's default becomes a Port
  # condition, since the Host field takes none (`HostPattern.Upgrade`).
  # Probes are not matched against requests and get none.
  defp host_and_conditions(exchange, :probe, test_id),
    do: {nil, conditions(exchange, :probe, test_id)}

  defp host_and_conditions(exchange, type, test_id) do
    {:ok, host, conditions} =
      Upgrade.upgrade(
        HostPattern.exact_for_url(exchange.url),
        conditions(exchange, type, test_id)
      )

    {if(host == :any, do: nil, else: host), conditions}
  end

  # Routing conditions, indexed sequentially from "0" so no condition can land on
  # another's slot.
  defp conditions(_exchange, :probe, _test_id), do: %{}

  defp conditions(exchange, _type, test_id) do
    base = [
      %{"type" => "method", "operator" => "equals", "value" => exchange.method || "GET"},
      path_condition(exchange.url)
    ]

    test_id_conditions = if test_id, do: [TestIdHeader.condition(test_id)], else: []

    (base ++ test_id_conditions ++ alternera_header_conditions(exchange))
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {Integer.to_string(index), condition} end)
  end

  @doc """
  The path condition a test built from an exchange matches on: the path of
  `url` with its query string, under `equals`, which ignores the query
  (switching the operator to `equals_with_query` compares it too). The host
  and port are the test's Host field and Port condition, so the path is
  all a url condition added on top of them.
  """
  @spec path_condition(String.t() | nil) :: map()
  def path_condition(url) do
    %{"type" => "path", "operator" => "equals", "pattern" => path_with_query(url)}
  end

  defp path_with_query(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path, query: query} ->
        path = if path in [nil, ""], do: "/", else: path
        if query in [nil, ""], do: path, else: path <> "?" <> query
    end
  end

  defp path_with_query(_url), do: "/"

  # A probe asserts the status code it recorded, so it is runnable the moment it
  # is created; mocks and spies start empty.
  defp assertions(exchange, :probe) do
    %{
      "0" => %{"type" => "status_code", "operator" => "equals", "value" => exchange.status_code}
    }
  end

  defp assertions(_exchange, _type), do: %{}

  # The recorded request headers, carrying the test id when one had to be
  # generated.
  defp request_headers(exchange, nil), do: exchange.request_headers
  defp request_headers(exchange, test_id), do: TestIdHeader.put(exchange.request_headers, test_id)

  @doc """
  The recorded response headers a test of `type` may keep.

  Only a mock serves its stored response headers, so only a mock is filtered —
  four rules, all applied once at creation so the stored mock is what it sends:

    * **Reserved names** (`reserved_header?/1`) — the proxy owns these on the
      wire; serving a recorded copy would contradict the response being sent.
    * **Redacted values** — a mock cannot serve `Set-Cookie: [REDACTED]`. That
      is a placeholder, not a cookie, so the header is dropped and the mock
      sets nothing. The operator can supply a real value in the editor.
    * **The tenant's `strip_mock_response_headers`** — names a mock must never
      serve at all, `set-cookie` by default: a recorded one hands a captured
      session identifier to whoever hits the mock.
    * **`content-encoding` when the stored body was decompressed** (capture-time
      on the streaming path, commit-time in the recorder — the recorder keeps
      the header on the row on purpose) — serving the stored plaintext labeled
      `content-encoding: gzip` would make clients that honor the header fail to
      decode the replay. The coding is not lost: `response_content_encoding/2`
      carries it into the mock's `response_content_encoding`, and the executor
      re-applies it at serve time for clients that accept it.

  A mock starts from the headers before the pipelines' response steps
  (`pre_pipeline_response_headers/1`), because its answer goes through
  those steps again when it is served.

  Every other type keeps the headers exactly as recorded, as the client got
  them. A spy's stored
  response headers are never emitted — they are the reference
  `ResponseDiffer.diff_headers/2` compares live traffic against, and the live
  samples come out of the same recording pipeline. Any creation-time filtering
  therefore makes the reference disagree with every sample on the filtered
  names (`connection` from an H1 upstream, a redacted custom header that reads
  `[REDACTED]` on both sides), which reports as permanent phantom drift.

  Bodies keep their redacted content by design: dropping a key would change the
  body's shape, and the redacted body is still structurally valid.
  """
  @spec response_headers(map(), atom(), String.t() | nil) :: map()
  def response_headers(%{response_headers: %Ash.NotLoaded{}}, _type, _tenant_id) do
    # A struct satisfies `is_map/1`, so without this clause a thin row would
    # take a header-map clause below and either crash cryptically (mock) or
    # store the struct as the test's headers (spy). The headers exist — the
    # caller just didn't select them — so fail loudly rather than pretending
    # the response had none.
    raise ArgumentError,
          "exchange.response_headers is not loaded — build tests from fully selected exchange rows"
  end

  def response_headers(%{response_headers: headers} = exchange, :mock, tenant_id)
      when is_map(headers) do
    stripped = stripped_names(tenant_id)

    exchange
    |> pre_pipeline_response_headers()
    |> Enum.reject(fn {name, value} ->
      reserved_header?(name) or DataRedactor.redacted?(value) or
        String.downcase(to_string(name)) in stripped
    end)
    |> Map.new()
    |> drop_stale_content_encoding(exchange)
  end

  def response_headers(%{response_headers: headers}, _type, _tenant_id) when is_map(headers) do
    headers
  end

  def response_headers(_exchange, _type, _tenant_id), do: %{}

  @doc """
  The response headers before the pipelines' response steps: the
  exchange's `original_response` when a step changed them
  (`Proxy.OriginalResponse`), its recorded headers otherwise.

  A mock is built from these. A mock's answer goes through the matched
  pipelines' response steps when it is served, as an upstream's does, so a
  mock built from the headers the client got would have the steps applied
  twice: a header a step appends would be appended again.
  """
  @spec pre_pipeline_response_headers(map()) :: map()
  def pre_pipeline_response_headers(exchange) do
    OriginalResponse.headers_of_exchange(exchange) || Map.get(exchange, :response_headers) || %{}
  end

  @doc """
  The response body as the client got it, for an assertion on a spy: the
  body a pipeline's body transformation rewrote (`Proxy.RewrittenBodies`)
  when the exchange has one, its response body otherwise.

  A spy evaluates the response after the pipelines' response steps, so an
  assertion generated from the exchange is written against what the client
  received. A rewritten body that cannot be read falls back to the recorded
  one, with a warning.
  """
  @spec client_response_text_body(map()) :: String.t() | nil
  def client_response_text_body(exchange) do
    case RewrittenBodies.read(exchange, :response) do
      {:ok, body, _content_type} ->
        body

      :none ->
        Map.get(exchange, :response_text_body)

      {:error, reason} ->
        Logger.warning(
          "[TestFromExchange] Rewritten response body of exchange #{inspect(Map.get(exchange, :id))} " <>
            "cannot be read (#{inspect(reason)}); using the recorded body"
        )

        Map.get(exchange, :response_text_body)
    end
  end

  defp stripped_names(tenant_id) do
    tenant_id
    |> Settings.get_strip_mock_response_headers()
    |> Enum.map(&String.downcase(to_string(&1)))
  end

  # `== true` also guards against `%Ash.NotLoaded{}` from restricted selects.
  defp drop_stale_content_encoding(headers, exchange) do
    if Map.get(exchange, :response_body_decompressed) == true do
      Map.reject(headers, fn {name, _value} ->
        String.downcase(to_string(name)) == "content-encoding"
      end)
    else
      headers
    end
  end

  @doc """
  The `Content-Encoding` a mock built from `exchange` re-applies at serve time.

  Set only for a mock, and only when the recorder decompressed the response
  before storing it — that is the one case where the stored body and the
  recorded `content-encoding` header disagree, and `response_headers/3` drops
  the header. The coding is normalized to the token the executor compresses
  with (`x-gzip` is `gzip`); a coding the executor cannot produce yields nil,
  as does a body stored as recorded, which replays with its own header.
  """
  @spec response_content_encoding(struct() | map(), atom()) :: String.t() | nil
  def response_content_encoding(exchange, :mock) do
    if Map.get(exchange, :response_body_decompressed) == true do
      case HeaderUtils.get_header_case_insensitive(
             pre_pipeline_response_headers(exchange),
             "content-encoding"
           ) do
        value when is_binary(value) ->
          encoding = Compression.canonical_coding(value)
          if encoding in Compression.serve_time_encodings(), do: encoding

        _ ->
          nil
      end
    end
  end

  def response_content_encoding(_exchange, _type), do: nil

  # Only mocks and spies reach this, and both always have an id, which carries its
  # own condition — so the test-id header is skipped here rather than restated.
  defp alternera_header_conditions(exchange) do
    (exchange.request_headers || %{})
    |> Enum.filter(fn {key, _value} -> identifying_alternera_header?(key) end)
    |> Enum.map(fn {key, value} ->
      %{"type" => "header", "field" => key, "operator" => "equals", "value" => value}
    end)
  end

  defp identifying_alternera_header?(key) do
    downcased = String.downcase(to_string(key))

    ControlHeaders.control?(downcased) and
      not TestIdHeader.test_id_header?(key) and
      not creation_instruction_header?(downcased) and
      not String.starts_with?(downcased, @migration_header_prefix)
  end

  # Rebuilt through URI rather than deleting the "?<query>" substring: that
  # substring can occur again inside a fragment, and `String.replace/3` removes
  # every occurrence. Matches `AutoMockCreator.strip_query_string/1`.
  defp strip_query(url) do
    case URI.parse(url) do
      %URI{query: nil} -> url
      uri -> URI.to_string(%{uri | query: nil})
    end
  end

  defp boolean_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      value when is_boolean(value) -> value
      _ -> default
    end
  end

  @doc """
  Whether a test may be built from this exchange at all (feature 038): only a
  COMPLETED exchange is a reference response. A nil `termination` means it
  completed (also every pre-038 row) and passes; a map without the key passes
  too.
  """
  @spec completed?(map()) :: boolean()
  def completed?(exchange) do
    Termination.completed?(Map.get(exchange, :termination))
  end

  @doc "The refusal every create-from-exchange surface shows for a non-delivered exchange."
  @spec not_completed_message(map()) :: String.t()
  def not_completed_message(exchange) do
    "Exchange did not complete (#{Map.get(exchange, :termination)}, #{Map.get(exchange, :termination_phase)})"
  end

  @doc """
  Whether a mock can be built from `exchange`: its recorded status is a final
  one (`Validations.StatusCode`). A WebSocket handshake records 101, which a
  mock would serve as a final answer and leave the client waiting. A spy or
  probe does not serve the status and is not held to this.
  """
  @spec mockable_status?(map()) :: boolean()
  def mockable_status?(exchange), do: StatusCode.final?(Map.get(exchange, :status_code))

  @doc "The refusal every create-mock surface shows for an exchange whose status is not final."
  @spec not_mockable_status_message(map()) :: String.t()
  def not_mockable_status_message(exchange) do
    "Exchange answered #{Map.get(exchange, :status_code)}, not a final status (200..599); " <>
      "a mock cannot serve it"
  end
end
