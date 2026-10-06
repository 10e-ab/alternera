defmodule ReactiveProxyWeb.PipelinesLive.Test do
  use ReactiveProxyWeb, :live_component
  require Logger

  @moduledoc """
  The pipeline tester: runs a request built from the form through the
  tenant's pipelines (`Pipelines.Engine.apply_pipelines/2`) and reports
  whether the pipeline under test matched, the request before and after,
  and every pipeline that matched with each of its steps' outcomes
  (`step_outcomes` on the applied pipelines), in evaluation order.
  """

  alias ReactiveProxy.Pipelines

  import ReactiveProxyWeb.Components.PipelineExecutionComponents, only: [step_outcomes: 1]

  @impl true
  def update(%{pipeline: pipeline} = assigns, socket) do
    # Build a default test URL based on the pipeline's conditions
    default_path = extract_default_path_from_conditions(pipeline.conditions)
    default_method = extract_default_method_from_conditions(pipeline.conditions)
    default_protocol = extract_default_protocol_from_conditions(pipeline.conditions)

    socket =
      socket
      |> assign(assigns)
      |> assign(:test_protocol, default_protocol)
      |> assign(:test_host, pipeline.host_pattern)
      |> assign(:test_path, default_path)
      |> assign(:test_method, default_method)
      |> assign(:test_headers, "Host: #{pipeline.host_pattern}")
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
      run_pipeline_test(
        socket.assigns.pipeline,
        test_url,
        socket.assigns.test_method,
        socket.assigns.test_headers,
        socket.assigns.tenant_id
      )

    {:noreply, assign(socket, :test_result, result)}
  end

  defp run_pipeline_test(pipeline, url, method, headers_text, tenant_id) do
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

    # Apply pipelines through the engine. It evaluates every enabled pipeline of the
    # tenant, so `pipelines` can hold other pipelines' ids; only the pipeline under test
    # counts. `transformed != request` is not a match signal: the evaluator
    # merges its tracking keys (`pipeline_evaluation_mode`, `directives`,
    # ...) into the request whether or not any pipeline matched.
    {:ok, transformed, pipelines} = Pipelines.Engine.apply_pipelines(request, tenant_id)

    matched = pipeline_applied?(pipelines, pipeline.id)

    Logger.info(
      "Pipeline match result: pipeline=#{pipeline.id} matched=#{matched}, " <>
        "pipelines_applied=#{inspect(Enum.map(pipelines, & &1.id))}"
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
      summary: request_changes(request, transformed),
      pipelines: Enum.map(pipelines, &applied_pipeline/1)
    }
  rescue
    error ->
      Logger.error("Pipeline test exception: #{inspect(error)}")

      %{
        success: false,
        error: inspect(error)
      }
  end

  # Applied pipelines carry `:id` on both evaluation paths (the struct's id when
  # interpreted, `pipeline_id` normalised to `:id` when compiled).
  defp pipeline_applied?(applied_pipelines, pipeline_id) do
    Enum.any?(applied_pipelines, &(&1.id == pipeline_id))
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

  # The lines under "Request Changes": the URL and header diff between the
  # request as built and the request after every matching pipeline.
  defp request_changes(original, transformed) do
    url =
      if original.url != transformed.url,
        do: ["URL changed from #{original.url} to #{transformed.url}"],
        else: []

    added = Map.keys(transformed.headers) -- Map.keys(original.headers)
    removed = Map.keys(original.headers) -- Map.keys(transformed.headers)

    changed =
      for {name, value} <- transformed.headers,
          Map.has_key?(original.headers, name),
          Map.fetch!(original.headers, name) != value,
          do: name

    lines =
      url ++
        if(added != [], do: ["Headers added: #{Enum.join(added, ", ")}"], else: []) ++
        if(changed != [], do: ["Headers changed: #{Enum.join(changed, ", ")}"], else: []) ++
        if(removed != [], do: ["Headers removed: #{Enum.join(removed, ", ")}"], else: [])

    if lines == [], do: ["The request was not changed"], else: lines
  end

  # One matching pipeline as the results list it: its id and name, and one
  # outcome per step (`Pipelines.Runner`). Applied pipelines carry `:id` on
  # both evaluation paths; the name is absent only on a compiled module that
  # did not record it.
  defp applied_pipeline(applied) do
    %{
      id: Map.get(applied, :id),
      name:
        Map.get(applied, :name) ||
          "Pipeline #{applied |> Map.get(:id) |> to_string() |> String.slice(0, 8)}",
      steps: Map.get(applied, :step_outcomes) || []
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mt-3">
      <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">
        Test Pipeline: {@pipeline.name}
      </h3>

      <form id="pipeline-test-form" phx-change="update_test" phx-target={@myself} class="space-y-4">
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
            {if @test_result.matched,
              do: "✓ Pipeline matched and applied",
              else: "⚠ Pipeline did not match"}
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
                Request Changes
              </h4>
              <ul class="mt-1 list-disc list-inside text-sm text-gray-700 dark:text-gray-300">
                <li :for={line <- @test_result.summary}>
                  {line}
                </li>
              </ul>
            </div>
          </div>

          <div id="pipeline-test-matching" class="mt-4">
            <h4 class="text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wide">
              Matching Pipelines
            </h4>
            <p
              :if={@test_result.pipelines == []}
              class="mt-1 text-sm text-gray-600 dark:text-gray-300"
            >
              No pipeline of this tenant matched the request.
            </p>
            <ol class="mt-2 space-y-3">
              <li
                :for={{applied, position} <- Enum.with_index(@test_result.pipelines, 1)}
                id={"pipeline-test-matching-#{position}"}
                class="p-2 border border-gray-200 dark:border-gray-700 rounded"
              >
                <div class="text-sm font-medium text-gray-800 dark:text-gray-200">
                  {position}. {applied.name}
                  <span
                    :if={applied.id == @pipeline.id}
                    class="ml-1 text-xs text-blue-600 dark:text-blue-400"
                  >
                    (this pipeline)
                  </span>
                </div>
                <p :if={applied.steps == []} class="mt-1 text-xs text-gray-500 dark:text-gray-300">
                  No steps.
                </p>
                <div :if={applied.steps != []} class="mt-1">
                  <.step_outcomes
                    id={"pipeline-test-matching-#{position}-steps"}
                    steps={applied.steps}
                  />
                </div>
              </li>
            </ol>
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
