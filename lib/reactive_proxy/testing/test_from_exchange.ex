defmodule ReactiveProxy.Testing.TestFromExchange do
  @moduledoc """
  Builds the attributes for a mock, spy or probe created from a recorded exchange.

  Four surfaces create tests this way — the monitor's HTTP tab, Search, the
  `Test.create_from_exchange` action behind JSON:API, and the MCP
  `create_test_from_exchange` tool, which does not route through that action.
  Each had grown its own copy, so the same exchange produced a materially
  different test depending on where the operator clicked. All four build here now.

  `AutoMockCreator` is a fifth producer and still builds its own params: it is
  driven by control headers rather than an operator, and strips sensitive headers,
  resolves a response delay and attaches labels that none of these four do. It
  shares the test-id rules (`TestIdHeader`) but not this builder — a field added
  here has to be considered there too.

  What the four copies disagreed on, and what this module settles:

    * **Conditions** — method, URL, the test-id header for mocks and spies (see
      `ReactiveProxy.Testing.TestIdHeader`), then every other `reactive-proxy-*`
      header the request carried. Two surfaces special-cased only `TEST-SEQ` and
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
      itself and the `reactive-proxy-*` control headers.
  """

  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestIdHeader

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

  # `reactive-proxy-test-*` headers that tell the proxy to create, update or
  # scope a test. They describe the act of creation, not the request's identity,
  # so a test conditioned on one could only ever match another creation request —
  # and `REACTIVE-PROXY-TEST-DELETE` would demand a delete instruction to match.
  # Everything else (`TEST-SEQ`, and the labels `TestMatcher` reads) identifies
  # the call and stays.
  @creation_instruction_headers MapSet.new([
                                  "reactive-proxy-test-create",
                                  "reactive-proxy-test-update",
                                  "reactive-proxy-test-delete",
                                  "reactive-proxy-test-create-include-url",
                                  "reactive-proxy-test-create-exclude-url",
                                  "reactive-proxy-test-create-max-depth",
                                  "reactive-proxy-test-spy-url",
                                  "reactive-proxy-test-mock-url",
                                  "reactive-proxy-test-spy-seq",
                                  "reactive-proxy-test-count-exclude-path",
                                  "reactive-proxy-test-labels",
                                  "reactive-proxy-test-delay",
                                  "reactive-proxy-test-assert-request-body",
                                  "reactive-proxy-test-assert-request-body-skip"
                                ])

  @default_priority 100

  @doc """
  Attributes for a test of `type` built from `exchange`.

  Accepts `:name` (defaults to `"<METHOD> <url without query>"`), `:enabled`
  (default `true`) and `:priority` (default `#{@default_priority}`); a nil or
  blank option falls back to its default.
  """
  @spec params(struct() | map(), atom(), String.t() | nil, keyword()) :: map()
  def params(exchange, type, tenant_id, opts \\ []) do
    url = exchange.url || "/"
    test_id = test_id(exchange, type)

    base = %{
      tenant_id: tenant_id,
      name: name(exchange, opts[:name]),
      description: "Created from exchange #{exchange.id}",
      enabled: boolean_opt(opts, :enabled, true),
      type: type,
      priority: opts[:priority] || @default_priority,
      conditions: conditions(exchange, type, test_id),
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
      response_headers: response_headers(exchange),
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: Test.cap_metadata(exchange.response_content_type),
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_us: exchange.response_time_us,
      response_delay_ms: 0,
      client_ip: exchange.client_ip,
      user_agent: Test.cap_metadata(exchange.user_agent),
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

  # Resolving mints a new UUID whenever the request carried none, so the id is
  # resolved once in `params/4` and threaded through — resolving it again per
  # field would bind the condition to a different id than the stored request's.
  defp test_id(exchange, type), do: TestIdHeader.resolve_for(exchange.request_headers, type)

  # The default test name: the method and the URL without its query string.
  defp name(_exchange, custom) when is_binary(custom) and custom != "", do: custom

  defp name(exchange, _custom) do
    "#{exchange.method} #{strip_query(exchange.url || "/")}"
  end

  # Routing conditions, indexed sequentially from "0" so no condition can land on
  # another's slot.
  defp conditions(_exchange, :probe, _test_id), do: %{}

  defp conditions(exchange, _type, test_id) do
    base = [
      %{"type" => "method", "operator" => "equals", "value" => exchange.method || "GET"},
      %{
        "type" => "url",
        "operator" => "equals_without_query",
        "pattern" => exchange.url || "/"
      }
    ]

    test_id_conditions = if test_id, do: [TestIdHeader.condition(test_id)], else: []

    (base ++ test_id_conditions ++ reactive_header_conditions(exchange))
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {Integer.to_string(index), condition} end)
  end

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

  # The recorded response headers, minus the ones a test must not serve.
  defp response_headers(%{response_headers: headers}) when is_map(headers) do
    headers
    |> Enum.reject(fn {name, _value} ->
      downcased = String.downcase(to_string(name))
      downcased in @proxy_managed_headers or String.starts_with?(downcased, "reactive-proxy-")
    end)
    |> Map.new()
  end

  defp response_headers(_exchange), do: %{}

  # Only mocks and spies reach this, and both always have an id, which carries its
  # own condition — so the test-id header is skipped here rather than restated.
  defp reactive_header_conditions(exchange) do
    (exchange.request_headers || %{})
    |> Enum.filter(fn {key, _value} -> identifying_reactive_header?(key) end)
    |> Enum.map(fn {key, value} ->
      %{"type" => "header", "field" => key, "operator" => "equals", "value" => value}
    end)
  end

  defp identifying_reactive_header?(key) do
    downcased = String.downcase(to_string(key))

    String.starts_with?(downcased, "reactive-proxy-") and
      not TestIdHeader.test_id_header?(key) and
      not MapSet.member?(@creation_instruction_headers, downcased)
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
end
