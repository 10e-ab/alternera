defmodule ReactiveProxyWeb.TestsLive.Editor do
  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Testing

  # Convert list to map for UI editing
  defp list_to_map_for_ui(nil), do: %{}
  defp list_to_map_for_ui([]), do: %{}

  defp list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  defp list_to_map_for_ui(map) when is_map(map), do: map

  @impl true
  def update(%{test: test} = assigns, socket) do
    # Convert lists to maps for UI if needed
    conditions = list_to_map_for_ui(test.conditions)

    # For new mocks, add default REACTIVE-PROXY-MOCK-ID header condition
    conditions =
      if is_nil(test.id) && test.type == :mock && map_size(conditions) == 0 do
        %{
          "item_0" => %{
            "type" => "header",
            "field" => "REACTIVE-PROXY-MOCK-ID",
            "operator" => "equals",
            "value" => ""
          }
        }
      else
        conditions
      end

    test = %{
      test
      | conditions: conditions,
        assertions: list_to_map_for_ui(test.assertions)
    }

    socket =
      socket
      |> assign(assigns)
      |> assign(:test, test)
      |> assign(:form_error, nil)
      |> assign(:condition_types, condition_types())

    {:ok, socket}
  end

  @impl true
  def handle_event("validate", %{"test" => _test_params}, socket) do
    # Don't update the test during validation to avoid JSON re-encoding issues
    # The form values are already preserved through the form inputs
    {:noreply, socket}
  end

  @impl true
  def handle_event("save", %{"test" => test_params}, socket) do
    test = socket.assigns.test
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Conditions and assertions should stay as maps, not lists
    # Get conditions from the test struct (which has UI updates)
    conditions = test.conditions || %{}
    assertions = Map.get(test_params, "assertions", "{}") |> decode_json()

    # Prepare final params
    final_params =
      test_params
      |> Map.put("conditions", conditions)
      |> Map.put("assertions", assertions)
      |> prepare_test_params()

    # Add tenant_id only for create, not for update
    final_params_with_tenant =
      if test.id do
        # For update, don't include tenant_id
        final_params
      else
        # For create, include tenant_id
        Map.put(final_params, "tenant_id", tenant_id)
      end

    result =
      if test.id do
        Ash.update(test, final_params,
          actor: current_user,
          tenant: tenant_id,
          authorize?: true
        )
      else
        Ash.create(Testing.Test, final_params_with_tenant,
          actor: current_user,
          tenant: tenant_id,
          authorize?: true
        )
      end

    case result do
      {:ok, _test} ->
        send(self(), {:test_saved, if(test.id, do: :updated, else: :created)})
        {:noreply, socket}

      {:error, changeset} ->
        Logger.error("[TestEditor] Failed to save test: #{inspect(changeset)}")
        socket = assign(socket, :form_error, "Failed to save test")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("add_condition", %{"condition_type" => type}, socket) when type != "" do
    test = socket.assigns.test
    conditions = test.conditions || %{}

    # Find next available key
    next_key = "item_#{map_size(conditions)}"

    # Create new condition based on type
    new_condition =
      case type do
        "path" -> %{"type" => "path", "operator" => "matches", "pattern" => ""}
        "method" -> %{"type" => "method", "value" => "GET"}
        "protocol" -> %{"type" => "protocol", "value" => "http"}
        "header" -> %{"type" => "header", "field" => "", "operator" => "equals", "value" => ""}
        "query" -> %{"type" => "query", "field" => "", "operator" => "equals", "value" => ""}
        "port" -> %{"type" => "port", "operator" => "equals", "value" => ""}
        _ -> %{"type" => type}
      end

    updated_conditions = Map.put(conditions, next_key, new_condition)
    updated_test = %{test | conditions: updated_conditions}

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("add_condition", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("remove_condition", %{"key" => key}, socket) do
    test = socket.assigns.test
    updated_conditions = Map.delete(test.conditions || %{}, key)
    updated_test = %{test | conditions: updated_conditions}

    {:noreply, assign(socket, :test, updated_test)}
  end

  @impl true
  def handle_event(
        "update_condition",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    test = socket.assigns.test
    conditions = test.conditions || %{}

    updated_condition =
      conditions
      |> Map.get(key, %{})
      |> Map.put(field, value)

    updated_conditions = Map.put(conditions, key, updated_condition)
    updated_test = %{test | conditions: updated_conditions}

    {:noreply, assign(socket, :test, updated_test)}
  end

  # Helper functions

  defp condition_types do
    [
      {"Path Pattern", "path"},
      {"HTTP Method", "method"},
      {"Protocol", "protocol"},
      {"Header", "header"},
      {"Query Parameter", "query"},
      {"Port", "port"}
    ]
  end

  # Removed unused function map_to_list/1

  # Removed unused function atomize_keys/1

  defp prepare_test_params(params) do
    params
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("priority", 100, &to_integer/1)
    |> Map.update("status_code", 200, &to_integer/1)
    |> Map.update("response_delay_ms", 0, &to_integer/1)
    |> decode_json_fields()
  end

  defp to_integer(value) when is_binary(value), do: String.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(_), do: 0

  defp decode_json_fields(params) do
    params
    |> Map.update("response_headers", %{}, &decode_json/1)

    # Don't decode assertions here as it's already handled in map_to_list
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> if String.contains?(value, "["), do: [], else: %{}
    end
  end

  defp decode_json(value), do: value

  # Removed unused function update_mock_id_condition/2

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mt-3">
      <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">
        {if @test.id, do: "Edit Test", else: "Create New Test"}
      </h3>

      <%= if @form_error do %>
        <div class="bg-red-50 border border-red-400 text-red-700 px-4 py-3 rounded mb-4">
          {@form_error}
        </div>
      <% end %>

      <form phx-target={@myself} phx-change="validate" phx-submit="save" class="space-y-4">
        <%!-- Basic Fields --%>
        <div>
          <label
            for="test_name"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Name
          </label>
          <input
            type="text"
            id="test_name"
            name="test[name]"
            value={Map.get(@test, :name, "")}
            required
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="Enter test name"
          />
        </div>

        <div>
          <label
            for="test_type"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Type
          </label>
          <select
            id="test_type"
            name="test[type]"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          >
            <option value="mock" selected={to_string(Map.get(@test, :type)) == "mock"}>
              Mock - Return predefined response
            </option>
            <option value="assert" selected={to_string(Map.get(@test, :type)) == "assert"}>
              Assert - Validate exchange
            </option>
          </select>
        </div>

        <div>
          <label
            for="test_description"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Description
          </label>
          <textarea
            id="test_description"
            name="test[description]"
            rows="2"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="Describe what this test does"
          ><%= Map.get(@test, :description, "") %></textarea>
        </div>

        <div class="grid grid-cols-2 gap-4">
          <div>
            <label
              for="test_priority"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Priority
            </label>
            <input
              type="number"
              id="test_priority"
              name="test[priority]"
              value={Map.get(@test, :priority, 100)}
              min="1"
              max="1000"
              required
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              placeholder="100"
            />
          </div>

          <div>
            <label
              for="test_method"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              HTTP Method
            </label>
            <select
              id="test_method"
              name="test[method]"
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <option
                value=""
                selected={Map.get(@test, :method) == "" || is_nil(Map.get(@test, :method))}
              >
                Any Method
              </option>
              <option value="GET" selected={Map.get(@test, :method) == "GET"}>GET</option>
              <option value="POST" selected={Map.get(@test, :method) == "POST"}>POST</option>
              <option value="PUT" selected={Map.get(@test, :method) == "PUT"}>PUT</option>
              <option value="PATCH" selected={Map.get(@test, :method) == "PATCH"}>PATCH</option>
              <option value="DELETE" selected={Map.get(@test, :method) == "DELETE"}>DELETE</option>
              <option value="HEAD" selected={Map.get(@test, :method) == "HEAD"}>HEAD</option>
              <option value="OPTIONS" selected={Map.get(@test, :method) == "OPTIONS"}>OPTIONS</option>
            </select>
          </div>
        </div>

        <div>
          <label class="inline-flex items-center">
            <input
              type="checkbox"
              name="test[enabled]"
              value="true"
              checked={Map.get(@test, :enabled, true)}
              class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
            />
            <span class="ml-2 text-sm font-medium text-gray-700 dark:text-gray-300">Enabled</span>
          </label>
        </div>

        <div>
          <label
            for="test_url"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            URL Pattern
          </label>
          <input
            type="text"
            id="test_url"
            name="test[url]"
            value={Map.get(@test, :url, "")}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="/api/v1/users"
          />
        </div>

        <div>
          <label
            for="test_host_pattern"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Host Pattern
          </label>
          <input
            type="text"
            id="test_host_pattern"
            name="test[host_pattern]"
            value={Map.get(@test, :host_pattern, "")}
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            placeholder="*.example.com or localhost:8082"
          />
        </div>

        <%!-- Conditions Section --%>
        <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
          <div class="flex items-center justify-between mb-3">
            <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Conditions</h4>
            <select
              phx-change="add_condition"
              phx-target={@myself}
              name="condition_type"
              class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
            >
              <option value="">Add condition...</option>
              <option value="path">Path Pattern</option>
              <option value="method">Method</option>
              <option value="protocol">Protocol</option>
              <option value="header">Header</option>
              <option value="query">Query Parameter</option>
              <option value="port">Port</option>
            </select>
          </div>

          <div class="space-y-2">
            <div
              :for={{key, condition} <- Map.get(@test, :conditions, %{})}
              class="p-2 bg-gray-50 dark:bg-gray-800 rounded"
            >
              <div class="flex items-center justify-between mb-2">
                <span class="text-xs font-medium text-gray-700 dark:text-gray-300">
                  <%= case condition["type"] do %>
                    <% "path" -> %>
                      Path Pattern
                    <% "method" -> %>
                      Method
                    <% "protocol" -> %>
                      Protocol
                    <% "header" -> %>
                      Header
                    <% "query" -> %>
                      Query Parameter
                    <% "port" -> %>
                      Port
                    <% _ -> %>
                      {condition["type"] || "Condition"}
                  <% end %>
                </span>
                <button
                  type="button"
                  phx-click="remove_condition"
                  phx-value-key={key}
                  phx-target={@myself}
                  class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                >
                  <.icon name="hero-trash" class="h-3 w-3" />
                </button>
              </div>

              <%= case condition["type"] do %>
                <% "method" -> %>
                  <div class="flex flex-wrap gap-2">
                    <div
                      :for={method <- ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]}
                      class="flex items-center"
                    >
                      <label class="flex items-center cursor-pointer">
                        <input
                          type="radio"
                          name={"method_condition_#{key}"}
                          value={method}
                          checked={Map.get(condition, "value") == method}
                          phx-click="update_condition"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-value-value={method}
                          phx-target={@myself}
                          class="mr-1"
                        />
                        <span class="text-sm text-gray-700 dark:text-gray-300">{method}</span>
                      </label>
                    </div>
                  </div>
                <% "protocol" -> %>
                  <div class="flex items-center space-x-2">
                    <label class="flex items-center">
                      <input
                        type="radio"
                        name={"protocol_condition_#{key}"}
                        value="http"
                        checked={Map.get(condition, "value") == "http"}
                        phx-click="update_condition"
                        phx-value-key={key}
                        phx-value-field="value"
                        phx-value-value="http"
                        phx-target={@myself}
                        class="mr-1"
                      /> HTTP
                    </label>
                    <label class="flex items-center">
                      <input
                        type="radio"
                        name={"protocol_condition_#{key}"}
                        value="https"
                        checked={Map.get(condition, "value") == "https"}
                        phx-click="update_condition"
                        phx-value-key={key}
                        phx-value-field="value"
                        phx-value-value="https"
                        phx-target={@myself}
                        class="mr-1"
                      /> HTTPS
                    </label>
                  </div>
                <% "path" -> %>
                  <input
                    type="text"
                    value={Map.get(condition, "pattern", "")}
                    phx-blur="update_condition"
                    phx-value-key={key}
                    phx-value-field="pattern"
                    phx-target={@myself}
                    placeholder="e.g., /api/v1/*"
                    class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                <% "header" -> %>
                  <div class="grid grid-cols-3 gap-2">
                    <input
                      type="text"
                      value={Map.get(condition, "field", "")}
                      phx-blur="update_condition"
                      phx-value-key={key}
                      phx-value-field="field"
                      phx-target={@myself}
                      placeholder="Header name"
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    />
                    <select
                      phx-change="update_condition"
                      phx-value-key={key}
                      phx-value-field="operator"
                      phx-target={@myself}
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    >
                      <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                        equals
                      </option>
                      <option value="contains" selected={Map.get(condition, "operator") == "contains"}>
                        contains
                      </option>
                      <option value="matches" selected={Map.get(condition, "operator") == "matches"}>
                        matches regex
                      </option>
                    </select>
                    <input
                      type="text"
                      value={Map.get(condition, "value", "")}
                      phx-blur="update_condition"
                      phx-value-key={key}
                      phx-value-field="value"
                      phx-target={@myself}
                      placeholder="Value"
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    />
                  </div>
                <% "query" -> %>
                  <div class="grid grid-cols-3 gap-2">
                    <input
                      type="text"
                      value={Map.get(condition, "field", "")}
                      phx-blur="update_condition"
                      phx-value-key={key}
                      phx-value-field="field"
                      phx-target={@myself}
                      placeholder="Parameter name"
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    />
                    <select
                      phx-change="update_condition"
                      phx-value-key={key}
                      phx-value-field="operator"
                      phx-target={@myself}
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    >
                      <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                        equals
                      </option>
                      <option value="contains" selected={Map.get(condition, "operator") == "contains"}>
                        contains
                      </option>
                      <option value="matches" selected={Map.get(condition, "operator") == "matches"}>
                        matches regex
                      </option>
                    </select>
                    <input
                      type="text"
                      value={Map.get(condition, "value", "")}
                      phx-blur="update_condition"
                      phx-value-key={key}
                      phx-value-field="value"
                      phx-target={@myself}
                      placeholder="Value"
                      class="px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    />
                  </div>
                <% "port" -> %>
                  <input
                    type="text"
                    value={Map.get(condition, "value", "")}
                    phx-blur="update_condition"
                    phx-value-key={key}
                    phx-value-field="value"
                    phx-target={@myself}
                    placeholder="e.g., 8080"
                    class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                <% _ -> %>
                  <div class="text-sm text-gray-500">Unknown condition type</div>
              <% end %>
            </div>
          </div>
        </div>

        <%!-- Mock-specific fields --%>
        <div
          :if={to_string(Map.get(@test, :type)) != "assert"}
          class="border-t border-gray-200 dark:border-gray-700 pt-4 space-y-4"
        >
          <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-3">
            Mock Response Configuration
          </h3>

          <div class="grid grid-cols-2 gap-4">
            <div>
              <label
                for="test_status_code"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Status Code
              </label>
              <input
                type="number"
                id="test_status_code"
                name="test[status_code]"
                value={Map.get(@test, :status_code, 200)}
                min="100"
                max="599"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <div>
              <label
                for="test_response_delay"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Response Delay (ms)
              </label>
              <input
                type="number"
                id="test_response_delay"
                name="test[response_delay_ms]"
                value={Map.get(@test, :response_delay_ms, 0)}
                min="0"
                max="60000"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>
          </div>

          <div>
            <label
              for="test_response_headers"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Response Headers (JSON)
            </label>
            <textarea
              id="test_response_headers"
              name="test[response_headers]"
              rows="3"
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs"
              phx-debounce="500"
            ><%= Jason.encode!(Map.get(@test, :response_headers, %{}), pretty: true) %></textarea>
          </div>

          <div>
            <label
              for="test_response_body"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Response Body
            </label>
            <textarea
              id="test_response_body"
              name="test[response_text_body]"
              rows="6"
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs"
              placeholder="Response body content"
            ><%= Map.get(@test, :response_text_body, "") %></textarea>
          </div>
        </div>

        <%!-- Assert-specific fields --%>
        <div
          :if={to_string(Map.get(@test, :type)) == "assert"}
          class="border-t border-gray-200 dark:border-gray-700 pt-4 space-y-4"
        >
          <h3 class="text-sm font-medium text-gray-900 dark:text-white mb-3">
            Assertion Configuration
          </h3>

          <div>
            <label
              for="test_assertions"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Assertions (JSON)
            </label>
            <textarea
              id="test_assertions"
              name="test[assertions]"
              rows="6"
              class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs"
              phx-debounce="500"
              placeholder="[]"
            ><%= Jason.encode!(Map.get(@test, :assertions, []), pretty: true) %></textarea>
          </div>
        </div>

        <%!-- Form Actions --%>
        <div class="mt-6 flex items-center justify-end gap-3">
          <button
            type="button"
            phx-click="close_editor"
            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md shadow-sm hover:bg-gray-50 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-600"
          >
            Cancel
          </button>

          <button
            type="submit"
            class="px-4 py-2 text-sm font-medium text-white bg-blue-600 border border-transparent rounded-md shadow-sm hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500"
          >
            {if @test.id, do: "Update Test", else: "Create Test"}
          </button>
        </div>
      </form>
    </div>
    """
  end
end
