defmodule ReactiveProxyWeb.RoutingRulesLive.Index do
  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.RoutingRule

  @impl true
  def mount(_params, session, socket) do
    # Get the current user from socket assigns (set by LiveUserAuth)
    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(session, current_user)

    if connected?(socket) && tenant_id do
      # Subscribe to routing rule updates
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "routing_rules:#{tenant_id}")
    end

    socket =
      socket
      |> assign(:tenant_id, tenant_id)
      |> assign(:page_title, "Routing Rules")
      |> assign(:selected_rule, nil)
      |> assign(:show_editor, false)
      |> assign(:show_test, false)
      |> then(fn s ->
        if tenant_id do
          load_rules(s)
        else
          assign(s, :rules, [])
        end
      end)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    try do
      rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

      socket
      |> assign(:page_title, "Edit Rule")
      |> assign(:selected_rule, rule)
      |> assign(:show_editor, true)
    rescue
      Ash.Error.Query.NotFound ->
        socket
        |> put_flash(:error, "Rule not found")
        |> push_navigate(to: ~p"/routing-rules")

      error ->
        socket
        |> put_flash(:error, "Error loading rule: #{inspect(error)}")
        |> push_navigate(to: ~p"/routing-rules")
    end
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Rule")
    |> assign(:selected_rule, %RoutingRule{
      tenant_id: socket.assigns.tenant_id,
      priority: 100,
      enabled: true,
      conditions: %{},
      request_transformations: %{},
      response_transformations: %{}
    })
    |> assign(:show_editor, true)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Routing Rules")
    |> assign(:selected_rule, nil)
    |> assign(:show_editor, false)
  end

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    # Need to pass actor for authorization
    actor = socket.assigns.current_user

    try do
      # Get the rule - this will raise if not found
      rule = RoutingRules.get_rule!(id, actor: actor)

      # Delete the rule
      case RoutingRules.delete_rule(rule, actor: actor) do
        :ok ->
          # Clear the cache for this tenant
          RoutingRules.clear_cache(socket.assigns.tenant_id)

          socket =
            socket
            |> notify_success("Rule deleted successfully")
            |> load_rules()

          {:noreply, socket}

        {:error, error} ->
          socket = notify_error(socket, "Failed to delete rule: #{inspect(error)}")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      error ->
        socket = notify_error(socket, "Error: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_enabled", %{"rule_id" => id}, socket) do
    actor = socket.assigns.current_user
    require Logger

    # Direct database update using Ash API
    try do
      # Get a fresh copy from the database - don't use cached state
      fresh_rule = ReactiveProxy.RoutingRules.get_rule!(id, actor: actor)

      # Toggle based on the fresh database state
      new_enabled = !fresh_rule.enabled

      result =
        fresh_rule
        |> Ash.Changeset.for_update(
          :update,
          %{enabled: new_enabled},
          actor: actor
        )
        |> Ash.update()

      case result do
        {:ok, updated_rule} ->
          message =
            if updated_rule.enabled,
              do: "Rule '#{updated_rule.name}' enabled",
              else: "Rule '#{updated_rule.name}' disabled"

          # Cache clearing happens automatically via ClearCacheAfterChange module
          # Reload rules to get fresh state from database
          socket =
            socket
            |> notify_success(message)
            |> load_rules()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to update rule: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update rule: #{inspect(error)}")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Rule not found with ID: #{id}")
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the rule")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("test_rule", %{"id" => id}, socket) do
    try do
      rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

      socket =
        socket
        |> assign(:selected_rule, rule)
        |> assign(:show_test, true)

      {:noreply, socket}
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      error ->
        socket = notify_error(socket, "Error: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("close_editor", _params, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> push_patch(to: ~p"/routing-rules")

    {:noreply, socket}
  end

  @impl true
  def handle_event("close_test", _params, socket) do
    socket =
      socket
      |> assign(:show_test, false)
      |> assign(:selected_rule, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("reorder", %{"from" => from, "to" => to}, socket) do
    rules = socket.assigns.rules
    actor = socket.assigns.current_user

    # Reorder rules and update priorities
    reordered = reorder_rules(rules, from, to)

    # Update priorities in database
    Task.async(fn ->
      Enum.with_index(reordered, fn rule, index ->
        RoutingRules.update_rule(rule, %{priority: (index + 1) * 10}, actor: actor)
      end)
    end)

    socket =
      socket
      |> assign(:rules, reordered)
      |> put_flash(:info, "Rule order updated")

    {:noreply, socket}
  end

  @impl true
  def handle_info({:rule_saved, action}, socket) do
    message =
      case action do
        :created -> "Rule created successfully"
        :updated -> "Rule updated successfully"
        _ -> "Rule saved successfully"
      end

    socket =
      socket
      |> notify_success(message)
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> load_rules()
      |> push_patch(to: ~p"/routing-rules")

    {:noreply, socket}
  end

  @impl true
  def handle_info({:rule_tested, result}, socket) do
    socket =
      socket
      |> put_flash(:info, "Test completed: #{result}")

    {:noreply, socket}
  end

  defp load_rules(socket) do
    rules =
      if socket.assigns.tenant_id do
        case RoutingRules.list_rules_by_tenant(socket.assigns.tenant_id,
               actor: socket.assigns.current_user,
               authorize?: false
             ) do
          {:ok, rules} -> rules
          {:error, _} -> []
          rules when is_list(rules) -> rules
        end
      else
        []
      end

    assign(socket, :rules, rules)
  end

  defp get_tenant_id(session, current_user) do
    # Try to get tenant_id from various sources
    cond do
      # First check if user has a current_tenant_id
      current_user && current_user.current_tenant_id ->
        current_user.current_tenant_id

      # Check session for tenant_id
      session["tenant_id"] ->
        session["tenant_id"]

      # Check session for current_tenant_id
      session["current_tenant_id"] ->
        session["current_tenant_id"]

      # No tenant found
      true ->
        nil
    end
  end

  defp reorder_rules(rules, from_index, to_index) do
    from_index = String.to_integer(from_index)
    to_index = String.to_integer(to_index)

    {moved_rule, remaining} = List.pop_at(rules, from_index)
    List.insert_at(remaining, to_index, moved_rule)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={assigns[:current_user]}>
      <div :if={@tenant_id == nil} class="text-center py-12">
        <.icon name="hero-exclamation-triangle" class="mx-auto h-12 w-12 text-yellow-400" />
        <h3 class="mt-2 text-sm font-medium text-gray-900">No Tenant Selected</h3>
        <p class="mt-1 text-sm text-gray-500">
          Please select a tenant from the dropdown in the navigation bar to manage routing rules.
        </p>
      </div>

      <div :if={@tenant_id != nil}>
        <div class="mb-6">
          <h1 class="text-3xl font-bold">Routing Rules</h1>
          <p class="text-gray-600 mt-1">Configure request routing and transformation rules</p>
        </div>

        <div class="bg-white dark:bg-gray-800 rounded-lg shadow">
          <div class="p-6 border-b border-gray-200 dark:border-gray-700">
            <div class="flex justify-between items-center">
              <h2 class="text-lg font-medium">Rules for Tenant</h2>
              <.link
                patch={~p"/routing-rules/new"}
                class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-indigo-600 hover:bg-indigo-700"
              >
                <.icon name="hero-plus" class="h-4 w-4 mr-2" /> Add Rule
              </.link>
            </div>
          </div>

          <div class="overflow-x-auto">
            <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
              <thead class="bg-gray-50 dark:bg-gray-900">
                <tr>
                  <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                    Priority
                  </th>
                  <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                    Name / Pattern
                  </th>
                  <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                    Status
                  </th>
                  <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                    Continue
                  </th>
                  <th class="px-6 py-3 text-right text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                    Actions
                  </th>
                </tr>
              </thead>
              <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                <tr :for={rule <- @rules} class="hover:bg-gray-50 dark:hover:bg-gray-700">
                  <td class="px-6 py-4 whitespace-nowrap text-sm">
                    <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200">
                      {rule.priority}
                    </span>
                  </td>
                  <td class="px-6 py-4">
                    <div class="text-sm font-medium text-gray-900 dark:text-white">
                      {rule.name}
                    </div>
                    <div class="text-sm text-gray-500 dark:text-gray-400">
                      <code class="text-xs bg-gray-100 dark:bg-gray-700 px-2 py-1 rounded">
                        {rule.host_pattern}
                      </code>
                    </div>
                    <div :if={rule.description} class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                      {rule.description}
                    </div>
                  </td>
                  <td class="px-6 py-4 whitespace-nowrap">
                    <.link
                      phx-click="toggle_enabled"
                      phx-value-rule_id={rule.id}
                      class={[
                        "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium cursor-pointer transition-colors select-none",
                        if(rule.enabled,
                          do:
                            "bg-green-100 text-green-800 hover:bg-green-200 dark:bg-green-900 dark:text-green-200 dark:hover:bg-green-800",
                          else:
                            "bg-gray-100 text-gray-800 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600"
                        )
                      ]}
                    >
                      {if rule.enabled, do: "Enabled", else: "Disabled"}
                    </.link>
                  </td>
                  <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                    <%= if Map.get(rule, :continue, false) do %>
                      <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200">
                        <.icon name="hero-arrow-right" class="h-3 w-3 mr-1" /> Continue
                      </span>
                    <% else %>
                      <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-400">
                        <.icon name="hero-stop" class="h-3 w-3 mr-1" /> Terminal
                      </span>
                    <% end %>
                  </td>
                  <td class="px-6 py-4 whitespace-nowrap text-right text-sm font-medium">
                    <div class="flex items-center justify-end space-x-2">
                      <button
                        phx-click="test_rule"
                        phx-value-id={rule.id}
                        class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 p-1 rounded hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
                        title="Test Rule"
                      >
                        <.icon name="hero-beaker" class="h-4 w-4" />
                      </button>
                      <.link
                        patch={~p"/routing-rules/#{rule}/edit"}
                        class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
                      >
                        <.icon name="hero-pencil" class="h-4 w-4" />
                      </.link>
                      <button
                        phx-click="delete"
                        phx-value-id={rule.id}
                        data-confirm="Are you sure you want to delete this rule?"
                        class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
                      >
                        <.icon name="hero-trash" class="h-4 w-4" />
                      </button>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>

            <div :if={@rules == []} class="text-center py-12">
              <.icon name="hero-folder-open" class="mx-auto h-12 w-12 text-gray-400" />
              <h3 class="mt-2 text-sm font-medium text-gray-900 dark:text-white">No routing rules</h3>
              <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                Get started by creating a new routing rule.
              </p>
              <div class="mt-6">
                <.link
                  patch={~p"/routing-rules/new"}
                  class="inline-flex items-center px-4 py-2 border border-transparent shadow-sm text-sm font-medium rounded-md text-white bg-indigo-600 hover:bg-indigo-700"
                >
                  <.icon name="hero-plus" class="h-4 w-4 mr-2" /> New Rule
                </.link>
              </div>
            </div>
          </div>
        </div>
        
    <!-- Editor Modal -->
        <%= if @show_editor do %>
          <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
            <div
              class="relative top-20 mx-auto p-5 border w-96 shadow-lg rounded-md bg-white dark:bg-gray-800"
              phx-click-away="close_editor"
            >
              <.live_component
                module={ReactiveProxyWeb.RoutingRulesLive.Editor}
                id={@selected_rule.id || :new}
                rule={@selected_rule}
                tenant_id={@tenant_id}
                current_user={@current_user}
              />
            </div>
          </div>
        <% end %>
        
    <!-- Test Modal -->
        <%= if @show_test do %>
          <div
            class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50"
            phx-window-keydown="close_test"
            phx-key="Escape"
          >
            <div
              class="relative top-20 mx-auto p-5 border max-w-2xl w-full shadow-lg rounded-md bg-white dark:bg-gray-800"
              phx-click-away="close_test"
            >
              <.live_component
                module={ReactiveProxyWeb.RoutingRulesLive.Test}
                id={"test-#{@selected_rule.id}"}
                rule={@selected_rule}
                tenant_id={@tenant_id}
              />
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
