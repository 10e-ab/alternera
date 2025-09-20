defmodule ReactiveProxyWeb.RoutingRulesLive.Test do
  use ReactiveProxyWeb, :live_component

  alias ReactiveProxy.Proxy.RoutingRuleEngine

  @impl true
  def update(%{rule: rule} = assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign(:test_url, "http://#{rule.host_pattern}/test")
      |> assign(:test_method, "GET")
      |> assign(:test_headers, "Host: #{rule.host_pattern}")
      |> assign(:test_result, nil)

    {:ok, socket}
  end

  @impl true
  def handle_event("update_test", params, socket) do
    socket =
      socket
      |> assign(:test_url, params["test_url"])
      |> assign(:test_method, params["test_method"])
      |> assign(:test_headers, params["test_headers"])

    {:noreply, socket}
  end

  @impl true
  def handle_event("run_test", _params, socket) do
    result =
      run_rule_test(
        socket.assigns.rule,
        socket.assigns.test_url,
        socket.assigns.test_method,
        socket.assigns.test_headers,
        socket.assigns.tenant_id
      )

    {:noreply, assign(socket, :test_result, result)}
  end

  defp run_rule_test(_rule, url, method, headers_text, tenant_id) do
    # Parse headers
    headers = parse_headers(headers_text)

    # Build request
    request = %{
      method: method,
      url: url,
      headers: headers,
      path: URI.parse(url).path || "/",
      host: headers["Host"] || URI.parse(url).host,
      client_ip: "127.0.0.1",
      request_id: "test-#{System.unique_integer([:positive])}"
    }

    # Apply rules through the engine
    case RoutingRuleEngine.apply_rules(request, tenant_id) do
      {:ok, transformed} ->
        %{
          success: true,
          original: request,
          transformed: transformed,
          matched: request != transformed,
          transformations_applied: extract_transformations(request, transformed)
        }

      {:error, reason} ->
        %{
          success: false,
          error: inspect(reason)
        }
    end
  rescue
    error ->
      %{
        success: false,
        error: inspect(error)
      }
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

  defp extract_transformations(original, transformed) do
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

    if transformations == [], do: ["No transformations applied"], else: transformations
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <h2 class="text-lg font-medium leading-6 text-gray-900 dark:text-white mb-4">
        Test Rule: {@rule.name}
      </h2>

      <div class="space-y-6">
        <!-- Test Configuration -->
        <div class="bg-gray-50 dark:bg-gray-900 p-4 rounded-lg">
          <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-3">Test Request</h3>

          <div class="space-y-4">
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">Method</label>
              <select
                phx-change="update_test"
                phx-target={@myself}
                name="test_method"
                class="mt-1 block w-full rounded-md border-gray-300 dark:border-gray-600 dark:bg-gray-800 dark:text-white shadow-sm"
              >
                <option value="GET">GET</option>
                <option value="POST">POST</option>
                <option value="PUT">PUT</option>
                <option value="PATCH">PATCH</option>
                <option value="DELETE">DELETE</option>
              </select>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">URL</label>
              <input
                type="text"
                phx-change="update_test"
                phx-target={@myself}
                name="test_url"
                value={@test_url}
                class="mt-1 block w-full rounded-md border-gray-300 dark:border-gray-600 dark:bg-gray-800 dark:text-white shadow-sm"
                placeholder="http://example.com/path"
              />
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                Headers
              </label>
              <textarea
                phx-change="update_test"
                phx-target={@myself}
                name="test_headers"
                rows="3"
                class="mt-1 block w-full rounded-md border-gray-300 dark:border-gray-600 dark:bg-gray-800 dark:text-white shadow-sm font-mono text-xs"
                placeholder="Host: example.com&#10;X-Custom-Header: value"
              >{@test_headers}</textarea>
            </div>
          </div>

          <div class="mt-4">
            <button
              type="button"
              phx-click="run_test"
              phx-target={@myself}
              class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-indigo-600 hover:bg-indigo-700 dark:bg-indigo-500 dark:hover:bg-indigo-600"
            >
              <.icon name="hero-play" class="h-4 w-4 mr-2" /> Run Test
            </button>
          </div>
        </div>
        
    <!-- Test Results -->
        <div
          :if={@test_result}
          class="bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg p-4"
        >
          <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-3">Test Results</h3>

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
                <h4 class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wide">
                  Original Request
                </h4>
                <div class="mt-1 bg-gray-50 dark:bg-gray-900 p-2 rounded text-xs font-mono">
                  <div>{@test_result.original.method} {@test_result.original.url}</div>
                  <div
                    :for={{k, v} <- @test_result.original.headers}
                    class="text-gray-600 dark:text-gray-400"
                  >
                    {k}: {v}
                  </div>
                </div>
              </div>

              <div>
                <h4 class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wide">
                  Transformed Request
                </h4>
                <div class="mt-1 bg-green-50 dark:bg-green-900/20 p-2 rounded text-xs font-mono">
                  <div>{@test_result.transformed.method} {@test_result.transformed.url}</div>
                  <div
                    :for={{k, v} <- @test_result.transformed.headers}
                    class="text-gray-600 dark:text-gray-400"
                  >
                    {k}: {v}
                  </div>
                </div>
              </div>

              <div>
                <h4 class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wide">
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
    </div>
    """
  end
end
