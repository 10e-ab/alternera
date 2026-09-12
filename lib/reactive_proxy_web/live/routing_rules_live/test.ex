defmodule ReactiveProxyWeb.RoutingRulesLive.Test do
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.RoutingRules.Overrides

  # Editor key order with the line label of each override.
  @override_labels [
    {:retry_policy, "Retry policy override: "},
    {:timeout_ms, "Timeout override: "},
    {:protocol_preference, "Protocol preference override: "}
  ]

  @impl true
  def update(%{rule: rule} = assigns, socket) do
    # Build a default test URL based on the rule's conditions
    default_path = extract_default_path_from_conditions(rule.conditions)
    default_method = extract_default_method_from_conditions(rule.conditions)
    default_protocol = extract_default_protocol_from_conditions(rule.conditions)

    socket =
      socket
      |> assign(assigns)
      |> assign(:test_protocol, default_protocol)
      |> assign(:test_host, rule.host_pattern)
      |> assign(:test_path, default_path)
      |> assign(:test_method, default_method)
      |> assign(:test_headers, "Host: #{rule.host_pattern}")
      |> assign(:test_query_params, "")
      |> assign(:test_result, nil)

    {:ok, socket}
  end

  defp extract_default_path_from_conditions(conditions) when is_list(conditions) do
    # Try to find a path condition to use as the default test path
    path_condition =
      Enum.find(conditions, fn
        %{"type" => "path", "pattern" => _pattern} -> true
        _ -> false
      end)

    case path_condition do
      %{"pattern" => pattern} ->
        # Ensure path starts with /
        if String.starts_with?(pattern, "/") do
          pattern
        else
          "/#{pattern}"
        end

      _ ->
        "/test"
    end
  end

  defp extract_default_path_from_conditions(_), do: "/test"

  defp extract_default_method_from_conditions(conditions) when is_list(conditions) do
    # Try to find a method condition to use as the default test method
    method_condition =
      Enum.find(conditions, fn
        %{"type" => "method", "value" => _method} -> true
        _ -> false
      end)

    case method_condition do
      %{"value" => method} -> method
      _ -> "GET"
    end
  end

  defp extract_default_method_from_conditions(conditions) when is_map(conditions) do
    # Handle map format for backward compatibility
    case Map.values(conditions) |> Enum.find(fn cond -> cond["type"] == "method" end) do
      %{"value" => method} -> method
      _ -> "GET"
    end
  end

  defp extract_default_method_from_conditions(_), do: "GET"

  defp extract_default_protocol_from_conditions(conditions) when is_list(conditions) do
    # Try to find a protocol condition to use as the default test protocol
    protocol_condition =
      Enum.find(conditions, fn
        %{"type" => "protocol", "value" => _protocol} -> true
        _ -> false
      end)

    case protocol_condition do
      %{"value" => protocol} -> protocol
      _ -> "https"
    end
  end

  defp extract_default_protocol_from_conditions(conditions) when is_map(conditions) do
    # Handle map format for backward compatibility
    case Map.values(conditions) |> Enum.find(fn cond -> cond["type"] == "protocol" end) do
      %{"value" => protocol} -> protocol
      _ -> "https"
    end
  end

  defp extract_default_protocol_from_conditions(_), do: "https"

  @impl true
  def handle_event("update_test", params, socket) do
    socket =
      socket
      |> assign(:test_protocol, params["test_protocol"] || socket.assigns.test_protocol)
      |> assign(:test_host, params["test_host"] || socket.assigns.test_host)
      |> assign(:test_path, params["test_path"] || socket.assigns.test_path)
      |> assign(:test_method, params["test_method"] || socket.assigns.test_method)
      |> assign(:test_headers, params["test_headers"] || socket.assigns.test_headers)
      |> assign(
        :test_query_params,
        params["test_query_params"] || socket.assigns.test_query_params
      )

    {:noreply, socket}
  end

  @impl true
  def handle_event("run_test", _params, socket) do
    # Build the full URL from parts
    base_url =
      "#{socket.assigns.test_protocol}://#{socket.assigns.test_host}#{socket.assigns.test_path}"

    test_url =
      if socket.assigns.test_query_params != "" do
        "#{base_url}?#{socket.assigns.test_query_params}"
      else
        base_url
      end

    result =
      run_rule_test(
        socket.assigns.rule,
        test_url,
        socket.assigns.test_method,
        socket.assigns.test_headers,
        socket.assigns.tenant_id
      )

    {:noreply, assign(socket, :test_result, result)}
  end

  defp run_rule_test(rule, url, method, headers_text, tenant_id) do
    # Parse headers
    headers = parse_headers(headers_text)

    # Build request
    uri = URI.parse(url)

    request = %{
      method: method,
      url: url,
      headers: headers,
      path: uri.path || "/",
      host: headers["Host"] || uri.host,
      scheme: uri.scheme || "https",
      query_string: uri.query || "",
      client_ip: "127.0.0.1",
      request_id: "test-#{System.unique_integer([:positive])}"
    }

    # Debug logging
    require Logger
    Logger.info("Test request: #{inspect(request)}")

    # Apply rules through the engine. It evaluates every enabled rule of the
    # tenant, so `rules` can hold other rules' ids; only the rule under test
    # counts. `transformed != request` is not a match signal: the evaluator
    # merges its tracking keys (`rule_evaluation_mode`, `rule_overrides`,
    # ...) into the request whether or not any rule matched.
    {:ok, transformed, rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

    matched = rule_applied?(rules, rule.id)

    Logger.info(
      "Rule match result: rule=#{rule.id} matched=#{matched}, " <>
        "rules_applied=#{inspect(Enum.map(rules, & &1.id))}"
    )

    Logger.info("Original URL: #{request.url}")
    Logger.info("Transformed URL: #{transformed.url}")
    Logger.info("Original headers: #{inspect(request.headers)}")
    Logger.info("Transformed headers: #{inspect(transformed.headers)}")

    %{
      success: true,
      original: request,
      transformed: transformed,
      matched: matched,
      transformations_applied: extract_transformations(rule, request, transformed, rules)
    }
  rescue
    error ->
      Logger.error("Rule test exception: #{inspect(error)}")

      %{
        success: false,
        error: inspect(error)
      }
  end

  # Applied rules carry `:id` on both evaluation paths (the struct's id when
  # interpreted, `rule_id` normalised to `:id` when compiled).
  defp rule_applied?(applied_rules, rule_id) do
    Enum.any?(applied_rules, &(&1.id == rule_id))
  end

  defp parse_headers(headers_text) do
    headers_text
    |> String.split("\n")
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [key, value] ->
          Map.put(acc, String.trim(key), String.trim(value))

        _ ->
          acc
      end
    end)
  end

  # The lines under "Transformations Applied": the URL and header diff, the
  # configuration overrides the request took from the rule under test (not
  # the cascade-wide effective set `transformed.rule_overrides` carries,
  # which an earlier `continue` rule may have filled), and a note when the
  # rule carries overrides that the gate keeps inert.
  defp extract_transformations(rule, original, transformed, applied_rules) do
    transformations = []

    transformations =
      if original.url != transformed.url do
        ["URL changed from #{original.url} to #{transformed.url}" | transformations]
      else
        transformations
      end

    transformations =
      if original.headers != transformed.headers do
        added = Map.keys(transformed.headers) -- Map.keys(original.headers)
        removed = Map.keys(original.headers) -- Map.keys(transformed.headers)

        transformations =
          if added != [],
            do: ["Headers added: #{Enum.join(added, ", ")}" | transformations],
            else: transformations

        transformations =
          if removed != [],
            do: ["Headers removed: #{Enum.join(removed, ", ")}" | transformations],
            else: transformations

        transformations
      else
        transformations
      end

    transformations = transformations ++ override_lines(rule, applied_rules)

    transformations =
      if transformations == [], do: ["No transformations applied"], else: transformations

    transformations ++ unlicensed_override_lines(rule)
  end

  # The override lines of the rule under test, in the editor's key order:
  # a key the request took from this rule, or one the rule carries that an
  # earlier matched rule already set (first match per key wins, see
  # `Overrides.contributions/1`), marked as shadowed. `contributions/1` is
  # computed whether or not the feature is licensed, so the lines render
  # only when it is; without it nothing applied and
  # `unlicensed_override_lines/1` says so. A rule that did not match
  # contributes nothing.
  defp override_lines(rule, applied_rules) do
    if Overrides.licensed?() do
      entry =
        applied_rules
        |> Enum.zip(Overrides.contributions(applied_rules))
        |> Enum.find(fn {applied, _sets} -> applied.id == rule.id end)

      case entry do
        {_applied, {carried, contributed}} ->
          Enum.flat_map(@override_labels, fn {key, label} ->
            cond do
              Map.has_key?(contributed, key) ->
                [label <> format_override(key, Map.fetch!(contributed, key))]

              Map.has_key?(carried, key) ->
                [
                  label <>
                    format_override(key, Map.fetch!(carried, key)) <>
                    " shadowed by an earlier rule"
                ]

              true ->
                []
            end
          end)

        nil ->
          []
      end
    else
      []
    end
  end

  defp format_override(:timeout_ms, ms), do: "#{ms} ms"
  defp format_override(_key, value), do: "#{value}"

  # Overrides stored on the rule under test that `Overrides.effective/1`
  # leaves out because the `rule_overrides` feature is not licensed.
  defp unlicensed_override_lines(rule) do
    {stored, _invalid} = Overrides.parse(Map.get(rule, :metadata))

    if stored != %{} and not Overrides.licensed?() do
      # In the editor's key order. The map's own key order is not stable:
      # since OTP 26 a small atom-keyed map orders its keys by atom creation
      # order, which differs from one VM run to the next.
      key_order = Overrides.keys()

      names =
        stored
        |> Map.keys()
        |> Enum.map(&Atom.to_string/1)
        |> Enum.sort_by(&Enum.find_index(key_order, fn key -> key == &1 end))
        |> Enum.join(", ")

      [
        "Configuration overrides (#{names}) not applied: the " <>
          "#{Overrides.feature()} feature is not licensed"
      ]
    else
      []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mt-3">
      <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">
        Test Rule: {@rule.name}
      </h3>

      <form id="rule-test-form" phx-change="update_test" phx-target={@myself} class="space-y-4">
        <div class="grid grid-cols-2 gap-4">
          <div>
            <label
              for="test_protocol"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Protocol
            </label>
            <select
              id="test_protocol"
              name="test_protocol"
              value={@test_protocol}
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <option value="http" selected={@test_protocol == "http"}>HTTP</option>
              <option value="https" selected={@test_protocol == "https"}>HTTPS</option>
            </select>
          </div>

          <div>
            <label
              for="test_method"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Method
            </label>
            <select
              id="test_method"
              name="test_method"
              value={@test_method}
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <option value="GET" selected={@test_method == "GET"}>GET</option>
              <option value="POST" selected={@test_method == "POST"}>POST</option>
              <option value="PUT" selected={@test_method == "PUT"}>PUT</option>
              <option value="PATCH" selected={@test_method == "PATCH"}>PATCH</option>
              <option value="DELETE" selected={@test_method == "DELETE"}>DELETE</option>
            </select>
          </div>
        </div>

        <div>
          <label
            for="test_host"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Host
          </label>
          <input
            type="text"
            id="test_host"
            name="test_host"
            value={@test_host}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="example.com or example.com:8080"
          />
        </div>

        <div>
          <label
            for="test_path"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Path
          </label>
          <input
            type="text"
            id="test_path"
            name="test_path"
            value={@test_path}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="/api/endpoint"
          />
        </div>

        <div>
          <label
            for="test_query_params"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Query Parameters
          </label>
          <input
            type="text"
            id="test_query_params"
            name="test_query_params"
            value={@test_query_params}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="key1=value1&key2=value2"
          />
        </div>

        <div>
          <label
            for="test_headers"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Headers
          </label>
          <textarea
            id="test_headers"
            name="test_headers"
            rows="3"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="Host: example.com&#10;X-Custom-Header: value"
          >{@test_headers}</textarea>
        </div>

        <div class="flex justify-end space-x-3 pt-4">
          <button
            type="button"
            phx-click="close_test"
            class="px-4 py-2 text-sm font-medium text-gray-700 bg-gray-200 hover:bg-gray-300 rounded-md flex items-center gap-2 dark:bg-gray-600 dark:text-gray-200 dark:hover:bg-gray-500"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" /> Cancel
          </button>
          <button
            type="button"
            phx-click="run_test"
            phx-target={@myself}
            class="px-4 py-2 text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 rounded-md flex items-center gap-2"
          >
            <.icon name="hero-play" class="w-4 h-4" /> Run Test
          </button>
        </div>
      </form>

      <!-- Test Results -->
      <div
        :if={@test_result}
        class="border-t border-gray-200 dark:border-gray-700 pt-4 mt-4"
      >
        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">Test Results</h4>

        <div :if={@test_result.success}>
          <div class={[
            "mb-3 px-3 py-2 rounded-md text-sm",
            if(@test_result.matched,
              do: "bg-green-50 text-green-800",
              else: "bg-yellow-50 text-yellow-800"
            )
          ]}>
            {if @test_result.matched, do: "✓ Rule matched and applied", else: "⚠ Rule did not match"}
          </div>

          <div :if={@test_result.matched} class="space-y-3">
            <div>
              <h4 class="text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wide">
                Original Request
              </h4>
              <div class="mt-1 bg-gray-50 dark:bg-gray-900 p-2 rounded text-xs font-mono">
                <div>{@test_result.original.method} {@test_result.original.url}</div>
                <div
                  :for={{k, v} <- @test_result.original.headers}
                  class="text-gray-600 dark:text-gray-300"
                >
                  {k}: {v}
                </div>
              </div>
            </div>

            <div>
              <h4 class="text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wide">
                Transformed Request
              </h4>
              <div class="mt-1 bg-green-50 dark:bg-green-900/20 p-2 rounded text-xs font-mono">
                <div>{@test_result.transformed.method} {@test_result.transformed.url}</div>
                <div
                  :for={{k, v} <- @test_result.transformed.headers}
                  class="text-gray-600 dark:text-gray-300"
                >
                  {k}: {v}
                </div>
              </div>
            </div>

            <div>
              <h4 class="text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wide">
                Transformations Applied
              </h4>
              <ul class="mt-1 list-disc list-inside text-sm text-gray-700 dark:text-gray-300">
                <li :for={transformation <- @test_result.transformations_applied}>
                  {transformation}
                </li>
              </ul>
            </div>
          </div>
        </div>

        <div :if={!@test_result.success} class="bg-red-50 text-red-800 p-3 rounded-md text-sm">
          <strong>Error:</strong> {@test_result.error}
        </div>
      </div>
    </div>
    """
  end
end
