defmodule ReactiveProxyWeb.Components.HttpExchangeComponents do
  @moduledoc """
  Shared components for displaying HTTP exchanges (requests and responses).
  Used by both ProxyMonitorLive and SearchLive to maintain consistency.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext
  use ReactiveProxyWeb, :verified_routes

  require Logger

  alias Phoenix.LiveView.JS
  alias ReactiveProxy.DataMasker
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.XmlFormatter
  alias ReactiveProxyWeb.HtmlFormatter
  # Import all Mishka components including icon and badge
  use ReactiveProxyWeb.Components.MishkaComponents
  # Import reactive_button component
  import ReactiveProxyWeb.ReactiveButton

  # Helper to check if an Ash relationship is loaded
  defp is_loaded?(%Ash.NotLoaded{}), do: false
  defp is_loaded?(nil), do: false
  defp is_loaded?(_), do: true

  # Sortable table header component for HTTP exchange tables.
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :sort_field, :atom, required: true
  attr :sort_direction, :atom, required: true
  attr :sort_event, :string, default: nil
  attr :class, :string, default: ""
  slot :inner_block

  defp sortable_header(assigns) do
    # Determine if this column is sortable (sort_event provided)
    sortable = assigns.sort_event != nil
    # Determine if this column is currently sorted
    is_sorted = assigns.field == assigns.sort_field
    # Calculate next direction
    next_direction = if is_sorted && assigns.sort_direction == :asc, do: "desc", else: "asc"

    assigns =
      assigns
      |> assign(:sortable, sortable)
      |> assign(:is_sorted, is_sorted)
      |> assign(:next_direction, next_direction)

    ~H"""
    <th
      class={[
        @class,
        "text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider",
        @sortable && "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none"
      ]}
      phx-click={@sortable && @sort_event}
      phx-value-field={@sortable && to_string(@field)}
      phx-value-direction={@sortable && @next_direction}
    >
      <span class="inline-flex items-center gap-1 whitespace-nowrap">
        {@label}
        <%= if @sortable do %>
          <span class="inline-flex items-center ml-1">
            <%= if @is_sorted do %>
              <%= if @sort_direction == :asc do %>
                <.icon
                  name="hero-chevron-up-solid"
                  class="w-4 h-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
                />
              <% else %>
                <.icon
                  name="hero-chevron-down-solid"
                  class="w-4 h-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
                />
              <% end %>
            <% else %>
              <.icon
                name="hero-chevron-up-down"
                class="w-4 h-4 text-gray-400 group-hover:text-gray-600 dark:group-hover:text-gray-300"
              />
            <% end %>
          </span>
        <% end %>
        {render_slot(@inner_block)}
      </span>
    </th>
    """
  end

  # Flex-based sortable header for use in flexbox layouts.
  # Uses <div> instead of <th> for proper flex alignment with body rows.
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :sort_field, :atom, required: true
  attr :sort_direction, :atom, required: true
  attr :sort_event, :string, default: nil
  attr :class, :string, default: ""
  slot :inner_block

  defp flex_sortable_header(assigns) do
    sortable = assigns.sort_event != nil
    is_sorted = assigns.field == assigns.sort_field
    next_direction = if is_sorted && assigns.sort_direction == :asc, do: "desc", else: "asc"

    assigns =
      assigns
      |> assign(:sortable, sortable)
      |> assign(:is_sorted, is_sorted)
      |> assign(:next_direction, next_direction)

    ~H"""
    <div
      class={[
        @class,
        "text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider",
        @sortable && "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none"
      ]}
      phx-click={@sortable && @sort_event}
      phx-value-field={@sortable && to_string(@field)}
      phx-value-direction={@sortable && @next_direction}
    >
      <span class="inline-flex items-center gap-1 whitespace-nowrap">
        {@label}
        <%= if @sortable do %>
          <span class="inline-flex items-center ml-1">
            <%= if @is_sorted do %>
              <%= if @sort_direction == :asc do %>
                <.icon
                  name="hero-chevron-up-solid"
                  class="w-4 h-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
                />
              <% else %>
                <.icon
                  name="hero-chevron-down-solid"
                  class="w-4 h-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
                />
              <% end %>
            <% else %>
              <.icon
                name="hero-chevron-up-down"
                class="w-4 h-4 text-gray-400 group-hover:text-gray-600 dark:group-hover:text-gray-300"
              />
            <% end %>
          </span>
        <% end %>
        {render_slot(@inner_block)}
      </span>
    </div>
    """
  end

  @doc """
  Actions dropdown menu for HTTP exchanges.
  Shows available actions based on context (recording mode, response availability).
  """
  attr :exchange, :map, required: true
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_ssl_skip_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :id_prefix, :string, default: "actions"

  def actions_dropdown(assigns) do
    ~H"""
    <div
      class="relative actions-dropdown"
      phx-click-away={JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")}
      data-no-expand="true"
    >
      <button
        type="button"
        phx-click={JS.toggle(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")}
        class="inline-flex items-center px-3 py-1.5 text-xs font-medium text-gray-700 dark:text-gray-200 bg-white dark:bg-gray-700 border border-gray-300 dark:border-gray-600 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 rounded-md shadow-sm"
        id={"actions_button_#{@id_prefix}_#{@exchange.id}"}
        data-no-expand="true"
      >
        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
        <span class="ml-1">Actions</span>
      </button>

      <div
        id={"actions_menu_#{@id_prefix}_#{@exchange.id}"}
        class="hidden absolute right-0 mt-2 w-56 rounded-md shadow-lg bg-white dark:bg-gray-800 ring-1 ring-black ring-opacity-5 divide-y divide-gray-100 dark:divide-gray-700 z-50"
      >
        <div class="py-1">
          <button
            :if={Map.get(@exchange, :status_code)}
            type="button"
            phx-click={
              JS.push("create_mock", value: %{request_id: @exchange.id})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
          >
            <.icon name="hero-beaker" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
            <span>Create Mock</span>
          </button>

          <button
            :if={Map.get(@exchange, :status_code)}
            type="button"
            phx-click={
              JS.push("create_assertion", value: %{request_id: @exchange.id})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
          >
            <.icon
              name="hero-clipboard-document-check"
              class="w-4 h-4 mr-2 text-blue-600 dark:text-blue-400"
            />
            <span>Create Assertion</span>
          </button>

          <button
            :if={Map.get(@exchange, :status_code)}
            type="button"
            phx-click={
              JS.push("create_request_test", value: %{request_id: @exchange.id})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
          >
            <.icon name="hero-play" class="w-4 h-4 mr-2 text-orange-600 dark:text-orange-400" />
            <span>Create Request Test</span>
          </button>
        </div>

        <div :if={@show_ignore_buttons && @recording_mode == :record_all} class="py-1">
          <button
            type="button"
            phx-click={
              JS.push("add_host_to_ignore", value: %{url: @exchange.url})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            data-confirm="Are you sure you want to add this exact host to the ignore list? Future requests will be passed through without interception."
          >
            <.icon name="hero-eye-slash" class="w-4 h-4 mr-2 text-indigo-600 dark:text-indigo-400" />
            <span>Ignore Host</span>
          </button>

          <button
            type="button"
            phx-click={
              JS.push("ignore_domain", value: %{url: @exchange.url})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            data-confirm="Are you sure you want to add the entire domain to the ignore list? All subdomains will be passed through without interception."
          >
            <.icon name="hero-globe-alt" class="w-4 h-4 mr-2 text-purple-600 dark:text-purple-400" />
            <span>Ignore Domain</span>
          </button>
        </div>

        <div :if={@show_ssl_skip_buttons} class="py-1">
          <button
            type="button"
            phx-click={
              JS.push("extract_cert_from_exchange", value: %{exchange_id: @exchange.id})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
          >
            <.icon name="hero-shield-check" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
            <span>Extract cert from host</span>
          </button>

          <button
            type="button"
            phx-click={
              JS.push("skip_ssl_verification_host", value: %{url: @exchange.url})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            data-confirm="Are you sure you want to skip SSL verification for this host? SSL certificates will no longer be validated."
          >
            <.icon
              name="hero-shield-exclamation"
              class="w-4 h-4 mr-2 text-amber-600 dark:text-amber-400"
            />
            <span>Skip SSL for Host</span>
          </button>

          <button
            type="button"
            phx-click={
              JS.push("skip_ssl_verification_domain", value: %{url: @exchange.url})
              |> JS.hide(to: "#actions_menu_#{@id_prefix}_#{@exchange.id}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            data-confirm="Are you sure you want to skip SSL verification for the entire domain? All subdomains will skip SSL verification."
          >
            <.icon name="hero-shield-exclamation" class="w-4 h-4 mr-2 text-red-600 dark:text-red-400" />
            <span>Skip SSL for Domain</span>
          </button>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a table of proxy requests and responses with expandable rows.

  ## Attributes
  - `stream` - The request/response pairs stream
  - `timezone` - Timezone for timestamp formatting
  - `displayed_count` - Number of items displayed
  - `show_ignore_buttons` - Whether to show ignore buttons (monitor only)
  - `id` - Optional table ID
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_ssl_skip_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :id, :string, default: "http-exchanges-stream"
  attr :masking_enabled, :boolean, default: true
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil
  attr :show_test_details, :boolean, default: true
  attr :show_filter_buttons, :boolean, default: true
  attr :return_to, :string, default: nil
  attr :sort_field, :atom, default: :requested_at
  attr :sort_direction, :atom, default: :desc
  attr :sort_event, :string, default: nil

  def http_exchange_table(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
      <div class="overflow-x-auto">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
            <tr>
              <th colspan="9" class="p-0">
                <!-- Header using flexbox to match body layout -->
                <div class="flex items-center w-full">
                  <%!-- Timestamp: show on sm+ --%>
                  <.flex_sortable_header
                    field={:requested_at}
                    label="Timestamp"
                    sort_field={@sort_field}
                    sort_direction={@sort_direction}
                    sort_event={@sort_event}
                    class="hidden sm:flex w-48 flex-shrink-0 px-6 py-4"
                  >
                    <span class="text-[10px] text-gray-400 normal-case ml-1">
                      ({get_timezone_abbreviation(@timezone)})
                    </span>
                  </.flex_sortable_header>
                  <%!-- URL: always visible --%>
                  <.flex_sortable_header
                    field={:url}
                    label="URL"
                    sort_field={@sort_field}
                    sort_direction={@sort_direction}
                    sort_event={@sort_event}
                    class="flex-1 min-w-[150px] sm:min-w-[250px] px-6 py-4"
                  />
                  <%!-- Method: show on md+ --%>
                  <.flex_sortable_header
                    field={:method}
                    label="Method"
                    sort_field={@sort_field}
                    sort_direction={@sort_direction}
                    sort_event={@sort_event}
                    class="hidden md:flex w-[104px] flex-shrink-0 px-6 py-4"
                  />
                  <%!-- Status: always visible --%>
                  <.flex_sortable_header
                    field={:status_code}
                    label="Status"
                    sort_field={@sort_field}
                    sort_direction={@sort_direction}
                    sort_event={@sort_event}
                    class="w-20 flex-shrink-0 px-2 py-4"
                  />
                  <%!-- Protocol: show on xl+ --%>
                  <div class="hidden xl:block w-48 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Protocol
                  </div>
                  <%!-- Response Time: show on sm+ --%>
                  <.flex_sortable_header
                    field={:response_time_ms}
                    label="Time"
                    sort_field={@sort_field}
                    sort_direction={@sort_direction}
                    sort_event={@sort_event}
                    class="hidden sm:flex w-[6.5rem] flex-shrink-0 px-6 py-4"
                  />
                  <%!-- Size: show on xl+ --%>
                  <div class="hidden xl:block w-52 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Size
                  </div>
                  <%!-- Rules: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Rules
                  </div>
                  <%!-- Test: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Test
                  </div>
                </div>
              </th>
            </tr>
          </thead>
          <tbody
            id={@id}
            phx-update="stream"
            phx-hook="RowExpander"
            class="bg-white dark:bg-gray-800 divide-y divide-gray-300 dark:divide-gray-600"
          >
            <tr
              :for={{dom_id, exchange} <- @stream}
              id={dom_id}
              data-row-id={Map.get(exchange, :row_id, exchange.id)}
              class={[
                "group transition-all duration-150",
                if(Map.get(exchange, :expanded, false),
                  do:
                    "bg-gray-50 dark:bg-gray-700 ring-1 ring-gray-300 dark:ring-gray-600 border-l-2 border-gray-300 dark:border-gray-600",
                  else:
                    "hover:bg-gray-50 dark:hover:bg-gray-700/50 border-l-2 border-transparent hover:border-gray-300 dark:hover:border-gray-600"
                )
              ]}
            >
              <td colspan="9" class="p-0">
                <!-- Main row content using flexbox for proper alignment with responsive columns -->
                <div class="main-row-content flex items-center w-full cursor-pointer">
                  <%!-- Timestamp: show on sm+ --%>
                  <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                    {format_timestamp(exchange.requested_at, @timezone)}
                  </div>
                  <%!-- URL: always visible, flexible width --%>
                  <div class="flex-1 min-w-[150px] sm:min-w-[250px] px-6 py-4 text-sm text-gray-900 dark:text-white font-mono">
                    <div class="truncate">
                      <span class="cursor-help" title={exchange.url}>
                        {exchange.url}
                      </span>
                    </div>
                  </div>
                  <%!-- Method: show on md+ --%>
                  <div class="hidden md:block w-[104px] flex-shrink-0 px-6 py-4 whitespace-nowrap">
                    <.method_badge method={exchange.method} />
                  </div>
                  <%!-- Status: always visible --%>
                  <div class="w-20 flex-shrink-0 px-2 py-4 whitespace-nowrap">
                    <.status_badge
                      :if={exchange.status_code}
                      status_code={exchange.status_code}
                    />
                    <span
                      :if={!exchange.status_code}
                      class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200 animate-pulse"
                    >
                      Pending
                    </span>
                  </div>
                  <%!-- Protocol: show on xl+ --%>
                  <div class="hidden xl:flex w-48 flex-shrink-0 px-6 py-4 whitespace-nowrap items-center gap-1">
                    <.protocol_badge protocol={Map.get(exchange, :client_protocol, "HTTP/1.1")} />
                    <span
                      :if={Map.get(exchange, :protocol_version)}
                      class="text-xs text-gray-400 dark:text-gray-500"
                    >
                      →
                    </span>
                    <.protocol_badge
                      :if={Map.get(exchange, :protocol_version)}
                      protocol={Map.get(exchange, :protocol_version)}
                    />
                  </div>
                  <%!-- Response Time: show on sm+ --%>
                  <div class="hidden sm:block w-[6.5rem] flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                    <span :if={Map.has_key?(exchange, :response_time_ms) && exchange.response_time_ms}>
                      {format_duration(exchange.response_time_ms)}
                    </span>
                    <span
                      :if={!Map.has_key?(exchange, :response_time_ms) && !exchange.status_code}
                      class="text-yellow-600 dark:text-yellow-400"
                    >
                      <span class="inline-block animate-spin">⏳</span>
                    </span>
                    <span :if={!Map.get(exchange, :response_time_ms) && exchange.status_code}>
                      -
                    </span>
                  </div>
                  <%!-- Size: show on xl+ --%>
                  <div class="hidden xl:block w-52 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                    {body_sizes_display(exchange)}
                  </div>
                  <%!-- Rules: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-4 whitespace-nowrap">
                    <.rules_applied_badge
                      rules_applied={Map.get(exchange, :rules_applied, false)}
                      rule_mode={Map.get(exchange, :rule_evaluation_mode)}
                      rule_time={Map.get(exchange, :rule_evaluation_time_us)}
                      rule_version={Map.get(exchange, :compiled_rules_version)}
                    />
                  </div>
                  <%!-- Test: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-4 whitespace-nowrap">
                    <.test_executed_badge
                      test_executed={Map.get(exchange, :test_executed, false)}
                      test_id={Map.get(exchange, :executed_test_id)}
                      test_execution_id={Map.get(exchange, :test_execution_id)}
                      tenant_id={@tenant_id}
                      test_assertion_failed={Map.get(exchange, :test_assertion_failed, false)}
                      show_details={Map.get(assigns, :show_test_details, true)}
                      return_to={@return_to}
                    />
                  </div>
                </div>
                
    <!-- Expanded details (render based on server state) -->
                <div
                  class="row-details bg-gray-50 dark:bg-gray-800 px-6 py-4 border-t border-gray-300 dark:border-gray-600"
                  style={"display: #{if Map.get(exchange, :expanded, false), do: "block", else: "none"};"}
                >
                  <!-- Collapse header -->
                  <div class="flex items-center mb-4">
                    <button
                      type="button"
                      class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-600 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                      title="Collapse details"
                      aria-label="Collapse row details"
                    >
                      <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                      <span class="hidden sm:inline">Collapse</span>
                    </button>
                    <h3 class="text-sm font-semibold text-gray-800 dark:text-gray-200">
                      Request & Response Details
                    </h3>
                  </div>
                  <!-- Existing details -->
                  <.http_exchange_details
                    exchange={exchange}
                    timezone={@timezone}
                    show_ignore_buttons={@show_ignore_buttons}
                    show_ssl_skip_buttons={@show_ssl_skip_buttons}
                    show_filter_buttons={@show_filter_buttons}
                    masking_enabled={@masking_enabled}
                    mask_headers={@mask_headers}
                    mask_query_params={@mask_query_params}
                    tenant_id={@tenant_id}
                    return_to={@return_to}
                  />
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div :if={@displayed_count == 0} class="text-center py-8 text-gray-500">
        No results to display
      </div>
    </div>
    """
  end

  @doc """
  Renders the detailed view of an HTTP exchange (request/response pair).
  """
  attr :exchange, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :show_ignore_buttons, :boolean, default: false
  attr :show_ssl_skip_buttons, :boolean, default: false
  attr :recording_mode, :atom, default: :record_all
  attr :masking_enabled, :boolean, default: true
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil
  attr :return_to, :string, default: nil
  attr :show_filter_buttons, :boolean, default: true

  def http_exchange_details(assigns) do
    # Normalize the exchange data structure
    # It can come in two formats:
    # 1. From LiveView: %{request: %{...}, response: %{...}, exchange: <HttpExchange>}
    # 2. Direct HttpExchange struct with flat fields
    normalized = normalize_exchange_data(assigns.exchange)

    # Check if we have full details loaded
    has_full_details = normalized.has_full_details

    assigns =
      assigns
      |> assign(:has_full_details, has_full_details)
      |> assign(:request, normalized.request)
      |> assign(:response, normalized.response)
      |> assign(:full_exchange, normalized.full_exchange)

    ~H"""
    <%= if !@has_full_details do %>
      <div class="flex items-center justify-center py-8">
        <div class="text-center">
          <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-600 dark:border-blue-400 mx-auto mb-2">
          </div>
          <p class="text-sm text-gray-500 dark:text-gray-400">
            Loading details...
          </p>
        </div>
      </div>
    <% else %>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <!-- Request Details -->
        <div class="space-y-4">
          <div class="flex items-center justify-between">
            <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Request</h4>
            <div class="pb-2">
              <.actions_dropdown
                exchange={@full_exchange}
                show_ignore_buttons={@show_ignore_buttons}
                show_ssl_skip_buttons={@show_ssl_skip_buttons}
                recording_mode={@recording_mode}
                id_prefix="detail"
              />
            </div>
          </div>

          <div class="space-y-3">
            <div>
              <div class="flex items-center mb-1">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">URL:</span>
              </div>
              <div class="mt-1 flex items-center gap-2">
                <p class="text-sm text-gray-600 dark:text-gray-400 font-mono break-all">
                  {@request.url}
                </p>
                <div class="flex items-center gap-1 flex-shrink-0">
                  <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                    :if={@show_filter_buttons}
                    field="url"
                    value={@request.url}
                    event="add_filter"
                  />
                  <button
                    type="button"
                    phx-hook="CopyContent"
                    id={"copy-url-#{@request.id}"}
                    data-copy-text={@request.url}
                    class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                    title="Copy URL to clipboard"
                  >
                    <.icon name="hero-clipboard-document" class="w-4 h-4" />
                  </button>
                </div>
              </div>
            </div>

            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Method:</span>
              <div class="mt-1 flex items-center gap-2">
                <.method_badge method={@request.method} />
                <div class="flex items-center gap-1 flex-shrink-0">
                  <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                    :if={@show_filter_buttons}
                    field="method"
                    value={@request.method}
                    event="add_filter"
                  />
                </div>
              </div>
            </div>

            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Requested At:</span>
              <div class="mt-1">
                <p class="text-sm text-gray-600 dark:text-gray-400 font-mono">
                  {format_timestamp(@request.requested_at, @timezone)}
                </p>
              </div>
            </div>

            <div :if={@request.client_ip}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP:</span>
              <div class="mt-1 flex items-center gap-2">
                <p class="text-sm text-gray-600 dark:text-gray-400">
                  {@request.client_ip}
                </p>
                <div class="flex items-center gap-1 flex-shrink-0">
                  <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                    :if={@show_filter_buttons}
                    field="client_ip"
                    value={@request.client_ip}
                    event="add_filter"
                  />
                </div>
              </div>
            </div>

            <div :if={
              Map.get(@full_exchange, :client_protocol) || Map.get(@full_exchange, :protocol_version)
            }>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Protocol Flow:</span>
              <div class="mt-1 flex items-center gap-2">
                <div :if={Map.get(@full_exchange, :client_protocol)} class="flex items-center gap-2">
                  <span class="text-xs text-gray-500 dark:text-gray-400">Client →</span>
                  <.protocol_badge protocol={Map.get(@full_exchange, :client_protocol, "HTTP/1.1")} />
                </div>
                <span
                  :if={
                    Map.get(@full_exchange, :client_protocol) &&
                      Map.get(@full_exchange, :protocol_version)
                  }
                  class="text-xs text-gray-400 dark:text-gray-500"
                >
                  →
                </span>
                <div :if={Map.get(@full_exchange, :protocol_version)} class="flex items-center gap-2">
                  <span class="text-xs text-gray-500 dark:text-gray-400">Upstream</span>
                  <.protocol_badge protocol={Map.get(@full_exchange, :protocol_version, "HTTP/1.1")} />
                </div>
              </div>
            </div>

            <div :if={Map.get(@request, :proxy_user_name) && @request.proxy_user_name != "Unknown"}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Proxy User:</span>
              <div class="mt-1 flex items-center gap-2">
                <p class="text-sm text-gray-600 dark:text-gray-400">
                  {@request.proxy_user_name}
                </p>
                <div class="flex items-center gap-1 flex-shrink-0">
                  <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                    :if={@show_filter_buttons}
                    field="proxy_user_name"
                    value={@request.proxy_user_name}
                    event="add_filter"
                  />
                </div>
              </div>
            </div>

            <div :if={
              Map.has_key?(@request, :user) && @request.user &&
                not match?(%Ash.NotLoaded{}, @request.user)
            }>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">User:</span>
              <div class="mt-1">
                <p class="text-sm text-gray-600 dark:text-gray-400">
                  {@request.user.email}
                </p>
              </div>
            </div>

            <div :if={@response && @response.status_code}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Exchange Id:</span>
              <div class="mt-1 flex items-center gap-2">
                <p class="text-sm text-gray-600 dark:text-gray-400">
                  {@request.id}
                </p>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-request-id-#{@request.id}"}
                  data-copy-text={@request.id}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy exchange ID to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
                <div class="flex items-center gap-1 flex-shrink-0">
                  <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                    :if={@show_filter_buttons}
                    field="id"
                    value={@request.id}
                    event="add_filter"
                  />
                </div>
              </div>
            </div>

            <.test_execution_details
              test_executed={Map.get(@full_exchange, :test_executed, false)}
              test_id={Map.get(@full_exchange, :executed_test_id)}
              test_execution_id={Map.get(@full_exchange, :test_execution_id)}
              tenant_id={@tenant_id}
              return_to={@return_to}
            />
            
    <!-- Applied Rules Section with Metrics -->
            <% rules_applied = Map.get(@full_exchange, :rules_applied, false)
            applied_rules_info = get_applied_rules_info(@full_exchange, @tenant_id)

            # Get rule evaluation metrics
            rule_mode =
              case Map.get(@full_exchange, :rule_evaluation_mode) do
                %Ash.NotLoaded{} -> nil
                nil -> nil
                mode -> mode
              end

            rule_time =
              case Map.get(@full_exchange, :rule_evaluation_time_us) do
                %Ash.NotLoaded{} -> nil
                nil -> nil
                time -> time
              end

            rule_version =
              case Map.get(@full_exchange, :compiled_rules_version) do
                %Ash.NotLoaded{} -> nil
                nil -> nil
                version -> version
              end

            show_rules = rules_applied && not Enum.empty?(applied_rules_info)

            Logger.debug(
              "Applied Rules display check - rules_applied: #{inspect(rules_applied)}, rules_info count: #{length(applied_rules_info)}, show_rules: #{show_rules}"
            ) %>
            <%= if show_rules do %>
              <div>
                <div class="flex items-center gap-4 mb-1">
                  <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                    Applied Routing Rules:
                  </span>
                  <%= if rule_mode do %>
                    <div class="flex items-center gap-3 text-xs">
                      <span class={[
                        "px-2 py-0.5 rounded-full font-medium",
                        rule_mode == :compiled &&
                          "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100",
                        rule_mode == :interpreted &&
                          "bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-100"
                      ]}>
                        {if is_atom(rule_mode),
                          do: rule_mode |> to_string() |> String.upcase(),
                          else: "UNKNOWN"}
                      </span>
                      <%= if rule_time do %>
                        <span class="text-gray-500 dark:text-gray-400">
                          {format_evaluation_time(rule_time)}
                        </span>
                      <% end %>
                      <%= if rule_version do %>
                        <span class="text-gray-500 dark:text-gray-400">
                          v{rule_version}
                        </span>
                      <% end %>
                    </div>
                  <% end %>
                </div>
                <div class="mt-1">
                  <ul class="space-y-1">
                    <%= for rule_info <- applied_rules_info do %>
                      <li class="flex items-center gap-2">
                        <.icon
                          name="hero-cog-8-tooth"
                          class="w-3.5 h-3.5 text-gray-400 dark:text-gray-500 flex-shrink-0"
                        />
                        <.link
                          :if={rule_info.id}
                          navigate={
                            build_edit_link("/routing-rules/#{rule_info.id}/edit", @return_to)
                          }
                          class="text-sm text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
                        >
                          {rule_info.name}
                        </.link>
                        <span :if={!rule_info.id} class="text-sm text-gray-600 dark:text-gray-400">
                          {rule_info.name}
                        </span>
                      </li>
                    <% end %>
                  </ul>
                </div>
              </div>
            <% end %>

            <div :if={
              Map.has_key?(@request, :headers) &&
                not match?(%Ash.NotLoaded{}, @request.headers) &&
                @request.headers &&
                map_size(@request.headers) > 0
            }>
              <div class="flex items-center justify-between">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-request-headers-#{@request.id}"}
                  data-copy-text={format_headers_for_copy(@request.headers)}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy all headers to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
              <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <%= for {key, value} <- mask_sensitive_data_with_list(@request.headers, @masking_enabled, @mask_headers, :headers) do %>
                    <%= if is_list(value) do %>
                      <%!-- Handle headers with multiple values --%>
                      <%= for single_value <- value do %>
                        <div class="flex items-start gap-2">
                          <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                            {key}:
                          </dt>
                          <dd class={[
                            "text-gray-600 dark:text-gray-400 break-all flex-1",
                            if(is_masked_value?(single_value),
                              do: "font-mono text-red-600 dark:text-red-400"
                            )
                          ]}>
                            {single_value}
                          </dd>
                          <div class="flex items-center gap-1 flex-shrink-0">
                            <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                              :if={@show_filter_buttons}
                              field="headers"
                              key={key}
                              value={single_value}
                              event="add_filter"
                            />
                          </div>
                        </div>
                      <% end %>
                    <% else %>
                      <%!-- Handle single value headers --%>
                      <div class="flex items-start gap-2">
                        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                          {key}:
                        </dt>
                        <dd class={[
                          "text-gray-600 dark:text-gray-400 break-all flex-1",
                          if(is_masked_value?(value),
                            do: "font-mono text-red-600 dark:text-red-400"
                          )
                        ]}>
                          {value}
                        </dd>
                        <div class="flex items-center gap-1 flex-shrink-0">
                          <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                            :if={@show_filter_buttons}
                            field="headers"
                            key={key}
                            value={value}
                            event="add_filter"
                          />
                        </div>
                      </div>
                    <% end %>
                  <% end %>
                </dl>
              </div>
            </div>

            <div :if={
              Map.has_key?(@request, :query_params) &&
                not match?(%Ash.NotLoaded{}, @request.query_params) &&
                @request.query_params &&
                map_size(@request.query_params) > 0
            }>
              <div class="flex items-center justify-between">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Query Parameters:
                </span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-query-params-#{@request.id}"}
                  data-copy-text={format_query_params_for_copy(@request.query_params)}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy all query parameters to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
              <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <div
                    :for={
                      {key, value} <-
                        mask_sensitive_data_with_list(
                          @request.query_params,
                          @masking_enabled,
                          @mask_query_params,
                          :query_params
                        )
                    }
                    class="flex items-start gap-2"
                  >
                    <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                      {key}:
                    </dt>
                    <dd class={[
                      "text-gray-600 dark:text-gray-400 break-all flex-1",
                      if(is_masked_value?(value),
                        do: "font-mono text-red-600 dark:text-red-400"
                      )
                    ]}>
                      {value}
                    </dd>
                    <div class="flex items-center gap-1 flex-shrink-0">
                      <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                        :if={@show_filter_buttons}
                        field="query_params"
                        key={key}
                        value={value}
                        event="add_filter"
                      />
                    </div>
                  </div>
                </dl>
              </div>
            </div>

            <div
              :if={has_request_body?(@full_exchange)}
              id={"request-body-container-#{@request.id}"}
            >
              <div class="flex items-start justify-between">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Body:
                  <span
                    :if={Map.get(@full_exchange, :request_body_decompressed, false) == true}
                    class="ml-1 text-xs text-blue-600 dark:text-blue-400"
                    title="Body was decompressed before storage"
                  >
                    🗜️ Decompressed
                  </span>
                </span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-request-body-#{@request.id}"}
                  data-container-id={"request-body-container-#{@request.id}"}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy body to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
              <.body_display
                record={@full_exchange}
                tenant_id={@tenant_id}
                body_type="request"
              />
            </div>
          </div>
        </div>
        
    <!-- Response Details -->
        <div class="space-y-4">
          <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Response</h4>

          <div :if={@response} class="space-y-3">
            <div class="grid grid-cols-1 gap-4">
              <div>
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
                <div class="mt-1 flex items-center gap-2">
                  <.status_badge status_code={@response.status_code} />
                  <div class="flex items-center gap-1 flex-shrink-0">
                    <ReactiveProxyWeb.Components.AdvancedSearch.filter_buttons
                      :if={@show_filter_buttons}
                      field="status_code"
                      value={to_string(@response.status_code)}
                      event="add_filter"
                    />
                  </div>
                </div>
              </div>
              <div>
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Responded At:
                </span>
                <div class="mt-1">
                  <p class="text-sm text-gray-600 dark:text-gray-400 font-mono">
                    {format_timestamp(@response.responded_at, @timezone)}
                  </p>
                </div>
              </div>
              <div>
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Response Time:
                </span>
                <div class="mt-1">
                  <p class="text-sm text-gray-900 dark:text-white">
                    {format_response_time(@response.response_time_ms)}
                  </p>
                </div>
              </div>
            </div>

            <div :if={
              @response &&
                Map.has_key?(@response, :retry_count) &&
                not match?(%Ash.NotLoaded{}, @response.retry_count) &&
                @response.retry_count > 0
            }>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Retries:</span>
              <div class="mt-1 flex items-center gap-2">
                <p class="text-sm text-gray-600 dark:text-gray-400">
                  {@response.retry_count}
                </p>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-retry-count-#{@response.id || @request.id}"}
                  data-copy-text={to_string(@response.retry_count)}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy retry count to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
            </div>

            <div :if={
              @response &&
                Map.has_key?(@response, :headers) &&
                not match?(%Ash.NotLoaded{}, @response.headers) &&
                @response.headers &&
                map_size(@response.headers) > 0
            }>
              <div class="flex items-center justify-between">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-response-headers-#{@response.id || @request.id}"}
                  data-copy-text={format_headers_for_copy(@response.headers)}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy all headers to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
              <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <%= for {key, value} <- mask_sensitive_data_with_list(@response.headers, @masking_enabled, @mask_headers, :headers) do %>
                    <%= if is_list(value) do %>
                      <%!-- Handle headers with multiple values (like Set-Cookie) --%>
                      <%= for single_value <- value do %>
                        <div class="flex items-start">
                          <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                            {key}:
                          </dt>
                          <dd class={[
                            "break-all flex-1",
                            if(is_masked_value?(single_value),
                              do: "font-mono text-red-600 dark:text-red-400",
                              else: "text-gray-600 dark:text-gray-400"
                            )
                          ]}>
                            {single_value}
                          </dd>
                        </div>
                      <% end %>
                    <% else %>
                      <%!-- Handle single value headers --%>
                      <div class="flex items-start">
                        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                          {key}:
                        </dt>
                        <dd class={[
                          "break-all flex-1",
                          if(is_masked_value?(value),
                            do: "font-mono text-red-600 dark:text-red-400",
                            else: "text-gray-600 dark:text-gray-400"
                          )
                        ]}>
                          {value}
                        </dd>
                      </div>
                    <% end %>
                  <% end %>
                </dl>
              </div>
            </div>

            <div
              :if={has_response_body?(@full_exchange)}
              id={"response-body-container-#{@response.id || @request.id}"}
            >
              <div class="flex items-start justify-between">
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Body:
                  <span
                    :if={Map.get(@full_exchange, :response_body_decompressed, false) == true}
                    class="ml-1 text-xs text-blue-600 dark:text-blue-400"
                    title="Body was decompressed before storage"
                  >
                    🗜️ Decompressed
                  </span>
                </span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-response-body-#{@response.id || @request.id}"}
                  data-container-id={"response-body-container-#{@response.id || @request.id}"}
                  class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy body to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-4 h-4" />
                </button>
              </div>
              <.body_display
                record={@full_exchange}
                tenant_id={@tenant_id}
                body_type="response"
              />
            </div>
          </div>

          <div :if={!@response} class="flex items-center justify-center py-8">
            <div class="text-center">
              <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-gray-900 dark:border-white mx-auto mb-2">
              </div>
              <p class="text-sm text-gray-500 dark:text-gray-400">
                Waiting for response...
              </p>
            </div>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders JSON/XML/HTML content with prettification and expansion controls.
  """
  attr :content, :string, required: true
  attr :raw_content, :string, default: nil
  attr :body_id, :string, required: true
  attr :record_id, :string, required: true
  attr :record_type, :string, required: true
  attr :is_json, :boolean, default: false
  attr :is_xml, :boolean, default: false
  attr :is_html, :boolean, default: false
  attr :has_nested, :boolean, default: false
  attr :is_prettified, :boolean, default: false
  attr :storage_type, :atom, default: nil
  attr :body_size, :integer, default: nil
  attr :is_truncated, :boolean, default: false
  attr :content_type, :string, default: nil

  def json_display(assigns) do
    # Default is_prettified to false if not provided
    assigns = assign_new(assigns, :is_prettified, fn -> false end)
    # Default raw_content to content if not provided
    assigns = assign_new(assigns, :raw_content, fn -> assigns.content end)

    ~H"""
    <div class="text-body-display">
      <div
        :if={@is_truncated}
        class="mb-2 p-2 bg-yellow-100 dark:bg-yellow-900 border border-yellow-300 dark:border-yellow-700 rounded text-sm text-yellow-800 dark:text-yellow-200"
      >
        <%= if @storage_type == :file do %>
          📄 Large content stored as file - Total size: {format_size(@body_size)}
          <span class="ml-2">
            <button
              class="inline-flex items-center underline hover:no-underline"
              phx-click="download_body"
              phx-value-record-id={@record_id}
              phx-value-type={@record_type}
            >
              <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
              <span class="hidden sm:inline ml-1">
                Download full content
              </span>
            </button>
          </span>
        <% else %>
          ⚠️ Large content truncated to 64KB - Original size: {format_size(@body_size)}
          <span class="ml-2 text-xs">
            (Domain not configured for file storage)
          </span>
        <% end %>
      </div>

      <div class="relative">
        <div class="absolute top-2 right-2 z-10 flex gap-1">
          <button
            :if={(@is_json || @is_xml || @is_html) && !@is_prettified}
            type="button"
            phx-click="prettify_body"
            phx-value-body-id={@body_id}
            phx-value-record-id={@record_id}
            phx-value-record-type={@record_type}
            class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
            title={"Prettify #{cond do
              @is_json -> "JSON"
              @is_xml -> "XML"
              @is_html -> "HTML"
              true -> "content"
            end}"}
          >
            <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
          </button>

          <button
            :if={(@is_json || @is_xml || @is_html) && @is_prettified}
            type="button"
            phx-click="show_raw_body"
            phx-value-body-id={@body_id}
            class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
            title={"Show raw #{cond do
              @is_json -> "JSON"
              @is_xml -> "XML"
              @is_html -> "HTML"
              true -> "content"
            end}"}
          >
            <.icon name="hero-document-text" class="w-3 h-3 mr-1" /> Raw
          </button>

          <button
            :if={@has_nested && @is_json && @is_prettified}
            id={"expand-button-#{@body_id}"}
            type="button"
            phx-click="expand_nested_json"
            phx-value-body-id={@body_id}
            phx-value-record-id={@record_id}
            phx-value-record-type={@record_type}
            class="inline-flex items-center px-2 py-1 text-xs font-medium text-purple-700 bg-purple-50 hover:bg-purple-100 dark:bg-purple-900 dark:text-purple-300 dark:hover:bg-purple-800 border border-purple-300 dark:border-purple-600 rounded shadow-sm transition-colors duration-150"
            title="Expand nested JSON strings"
          >
            <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Expand nested
          </button>
        </div>

        <pre
          id={@body_id}
          class="text-xs text-gray-600 dark:text-gray-400 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-96 overflow-auto whitespace-pre-wrap break-all"
          phx-hook="BodyDisplay"
          data-original-content={@raw_content || @content}
          data-is-prettified={to_string(@is_prettified)}
          data-has-nested={to_string(@has_nested)}
          data-is-json={to_string(@is_json)}
          data-is-xml={to_string(@is_xml)}
          data-is-html={to_string(@is_html)}
          data-record-id={@record_id}
          data-record-type={@record_type}
        ><%= @content %></pre>
      </div>

      <div :if={@storage_type == :file} class="mt-2 flex items-center gap-2">
        <span class="text-xs text-gray-500 dark:text-gray-400">
          Stored as file: {format_size(@body_size)} | Type: {@content_type || "unknown"}
        </span>
        <button
          phx-click="download_body"
          phx-value-record-id={@record_id}
          phx-value-type={@record_type}
          class="inline-flex items-center text-xs px-2 py-1 bg-blue-500 hover:bg-blue-600 text-white rounded"
        >
          <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
          <span class="hidden sm:inline ml-1">
            Download
          </span>
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders the body content of a request or response with prettification options.
  """
  attr :record, :map, required: true
  attr :tenant_id, :string, default: nil
  attr :body_type, :string, default: nil

  def body_display(assigns) do
    # Determine record type based on body_type if available
    record_type =
      if assigns[:body_type] do
        # If body_type is explicitly provided, use it as record_type
        assigns[:body_type]
      else
        cond do
          # Check for struct type first
          is_struct(assigns.record) ->
            case assigns.record.__struct__ do
              ReactiveProxy.Proxy.ProxyRequest -> "request"
              ReactiveProxy.Proxy.ProxyResponse -> "response"
              # Can't determine without body_type
              ReactiveProxy.Proxy.HttpExchange -> "unknown"
              _ -> "unknown"
            end

          # For plain maps with only one type of fields
          is_map(assigns.record) ->
            cond do
              # Has ONLY request fields (not both)
              (Map.has_key?(assigns.record, :request_text_body) or
                 Map.has_key?(assigns.record, :request_binary_body)) and
                  not (Map.has_key?(assigns.record, :response_text_body) or
                           Map.has_key?(assigns.record, :response_binary_body)) ->
                "request"

              # Has ONLY response fields (not both)  
              (Map.has_key?(assigns.record, :response_text_body) or
                 Map.has_key?(assigns.record, :response_binary_body)) and
                  not (Map.has_key?(assigns.record, :request_text_body) or
                           Map.has_key?(assigns.record, :request_binary_body)) ->
                "response"

              # Check for text_body/binary_body (legacy fields)
              Map.has_key?(assigns.record, :text_body) ->
                "response"

              true ->
                "unknown"
            end

          true ->
            "unknown"
        end
      end

    assigns = assign(assigns, :record_type, record_type)

    # Generate a unique ID for this body display
    # Use explicit body_type if provided, otherwise try to determine it
    actual_body_type =
      if assigns[:body_type] do
        # Use the explicit body_type parameter (highest priority)
        assigns.body_type
      else
        # Try to determine from record fields
        cond do
          # Check for response-specific fields
          (Map.get(assigns.record, :response_text_body) ||
             Map.get(assigns.record, :response_binary_body)) &&
            !Map.get(assigns.record, :text_body) && !Map.get(assigns.record, :binary_body) ->
            "response"

          # Check for request-specific fields
          (Map.get(assigns.record, :request_text_body) ||
             Map.get(assigns.record, :request_binary_body)) &&
            !Map.get(assigns.record, :text_body) && !Map.get(assigns.record, :binary_body) ->
            "request"

          # Legacy fields (text_body/binary_body) - use the determined record_type
          true ->
            record_type
        end
      end

    body_id = "body-#{actual_body_type}-#{assigns.record.id}"
    assigns = assign(assigns, :body_id, body_id)

    datamasker_result =
      ReactiveProxy.DataMasker.get_displayable_body_content(
        assigns.record,
        assigns[:tenant_id],
        actual_body_type
      )

    case datamasker_result do
      {:ok, :text, content} ->
        assigns = assign(assigns, :content, content)
        assigns = assign(assigns, :content_type, :text)

        # Check if content might be JSON - use the correct content type field based on body_type
        content_type_field =
          cond do
            actual_body_type == "request" -> :request_content_type
            actual_body_type == "response" -> :response_content_type
            # fallback
            true -> :content_type
          end

        content_type = Map.get(assigns.record, content_type_field)
        is_json = is_json_content?(content_type, content)
        is_xml = XmlFormatter.is_xml_content?(content_type, content)
        is_html = HtmlFormatter.is_html_content?(content_type, content)

        # Check for nested JSON if this is JSON content
        has_nested =
          if is_json do
            case Jason.decode(content) do
              {:ok, json} -> JsonFormatter.has_nested_json?(json)
              _ -> false
            end
          else
            false
          end

        # Prettify JSON, XML, or HTML by default if it's structured content
        # Note: Syntax highlighting is done client-side via JavaScript
        {display_content, is_prettified} =
          cond do
            is_json ->
              case JsonFormatter.prettify_json(content) do
                {:ok, prettified} -> {prettified, true}
                # Fall back to raw if prettification fails
                :error -> {content, false}
              end

            is_xml ->
              case XmlFormatter.prettify_xml(content) do
                {:ok, prettified} -> {prettified, true}
                # Fall back to raw if prettification fails
                :error -> {content, false}
              end

            is_html ->
              case HtmlFormatter.prettify_html(content) do
                {:ok, prettified} -> {prettified, true}
                # Fall back to raw if prettification fails
                :error -> {content, false}
              end

            true ->
              {content, false}
          end

        assigns = assign(assigns, :content, display_content)
        # Keep the raw content for JS hook
        assigns = assign(assigns, :raw_content, content)
        assigns = assign(assigns, :is_json, is_json)
        assigns = assign(assigns, :is_xml, is_xml)
        assigns = assign(assigns, :is_html, is_html)
        assigns = assign(assigns, :has_nested, has_nested)
        assigns = assign(assigns, :record_id, to_string(assigns.record.id))

        # Get the appropriate storage type, body size, and truncation fields based on body_type
        storage_type_field =
          cond do
            actual_body_type == "request" -> :request_storage_type
            actual_body_type == "response" -> :response_storage_type
            true -> :storage_type
          end

        body_size_field =
          cond do
            actual_body_type == "request" -> :request_body_size
            actual_body_type == "response" -> :response_body_size
            true -> :body_size
          end

        is_truncated_field =
          cond do
            actual_body_type == "request" -> :request_is_truncated
            actual_body_type == "response" -> :response_is_truncated
            true -> :is_truncated
          end

        body_decompressed_field =
          cond do
            actual_body_type == "request" -> :request_body_decompressed
            actual_body_type == "response" -> :response_body_decompressed
            true -> :body_decompressed
          end

        assigns = assign(assigns, :storage_type, Map.get(assigns.record, storage_type_field))
        assigns = assign(assigns, :body_size, Map.get(assigns.record, body_size_field))

        assigns =
          assign(assigns, :is_truncated, Map.get(assigns.record, is_truncated_field, false))

        assigns =
          assign(
            assigns,
            :body_decompressed,
            Map.get(assigns.record, body_decompressed_field, false)
          )

        assigns = assign(assigns, :content_type_attr, content_type)
        # Track if content is already prettified
        assigns = assign(assigns, :is_prettified, is_prettified)

        ~H"""
        <div class="mt-1">
          <.json_display
            content={@content}
            raw_content={@raw_content}
            body_id={@body_id}
            record_id={@record_id}
            record_type={@record_type}
            is_json={@is_json}
            is_xml={@is_xml}
            is_html={@is_html}
            has_nested={@has_nested}
            storage_type={@storage_type}
            body_size={@body_size}
            is_truncated={@is_truncated}
            content_type={@content_type_attr}
            is_prettified={@is_prettified}
          />
        </div>
        """

      {:ok, :binary, hex_preview} ->
        assigns = assign(assigns, :hex_preview, hex_preview)

        # Get the appropriate fields based on body_type
        storage_type_field =
          cond do
            actual_body_type == "request" -> :request_storage_type
            actual_body_type == "response" -> :response_storage_type
            true -> :storage_type
          end

        body_size_field =
          cond do
            actual_body_type == "request" -> :request_body_size
            actual_body_type == "response" -> :response_body_size
            true -> :body_size
          end

        content_type_field =
          cond do
            actual_body_type == "request" -> :request_content_type
            actual_body_type == "response" -> :response_content_type
            true -> :content_type
          end

        content_type_value = Map.get(assigns.record, content_type_field) || "unknown type"
        storage_type = Map.get(assigns.record, storage_type_field)
        body_size = Map.get(assigns.record, body_size_field, 0)

        assigns = assign(assigns, :content_type, content_type_value)
        assigns = assign(assigns, :storage_type, storage_type)
        assigns = assign(assigns, :body_size, body_size)

        ~H"""
        <div class="mt-1">
          <div class="binary-body-display">
            <div class="mb-2 p-2 bg-blue-100 dark:bg-blue-900 border border-blue-300 dark:border-blue-700 rounded text-sm text-blue-800 dark:text-blue-200">
              📁 Binary content ({format_size(@body_size)}) - {@content_type}
              <span :if={@storage_type == :file} class="ml-2">
                <button
                  class="inline-flex items-center underline hover:no-underline"
                  phx-click="download_body"
                  phx-value-record-id={@record.id}
                  phx-value-type={@record_type}
                >
                  <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
                  <span class="hidden sm:inline ml-1">
                    Download
                  </span>
                </button>
              </span>
            </div>

            <div class="text-xs text-gray-500 dark:text-gray-400 mb-2">
              Hex preview (first 256 bytes):
            </div>
            <pre
              id={"hex-preview-#{@body_id}"}
              class="text-xs font-mono text-gray-600 dark:text-gray-400 bg-gray-900 dark:bg-gray-950 text-green-400 rounded p-3 max-h-64 overflow-auto"
            ><%= @hex_preview %></pre>
          </div>
        </div>
        """

      {:ok, :empty, _} ->
        ~H"""
        <div class="mt-1 text-xs text-gray-500 dark:text-gray-400 italic">
          No body content
        </div>
        """

      {:error, :no_body} ->
        ~H"""
        <div class="mt-1 bg-gray-50 dark:bg-gray-900 rounded p-3 text-xs">
          <span class="text-gray-500 dark:text-gray-400 italic">No body content</span>
        </div>
        """

      {:error, reason} ->
        assigns = assign(assigns, :error_reason, reason)

        ~H"""
        <div class="mt-1 text-xs text-red-600 dark:text-red-400">
          <div class="font-semibold">Error loading body content</div>
          <div class="text-xs text-gray-500 dark:text-gray-400 mt-1">
            <%= cond do %>
              <% @error_reason == :display_error -> %>
                Internal display error. Check logs for details.
              <% @error_reason == :file_not_found -> %>
                Body file not found on disk.
              <% is_atom(@error_reason) -> %>
                Error: {Atom.to_string(@error_reason)}
              <% true -> %>
                Error: {inspect(@error_reason)}
            <% end %>
          </div>
          <div class="text-xs text-gray-400 mt-1">
            Record type: {Map.get(@record, :storage_type, "unknown")}
          </div>
        </div>
        """
    end
  end

  @doc """
  Renders a method badge with appropriate coloring.
  """
  attr :method, :string, required: true

  def method_badge(assigns) do
    ~H"""
    <.badge
      color={method_color(@method)}
      variant="solid"
      class="text-xs"
    >
      {@method}
    </.badge>
    """
  end

  @doc """
  Renders a protocol version badge with appropriate coloring.
  """
  attr :protocol, :string, required: true

  def protocol_badge(assigns) do
    ~H"""
    <.badge
      color={protocol_color(@protocol)}
      variant="outline"
      class="text-xs font-mono"
    >
      {format_protocol(@protocol)}
    </.badge>
    """
  end

  @doc """
  Renders a status code badge with appropriate coloring.
  """
  attr :status_code, :integer, required: true

  def status_badge(assigns) do
    ~H"""
    <.badge
      color={status_color(@status_code)}
      variant="solid"
      class="text-xs"
    >
      {format_status_code(@status_code)}
    </.badge>
    """
  end

  # Helper functions
  defp method_color("CONNECT"), do: "purple"
  defp method_color("GET"), do: "green"
  defp method_color("POST"), do: "blue"
  defp method_color("PUT"), do: "yellow"
  defp method_color("PATCH"), do: "orange"
  defp method_color("DELETE"), do: "red"
  defp method_color("HEAD"), do: "indigo"
  defp method_color("OPTIONS"), do: "cyan"
  defp method_color(_), do: "gray"

  defp protocol_color("HTTP/2"), do: "blue"
  defp protocol_color("h2"), do: "blue"
  defp protocol_color("h2c"), do: "indigo"
  defp protocol_color("HTTP/1.1"), do: "gray"
  defp protocol_color("HTTP/1.0"), do: "orange"
  defp protocol_color(_), do: "gray"

  defp format_protocol("HTTP/2"), do: "HTTP/2"
  defp format_protocol("h2"), do: "HTTP/2"
  defp format_protocol("H2"), do: "HTTP/2"
  defp format_protocol("h2c"), do: "HTTP/2"
  defp format_protocol("HTTP/1.1"), do: "HTTP/1.1"
  defp format_protocol("HTTP/1.0"), do: "HTTP/1.0"
  defp format_protocol("1.1"), do: "HTTP/1.1"
  defp format_protocol("1.0"), do: "HTTP/1.0"
  defp format_protocol(nil), do: "HTTP/1.1"
  defp format_protocol(protocol), do: protocol

  defp status_color(0), do: "red"
  defp status_color(code) when code in 200..299, do: "green"
  defp status_color(code) when code in 300..399, do: "yellow"
  defp status_color(code) when code in 400..499, do: "orange"
  defp status_color(code) when code >= 500, do: "red"
  defp status_color(_), do: "gray"

  defp format_status_code(0), do: "Failed"
  defp format_status_code(code), do: to_string(code)

  defp format_headers_for_copy(headers) when is_map(headers) do
    headers
    |> Enum.map(fn {key, value} ->
      if is_list(value) do
        Enum.map(value, fn v -> "#{key}: #{v}" end) |> Enum.join("\n")
      else
        "#{key}: #{value}"
      end
    end)
    |> Enum.join("\n")
  end

  defp format_headers_for_copy(_), do: ""

  defp format_query_params_for_copy(params) when is_map(params) do
    params
    |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)
    |> Enum.join("&")
  end

  defp format_query_params_for_copy(_), do: ""

  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end

  defp format_duration(nil), do: "-"

  defp format_duration(ms) when is_number(ms) do
    cond do
      ms < 1000 -> "#{round(ms)}ms"
      ms < 60000 -> "#{Float.round(ms / 1000, 1)}s"
      true -> "#{Float.round(ms / 60000, 1)}m"
    end
  end

  defp format_duration(_), do: "-"

  defp format_response_time(nil), do: ""
  defp format_response_time(ms), do: "#{ms}ms"

  defp format_size(nil), do: "-"

  defp format_size(bytes) when is_number(bytes) do
    cond do
      bytes < 1024 -> "#{bytes}B"
      bytes < 1024 * 1024 -> "#{Float.round(bytes / 1024, 1)}KB"
      bytes < 1024 * 1024 * 1024 -> "#{Float.round(bytes / (1024 * 1024), 1)}MB"
      true -> "#{Float.round(bytes / (1024 * 1024 * 1024), 1)}GB"
    end
  end

  defp format_size(_), do: "-"

  defp format_evaluation_time(nil), do: "-"

  defp format_evaluation_time(microseconds) when is_number(microseconds) do
    cond do
      microseconds < 1000 -> "#{microseconds}μs"
      microseconds < 1_000_000 -> "#{Float.round(microseconds / 1000, 2)}ms"
      true -> "#{Float.round(microseconds / 1_000_000, 2)}s"
    end
  end

  defp format_evaluation_time(_), do: "-"

  defp body_sizes_display(exchange) do
    # Use flat fields directly from HttpExchange struct
    request_body_size = Map.get(exchange, :request_body_size, 0)
    request_is_truncated = Map.get(exchange, :request_is_truncated, false)
    request_body_decompressed = Map.get(exchange, :request_body_decompressed, false)
    response_body_size = Map.get(exchange, :response_body_size, 0)
    response_is_truncated = Map.get(exchange, :response_is_truncated, false)
    response_body_decompressed = Map.get(exchange, :response_body_decompressed, false)
    status_code = Map.get(exchange, :status_code)

    request_display =
      if request_body_size > 0 do
        truncated = if request_is_truncated, do: " ✂️", else: ""
        decompressed = if request_body_decompressed == true, do: " 🗜️", else: ""
        "⬆️ #{format_file_size(request_body_size)}#{decompressed}#{truncated}"
      else
        nil
      end

    response_display =
      if status_code && response_body_size > 0 do
        truncated = if response_is_truncated, do: " ✂️", else: ""
        decompressed = if response_body_decompressed == true, do: " 🗜️", else: ""
        "⬇️ #{format_file_size(response_body_size)}#{decompressed}#{truncated}"
      else
        nil
      end

    case {request_display, response_display} do
      {nil, nil} -> "-"
      {req, nil} -> req
      {nil, resp} -> resp
      {req, resp} -> "#{req} #{resp}"
    end
  end

  defp format_file_size(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} bytes"
    end
  end

  defp format_file_size(_), do: "0 bytes"

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        # Fallback to extracting city name if timezone lookup fails
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  defp mask_sensitive_data_with_list(data, true, mask_list, :headers) when is_map(data) do
    # When masking is enabled for headers, use DataMasker with the provided list
    DataMasker.mask_headers_with_list(data, mask_list)
  end

  defp mask_sensitive_data_with_list(data, true, mask_list, :query_params) when is_map(data) do
    # When masking is enabled for query params, use DataMasker with the provided list
    DataMasker.mask_query_params_with_list(data, mask_list)
  end

  defp mask_sensitive_data_with_list(data, false, _mask_list, _type) when is_map(data) do
    # When masking is disabled, return data as-is
    data
  end

  defp mask_sensitive_data_with_list(data, _, _, _), do: data

  defp is_masked_value?(value) do
    value == DataMasker.mask_value()
  end

  defp is_json_content?(content_type, content)
       when is_binary(content_type) and is_binary(content) do
    is_json_type = String.contains?(String.downcase(content_type), "json")

    if is_json_type do
      true
    else
      # Try to detect JSON even if content-type doesn't say so
      case String.trim(content) do
        "{" <> _ -> true
        "[" <> _ -> true
        _ -> false
      end
    end
  end

  defp is_json_content?(_, content) when is_binary(content) do
    # No content type, try to detect JSON
    case String.trim(content) do
      "{" <> _ -> true
      "[" <> _ -> true
      _ -> false
    end
  end

  defp is_json_content?(_, _), do: false

  # Helper to check if body fields are loaded (not NotLoaded structs)
  defp has_body_fields_loaded?(exchange) do
    # Check if at least one body field exists and is not NotLoaded
    # Check both request AND response body fields
    (Map.has_key?(exchange, :request_text_body) and
       not match?(%Ash.NotLoaded{}, Map.get(exchange, :request_text_body))) or
      (Map.has_key?(exchange, :request_binary_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :request_binary_body))) or
      (Map.has_key?(exchange, :response_text_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :response_text_body))) or
      (Map.has_key?(exchange, :response_binary_body) and
         not match?(%Ash.NotLoaded{}, Map.get(exchange, :response_binary_body)))
  end

  # Helper function to normalize exchange data structure
  defp normalize_exchange_data(exchange) do
    case exchange do
      # Format from LiveView with nested structure
      %{request: request, response: response, exchange: full_exchange} ->
        %{
          request: request,
          response: response,
          full_exchange: full_exchange,
          has_full_details: has_body_fields_loaded?(full_exchange)
        }

      # Direct HttpExchange struct - need to build request/response maps
      # Check for either text_body OR binary_body field (not NotLoaded)
      %{method: _, url: _} = full_exchange
      when is_map_key(full_exchange, :request_text_body) or
             is_map_key(full_exchange, :request_binary_body) ->
        request = %{
          id: full_exchange.id,
          method: full_exchange.method,
          url: full_exchange.url,
          requested_at: full_exchange.requested_at,
          client_ip: full_exchange.client_ip,
          user_agent: full_exchange.user_agent,
          headers: full_exchange.request_headers || %{},
          query_params: full_exchange.query_params || %{},
          body_size: full_exchange.request_body_size || 0,
          storage_type: full_exchange.request_storage_type,
          is_truncated: full_exchange.request_is_truncated || false,
          proxy_user_name: get_proxy_user_name(full_exchange),
          user: Map.get(full_exchange, :user)
        }

        response =
          if full_exchange.status_code do
            %{
              id: full_exchange.id,
              status_code: full_exchange.status_code,
              response_time_ms: full_exchange.response_time_ms,
              responded_at: full_exchange.responded_at,
              headers: full_exchange.response_headers || %{},
              body_size: full_exchange.response_body_size || 0,
              storage_type: full_exchange.response_storage_type,
              is_truncated: full_exchange.response_is_truncated || false,
              retry_count: full_exchange.retry_count || 0
            }
          else
            nil
          end

        %{
          request: request,
          response: response,
          full_exchange: full_exchange,
          has_full_details: true
        }

      # Minimal data without body fields - build minimal request/response from flat fields
      _ ->
        # Build minimal request from flat exchange fields (for broadcast messages)
        # Use exchange.id directly, or generate one if missing
        exchange_id = Map.get(exchange, :id) || Ecto.UUID.generate()

        request = %{
          id: exchange_id,
          method: Map.get(exchange, :method, "GET"),
          url: Map.get(exchange, :url, ""),
          requested_at: Map.get(exchange, :requested_at),
          client_ip: Map.get(exchange, :client_ip),
          user_agent: Map.get(exchange, :user_agent),
          headers: Map.get(exchange, :request_headers, %{}),
          query_params: Map.get(exchange, :query_params, %{}),
          body_size: Map.get(exchange, :request_body_size, 0),
          storage_type: Map.get(exchange, :request_storage_type),
          is_truncated: Map.get(exchange, :request_is_truncated, false),
          proxy_user_name: get_proxy_user_name(exchange),
          user: Map.get(exchange, :user)
        }

        # Build minimal response if status_code exists
        response =
          if Map.get(exchange, :status_code) do
            %{
              id: Map.get(exchange, :id),
              status_code: Map.get(exchange, :status_code),
              response_time_ms: Map.get(exchange, :response_time_ms),
              responded_at: Map.get(exchange, :responded_at),
              headers: Map.get(exchange, :response_headers, %{}),
              body_size: Map.get(exchange, :response_body_size, 0),
              storage_type: Map.get(exchange, :response_storage_type),
              is_truncated: Map.get(exchange, :response_is_truncated, false),
              retry_count: Map.get(exchange, :retry_count, 0)
            }
          else
            nil
          end

        %{
          request: request,
          response: response,
          full_exchange: exchange,
          # Broadcast messages have all essential fields
          has_full_details: true
        }
    end
  end

  defp get_proxy_user_name(%{proxy_user: %{name: name}}) when is_binary(name), do: name
  defp get_proxy_user_name(%{proxy_user_name: name}) when is_binary(name), do: name
  defp get_proxy_user_name(_), do: nil

  defp get_applied_rule_ids(%{applied_rule_ids: %Ash.NotLoaded{}}) do
    Logger.debug("Applied rule IDs are not loaded")
    []
  end

  defp get_applied_rule_ids(%{applied_rule_ids: ids}) when is_list(ids) do
    Logger.debug("Found applied rule IDs: #{inspect(ids)}")
    ids
  end

  defp get_applied_rule_ids(exchange) do
    Logger.debug("No applied_rule_ids field or unexpected format: #{inspect(Map.keys(exchange))}")
    []
  end

  defp get_rule_name(execution) do
    cond do
      # Check if routing_rule is loaded and has a name
      is_loaded?(Map.get(execution, :routing_rule)) &&
        is_binary(execution.routing_rule.name) &&
          execution.routing_rule.name != "" ->
        execution.routing_rule.name

      # Fall back to rule ID if available
      is_binary(Map.get(execution, :routing_rule_id)) ->
        "Rule #{String.slice(execution.routing_rule_id, 0, 8)}..."

      # Default case
      true ->
        "Unknown Rule"
    end
  end

  defp get_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _ -> "unknown"
    end
  end

  defp get_host_from_url(_), do: "unknown"

  defp get_path_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path, query: query} ->
        full_path = path || "/"
        if query, do: "#{full_path}?#{query}", else: full_path

      _ ->
        "/"
    end
  end

  defp get_path_from_url(_), do: "/"

  defp render_transformation("transformations", details) do
    render_transformation_list(details)
  end

  defp render_transformation(type, details) when is_map(details) do
    case type do
      "headers" ->
        assigns = %{type: type, details: details}

        ~H"""
        <div>
          <span class="text-xs font-semibold text-gray-600 dark:text-gray-400 uppercase">{@type}</span>
          <div class="mt-1 space-y-1 text-sm">
            <div :if={@details["add"] && map_size(@details["add"]) > 0}>
              <span class="text-green-600 dark:text-green-400">+ Add:</span>
              <%= for {key, value} <- @details["add"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}: {value}
                </div>
              <% end %>
            </div>
            <div :if={@details["modify"] && map_size(@details["modify"]) > 0}>
              <span class="text-blue-600 dark:text-blue-400">~ Modify:</span>
              <%= for {key, value} <- @details["modify"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}: {value}
                </div>
              <% end %>
            </div>
            <div :if={@details["remove"] && length(@details["remove"]) > 0}>
              <span class="text-red-600 dark:text-red-400">- Remove:</span>
              <%= for key <- @details["remove"] do %>
                <div class="ml-4 font-mono text-xs">
                  {key}
                </div>
              <% end %>
            </div>
          </div>
        </div>
        """

      _ ->
        assigns = %{type: type, details: details}

        ~H"""
        <div>
          <span class="text-xs font-semibold text-gray-600 dark:text-gray-400 uppercase">{@type}</span>
          <div class="mt-1 font-mono text-xs text-gray-700 dark:text-gray-300">
            {format_transformation_details(@details)}
          </div>
        </div>
        """
    end
  end

  defp render_transformation(type, details) do
    assigns = %{type: type, details: details}

    ~H"""
    <div>
      <span class="text-xs font-semibold text-gray-600 dark:text-gray-400 uppercase">{@type}</span>
      <div class="mt-1 font-mono text-xs text-gray-700 dark:text-gray-300">
        {inspect(@details)}
      </div>
    </div>
    """
  end

  defp render_transformation_list(details) when is_list(details) do
    assigns = %{details: details}

    ~H"""
    <div class="space-y-2">
      <%= for item <- @details do %>
        <div class="pl-2 border-l-2 border-gray-300 dark:border-gray-600">
          {render_single_transformation(item)}
        </div>
      <% end %>
    </div>
    """
  end

  defp render_transformation_list(details) do
    assigns = %{details: details}

    ~H"""
    <div class="font-mono text-xs text-gray-700 dark:text-gray-300">
      {inspect(@details)}
    </div>
    """
  end

  defp render_single_transformation(%{"type" => type} = item) do
    render_transformation(type, Map.delete(item, "type"))
  end

  defp render_single_transformation(item) do
    assigns = %{item: item}

    ~H"""
    <div class="font-mono text-xs text-gray-700 dark:text-gray-300">
      {inspect(@item)}
    </div>
    """
  end

  defp format_transformation_details(details) when is_map(details) do
    details
    |> Enum.map(fn {k, v} -> "#{k}: #{inspect(v)}" end)
    |> Enum.join(", ")
  end

  defp format_transformation_details(details), do: inspect(details)

  defp get_applied_rules_info(exchange, tenant_id) do
    rule_ids = get_applied_rule_ids(exchange)
    Logger.debug("get_applied_rules_info: rule_ids = #{inspect(rule_ids)}")

    # Get tenant_id from exchange if not provided
    tenant_id = tenant_id || Map.get(exchange, :tenant_id)

    result = Enum.map(rule_ids, &fetch_rule_info(&1, tenant_id))
    Logger.debug("get_applied_rules_info: result = #{inspect(result)}")

    result
  end

  defp fetch_rule_info(rule_id, tenant_id) do
    Logger.debug("fetch_rule_info: Fetching rule #{rule_id} for tenant #{tenant_id}")

    # Try to fetch the rule info from cache or database
    case get_cached_rule_info(rule_id) do
      nil ->
        Logger.debug("fetch_rule_info: Rule #{rule_id} not in cache, fetching from database")

        # If not in cache, try to fetch from database
        # Use authorize?: false to bypass authorization and pass tenant
        case ReactiveProxy.RoutingRules.get_rule(rule_id, authorize?: false, tenant: tenant_id) do
          {:ok, rule} ->
            Logger.debug("fetch_rule_info: Found rule #{rule_id} - name: #{rule.name}")

            rule_info = %{
              id: rule_id,
              name: rule.name,
              description: rule.description
            }

            cache_rule_info(rule_id, rule_info)
            rule_info

          {:error, error} ->
            Logger.debug("fetch_rule_info: Failed to fetch rule #{rule_id}: #{inspect(error)}")
            # Fallback if rule not found - use debug instead of warning since this can be expected
            %{
              id: nil,
              name: "Rule #{String.slice(rule_id, 0, 8)}...",
              description: nil
            }
        end

      rule_info ->
        Logger.debug("fetch_rule_info: Rule #{rule_id} found in cache: #{inspect(rule_info)}")
        rule_info
    end
  end

  # Simple in-process cache for rule info
  defp get_cached_rule_info(rule_id) do
    key = {:rule_info, rule_id}
    Process.get(key)
  end

  defp cache_rule_info(rule_id, rule_info) do
    key = {:rule_info, rule_id}
    Process.put(key, rule_info)
    rule_info
  end

  # Helper functions to check for body content in HttpExchange
  # Note: We check metadata fields (storage_type and body_size) which are always loaded,
  # instead of the actual body content which may not be loaded in initial queries.
  defp has_request_body?(exchange) when is_map(exchange) do
    storage_type = Map.get(exchange, :request_storage_type)
    body_size = Map.get(exchange, :request_body_size, 0) || 0

    case storage_type do
      type when type in [:inline_text, :inline_binary] ->
        body_size > 0

      :file ->
        is_binary(Map.get(exchange, :request_body_file_path)) and body_size > 0

      _ ->
        false
    end
  end

  defp has_request_body?(_), do: false

  defp has_response_body?(exchange) when is_map(exchange) do
    storage_type = Map.get(exchange, :response_storage_type)
    body_size = Map.get(exchange, :response_body_size, 0) || 0

    case storage_type do
      type when type in [:inline_text, :inline_binary] ->
        body_size > 0

      :file ->
        is_binary(Map.get(exchange, :response_body_file_path)) and body_size > 0

      _ ->
        false
    end
  end

  defp has_response_body?(_), do: false

  @doc """
  Renders a badge indicating whether routing rules were applied to the exchange.
  """
  attr :rules_applied, :boolean, required: true
  attr :rule_mode, :atom, default: nil
  attr :rule_time, :integer, default: nil
  attr :rule_version, :integer, default: nil

  def rules_applied_badge(assigns) do
    ~H"""
    <%= if @rules_applied do %>
      <div class="flex flex-col gap-1 text-xs">
        <div class="flex items-center gap-1">
          <span class={[
            "inline-flex items-center px-2 py-0.5 rounded-full font-medium",
            @rule_mode == :compiled &&
              "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200",
            @rule_mode == :interpreted &&
              "bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200",
            @rule_mode == nil && "bg-gray-100 text-gray-800 dark:bg-gray-900 dark:text-gray-200"
          ]}>
            <.icon name="hero-cog-8-tooth" class="w-3 h-3 mr-1" />
            <%= if @rule_mode do %>
              {if is_atom(@rule_mode),
                do: @rule_mode |> to_string() |> String.capitalize(),
                else: "Rules"}
            <% else %>
              Rules
            <% end %>
          </span>
        </div>
        <%= if @rule_time || @rule_version do %>
          <div class="text-gray-500 dark:text-gray-400 pl-1">
            <%= if @rule_time do %>
              <span>{format_evaluation_time(@rule_time)}</span>
            <% end %>
            <%= if @rule_version do %>
              <span class="ml-1">v{@rule_version}</span>
            <% end %>
          </div>
        <% end %>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders a badge indicating if a test/mock was executed for this exchange.
  For assertion tests, shows color-coded result (green=success, red=failure, yellow=error).
  For mock tests, shows purple badge (or red if request assertions failed).
  """
  attr :test_executed, :boolean, required: true
  attr :test_id, :string, default: nil
  attr :test_execution_id, :string, default: nil
  attr :tenant_id, :string, default: nil
  attr :test_assertion_failed, :boolean, default: false
  attr :show_details, :boolean, default: true
  attr :return_to, :string, default: nil

  def test_executed_badge(assigns) do
    # If show_details is false, show simple indicator only
    # If show_details is true, load full details

    {test, test_execution} =
      if assigns.show_details && assigns.tenant_id do
        # Live view - load full details
        test =
          if assigns.test_executed && assigns.test_id do
            case Ash.get(ReactiveProxy.Testing.Test, assigns.test_id,
                   actor: :system,
                   authorize?: false,
                   tenant: assigns.tenant_id,
                   domain: ReactiveProxy.Testing
                 ) do
              {:ok, test} -> test
              _ -> nil
            end
          else
            nil
          end

        test_execution =
          if assigns.test_execution_id do
            case Ash.get(ReactiveProxy.Testing.TestExecution, assigns.test_execution_id,
                   actor: :system,
                   authorize?: false,
                   tenant: assigns.tenant_id,
                   domain: ReactiveProxy.Testing
                 ) do
              {:ok, execution} -> execution
              _ -> nil
            end
          else
            nil
          end

        {test, test_execution}
      else
        # Search view - no loading
        {nil, nil}
      end

    assigns = assigns |> assign(:test, test) |> assign(:test_execution, test_execution)

    ~H"""
    <%= if @test_executed && @test_id && is_binary(@test_id) do %>
      <%= if @test do %>
        <%!-- Live view with full details --%>
        <%= if @test.type == :assert && @test_execution do %>
          <%!-- Assertion test with result --%>
          <div class="flex flex-col gap-0.5 text-xs">
            <.link
              navigate={build_edit_link("/tests/#{@test_id}/edit", @return_to)}
              class={[
                "inline-flex items-center px-2 py-0.5 rounded-full font-medium transition-colors",
                case @test_execution.execution_result do
                  :success ->
                    "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200 hover:bg-green-200 dark:hover:bg-green-800"

                  :failure ->
                    "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200 hover:bg-red-200 dark:hover:bg-red-800"

                  :error ->
                    "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200 hover:bg-yellow-200 dark:hover:bg-yellow-800"
                end
              ]}
              title={"Assert #{@test_execution.execution_result} - View details"}
            >
              <.icon
                name={
                  case @test_execution.execution_result do
                    :success -> "hero-check-circle"
                    :failure -> "hero-x-circle"
                    :error -> "hero-exclamation-circle"
                  end
                }
                class="w-3 h-3 mr-1"
              /> Assert
            </.link>
            <%= if @test_execution.execution_result == :failure do %>
              <div class="text-red-600 dark:text-red-400 pl-1 leading-tight">
                Asserts Failed
              </div>
            <% else %>
              <%= if @test_execution.execution_duration_ms do %>
                <div class="text-gray-500 dark:text-gray-400 pl-1">
                  {@test_execution.execution_duration_ms}ms
                </div>
              <% end %>
            <% end %>
          </div>
        <% else %>
          <%!-- Mock test (check if request assertions failed) --%>
          <%= if @test.type == :mock && @test_assertion_failed do %>
            <div class="flex flex-col gap-0.5 text-xs">
              <.link
                navigate={build_edit_link("/tests/#{@test_id}/edit", @return_to)}
                class="inline-flex items-center px-2 py-0.5 rounded-full font-medium bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200 hover:bg-red-200 dark:hover:bg-red-800 transition-colors"
                title="Mock request assertions failed - View details"
              >
                <.icon name="hero-x-circle" class="w-3 h-3 mr-1" /> Mocked
              </.link>
              <div class="text-red-600 dark:text-red-400 pl-1 leading-tight">
                Asserts Failed
              </div>
            </div>
          <% else %>
            <%!-- Mock test normal or assertion without execution --%>
            <div class="flex flex-col gap-0.5 text-xs">
              <.link
                navigate={build_edit_link("/tests/#{@test_id}/edit", @return_to)}
                class="inline-flex items-center px-2 py-0.5 rounded-full font-medium bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200 hover:bg-purple-200 dark:hover:bg-purple-800 transition-colors"
                title={"View #{@test.type} test details"}
              >
                <.icon name="hero-beaker" class="w-3 h-3 mr-1" />
                {String.capitalize(to_string(@test.type))}
              </.link>
              <%= if @test_execution && @test_execution.execution_duration_ms do %>
                <div class="text-gray-500 dark:text-gray-400 pl-1">
                  {@test_execution.execution_duration_ms}ms
                </div>
              <% end %>
            </div>
          <% end %>
        <% end %>
      <% else %>
        <%!-- Search view - simple indicator without loading details --%>
        <div class="flex flex-col gap-0.5 text-xs">
          <span class={[
            "inline-flex items-center px-2 py-0.5 rounded-full font-medium",
            if(@test_assertion_failed,
              do: "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200",
              else: "bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200"
            )
          ]}>
            <.icon
              name={if @test_assertion_failed, do: "hero-x-circle", else: "hero-beaker"}
              class="w-3 h-3 mr-1"
            /> Test
          </span>
        </div>
      <% end %>
    <% end %>
    """
  end

  @doc """
  Renders detailed information about the executed mock/test in the expanded view.
  For assertion tests, shows the assertion results and individual assertion details.
  """
  attr :test_executed, :boolean, required: true
  attr :test_id, :string, default: nil
  attr :test_execution_id, :string, default: nil
  attr :tenant_id, :string, default: nil
  attr :return_to, :string, default: nil

  def test_execution_details(assigns) do
    # Try to load the test if we have an ID
    test =
      if assigns.test_executed && assigns.test_id && assigns.tenant_id do
        case Ash.get(ReactiveProxy.Testing.Test, assigns.test_id,
               actor: :system,
               authorize?: false,
               tenant: assigns.tenant_id,
               domain: ReactiveProxy.Testing
             ) do
          {:ok, test} -> test
          _ -> nil
        end
      else
        nil
      end

    # Load test execution to get assertion results (for both mock and assert types)
    test_execution =
      if assigns.test_execution_id && assigns.tenant_id do
        case Ash.get(ReactiveProxy.Testing.TestExecution, assigns.test_execution_id,
               actor: :system,
               authorize?: false,
               tenant: assigns.tenant_id,
               domain: ReactiveProxy.Testing
             ) do
          {:ok, execution} -> execution
          _ -> nil
        end
      else
        nil
      end

    assigns = assigns |> assign(:test, test) |> assign(:test_execution, test_execution)

    ~H"""
    <%= if @test_executed && @test do %>
      <div class="border-t border-gray-200 dark:border-gray-700 pt-3 mt-3">
        <div class="flex items-center justify-between mb-2">
          <span class="text-sm font-medium text-gray-700 dark:text-gray-300 flex items-center">
            <.icon name="hero-beaker" class="w-4 h-4 mr-1 text-purple-600 dark:text-purple-400" />
            Test Executed
          </span>
          <.link
            navigate={build_edit_link("/tests/#{@test.id}/edit", @return_to)}
            class="text-xs text-purple-600 hover:text-purple-800 dark:text-purple-400 dark:hover:text-purple-300"
          >
            Edit →
          </.link>
        </div>
        <div class="bg-purple-50 dark:bg-purple-900/20 rounded-lg p-3 space-y-2">
          <div>
            <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Name:</span>
            <p class="text-sm text-gray-800 dark:text-gray-200 mt-0.5">{@test.name}</p>
          </div>
          <%= if @test.description && @test.description != "" do %>
            <div>
              <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Description:</span>
              <p class="text-sm text-gray-800 dark:text-gray-200 mt-0.5">{@test.description}</p>
            </div>
          <% end %>
          <div class="flex items-center gap-4">
            <div>
              <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Type:</span>
              <span class="ml-1 text-sm text-gray-800 dark:text-gray-200">
                {String.capitalize(to_string(@test.type))}
              </span>
            </div>
            <div>
              <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Priority:</span>
              <span class="ml-1 text-sm text-gray-800 dark:text-gray-200">{@test.priority}</span>
            </div>
          </div>

          <%!-- Assertion Results Section --%>
          <%= if @test_execution && @test_execution.assertion_results do %>
            <div class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-600">
              <div class="flex items-center justify-between mb-2">
                <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Test Result:</span>
                <span class={[
                  "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
                  case @test_execution.execution_result do
                    :success -> "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"
                    :failure -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
                    :error -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
                    _ -> "bg-gray-100 text-gray-800 dark:bg-gray-900 dark:text-gray-200"
                  end
                ]}>
                  <.icon
                    name={
                      case @test_execution.execution_result do
                        :success -> "hero-check-circle"
                        :failure -> "hero-x-circle"
                        :error -> "hero-exclamation-circle"
                        _ -> "hero-question-mark-circle"
                      end
                    }
                    class="w-3 h-3 mr-1"
                  />
                  {String.capitalize(to_string(@test_execution.execution_result))}
                </span>
              </div>

              <%!-- Individual Assertion Results --%>
              <%= if @test_execution.assertion_results && @test_execution.assertion_results["assertions"] do %>
                <div class="mt-2 space-y-2">
                  <div class="flex items-center justify-between mb-1">
                    <span class="text-xs font-medium text-gray-600 dark:text-gray-400">
                      Request Assertions:
                    </span>
                    <span class="text-xs text-gray-500 dark:text-gray-400">
                      {Map.get(@test_execution.assertion_results, "passed_count", 0)} passed, {Map.get(
                        @test_execution.assertion_results,
                        "failed_count",
                        0
                      )} failed
                    </span>
                  </div>
                  <%= for result <- @test_execution.assertion_results["assertions"] do %>
                    <div class={[
                      "p-2 rounded border text-xs",
                      if(result["passed"],
                        do: "bg-green-50 border-green-200 dark:bg-green-900/20 dark:border-green-800",
                        else: "bg-red-50 border-red-200 dark:bg-red-900/20 dark:border-red-800"
                      )
                    ]}>
                      <div class="flex items-start justify-between">
                        <div class="flex-1">
                          <div class="flex items-center gap-1 mb-1">
                            <.icon
                              name={
                                if result["passed"], do: "hero-check-circle", else: "hero-x-circle"
                              }
                              class={[
                                "w-3 h-3",
                                if(result["passed"],
                                  do: "text-green-600 dark:text-green-400",
                                  else: "text-red-600 dark:text-red-400"
                                )
                              ]}
                            />
                            <span class="font-medium text-gray-700 dark:text-gray-300">
                              {result["assertion_type"] || "Assertion"}
                            </span>
                          </div>
                          <%= if result["description"] do %>
                            <p class="text-gray-600 dark:text-gray-400 ml-4 mb-1">
                              {result["description"]}
                            </p>
                          <% end %>
                          <%= if not result["passed"] && result["reason"] do %>
                            <div class="ml-4 mt-1 p-1.5 bg-red-100 dark:bg-red-900/40 rounded">
                              <span class="text-red-800 dark:text-red-200 font-mono text-xs">
                                {result["reason"]}
                              </span>
                            </div>
                          <% end %>
                          <%= if result["expected"] || result["actual"] do %>
                            <div class="ml-4 mt-1 grid grid-cols-2 gap-2">
                              <%= if result["expected"] do %>
                                <div>
                                  <span class="text-gray-500 dark:text-gray-500 font-medium">
                                    Expected:
                                  </span>
                                  <code class="block mt-0.5 text-gray-700 dark:text-gray-300 font-mono bg-white dark:bg-gray-800 p-1 rounded">
                                    {inspect(result["expected"])}
                                  </code>
                                </div>
                              <% end %>
                              <%= if result["actual"] do %>
                                <div>
                                  <span class="text-gray-500 dark:text-gray-500 font-medium">
                                    Actual:
                                  </span>
                                  <code class="block mt-0.5 text-gray-700 dark:text-gray-300 font-mono bg-white dark:bg-gray-800 p-1 rounded">
                                    {inspect(result["actual"])}
                                  </code>
                                </div>
                              <% end %>
                            </div>
                          <% end %>
                        </div>
                      </div>
                    </div>
                  <% end %>
                </div>
              <% end %>

              <%!-- Execution Timing --%>
              <%= if @test_execution.execution_duration_ms do %>
                <div class="mt-2 text-xs text-gray-500 dark:text-gray-400">
                  Evaluation time: {@test_execution.execution_duration_ms}ms
                </div>
              <% end %>
            </div>
          <% end %>

          <div>
            <span class="text-xs font-medium text-gray-600 dark:text-gray-400">Test ID:</span>
            <div class="mt-0.5 flex items-center gap-2">
              <code class="text-xs text-gray-600 dark:text-gray-400 font-mono">{@test.id}</code>
              <button
                type="button"
                phx-hook="CopyContent"
                id={"copy-test-id-expanded-#{@test.id}"}
                data-copy-text={@test.id}
                class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-purple-800 rounded transition-colors duration-150"
                title="Copy test ID to clipboard"
              >
                <.icon name="hero-clipboard-document" class="w-3 h-3" />
              </button>
            </div>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders a real-time table of applied routing rules executions.
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :tenant_id, :string, default: nil
  attr :time_range, :any, default: 5
  attr :date_from, :string, default: nil
  attr :date_to, :string, default: nil
  attr :expanded_rules, :any, default: MapSet.new()
  attr :page, :integer, default: 1
  attr :per_page, :integer, default: 20
  attr :total_count, :integer, default: 0
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :rules_filters, :map, default: %{}
  attr :filter_form, :any, default: nil
  attr :rules_active_filter_count, :integer, default: 0
  attr :return_to, :string, default: nil
  attr :filters_collapsed, :boolean, default: false

  def applied_rules_table(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Filter Panel --%>
      <div class={[
        "bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg transition-all",
        if(@filters_collapsed, do: "px-3 py-1.5", else: "p-4")
      ]}>
        <%!-- Collapsed State --%>
        <button
          :if={@filters_collapsed}
          type="button"
          phx-click="toggle_filters"
          class="flex items-center gap-1.5 w-full text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
          aria-label="Expand filters"
        >
          <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
            <.icon name="hero-chevron-right" class="w-4 h-4" />
          </div>
          <h3 class="flex-1 text-sm font-semibold text-gray-900 dark:text-white">
            Filters
          </h3>
        </button>

        <%!-- Expanded State --%>
        <button
          :if={!@filters_collapsed}
          type="button"
          phx-click="toggle_filters"
          class="flex items-center gap-1.5 mb-4 w-full text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
          aria-label="Collapse filters"
        >
          <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
            <.icon name="hero-chevron-down" class="w-4 h-4" />
          </div>
          <p class="flex-1 text-sm text-gray-600 dark:text-gray-400">
            Filter applied routing rules
          </p>
        </button>

        <.form
          :if={!@filters_collapsed}
          for={Map.get(assigns, :filter_form, %{})}
          phx-change="update_rules_filters"
          id="rules-filter-form"
        >
          <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-6 gap-4">
            <%!-- Rule Name Search --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Rule Name
              </label>
              <input
                type="text"
                name="rules_filters[rule_name]"
                value={Map.get(assigns, :rules_filters, %{}) |> Map.get("rule_name", "")}
                placeholder="Search rule..."
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <%!-- Host Filter --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Host
              </label>
              <input
                type="text"
                name="rules_filters[host]"
                value={Map.get(assigns, :rules_filters, %{}) |> Map.get("host", "")}
                placeholder="example.com"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <%!-- Method Filter --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Method
              </label>
              <select
                name="rules_filters[method]"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option
                  value=""
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == ""}
                >
                  All
                </option>
                <option
                  value="GET"
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "GET"}
                >
                  GET
                </option>
                <option
                  value="POST"
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "POST"}
                >
                  POST
                </option>
                <option
                  value="PUT"
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "PUT"}
                >
                  PUT
                </option>
                <option
                  value="PATCH"
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "PATCH"}
                >
                  PATCH
                </option>
                <option
                  value="DELETE"
                  selected={
                    Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "DELETE"
                  }
                >
                  DELETE
                </option>
                <option
                  value="HEAD"
                  selected={Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "HEAD"}
                >
                  HEAD
                </option>
                <option
                  value="OPTIONS"
                  selected={
                    Map.get(assigns, :rules_filters, %{}) |> Map.get("method", "") == "OPTIONS"
                  }
                >
                  OPTIONS
                </option>
              </select>
            </div>

            <%!-- Status Filter --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Status
              </label>
              <select
                name="rules_filters[status]"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option
                  value="all"
                  selected={
                    Map.get(assigns, :rules_filters, %{}) |> Map.get("status", "all") == "all"
                  }
                >
                  All
                </option>
                <option
                  value="success"
                  selected={
                    Map.get(assigns, :rules_filters, %{}) |> Map.get("status", "all") == "success"
                  }
                >
                  Success
                </option>
                <option
                  value="error"
                  selected={
                    Map.get(assigns, :rules_filters, %{}) |> Map.get("status", "all") == "error"
                  }
                >
                  Error
                </option>
              </select>
            </div>

            <%!-- Path Search --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Path
              </label>
              <input
                type="text"
                name="rules_filters[path]"
                value={Map.get(assigns, :rules_filters, %{}) |> Map.get("path", "")}
                placeholder="/api/..."
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>

            <%!-- Time Range --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Time Range
              </label>
              <select
                name="time_range"
                phx-change="change_rules_time_range"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option value="5" selected={@time_range == 5}>Last 5 minutes</option>
                <option value="15" selected={@time_range == 15}>Last 15 minutes</option>
                <option value="30" selected={@time_range == 30}>Last 30 minutes</option>
                <option value="60" selected={@time_range == 60}>Last hour</option>
                <option value="360" selected={@time_range == 360}>Last 6 hours</option>
                <option value="1440" selected={@time_range == 1440}>Last 24 hours</option>
                <option value="10080" selected={@time_range == 10080}>Last 7 days</option>
                <option value="custom" selected={@time_range == :custom or @time_range == "custom"}>
                  Custom Range
                </option>
              </select>
            </div>
          </div>

          <%!-- Custom Date Range Inputs --%>
          <div
            :if={@time_range == :custom or @time_range == "custom"}
            class="grid grid-cols-1 md:grid-cols-2 gap-4 mt-4"
          >
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                From
              </label>
              <input
                type="datetime-local"
                name="date_from"
                value={@date_from}
                phx-change="change_rules_date_range"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                To
              </label>
              <input
                type="datetime-local"
                name="date_to"
                value={@date_to}
                phx-change="change_rules_date_range"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
            </div>
          </div>

          <%!-- Filter Actions --%>
          <div class="flex items-center justify-end gap-2 mt-4">
            <span
              :if={Map.get(assigns, :rules_active_filter_count, 0) > 0}
              class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap"
            >
              {Map.get(assigns, :rules_active_filter_count, 0)} active {if Map.get(
                                                                             assigns,
                                                                             :rules_active_filter_count,
                                                                             0
                                                                           ) == 1,
                                                                           do: "filter",
                                                                           else: "filters"}
            </span>
            <button
              type="button"
              phx-click="clear_rules_filters"
              disabled={Map.get(assigns, :rules_active_filter_count, 0) == 0}
              class={[
                "px-3 py-2 rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 whitespace-nowrap text-sm flex items-center",
                if(Map.get(assigns, :rules_active_filter_count, 0) > 0,
                  do: "bg-gray-600 text-white hover:bg-gray-700",
                  else:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed"
                )
              ]}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" />
              <span class="hidden sm:inline ml-1">
                Clear
              </span>
            </button>
            <span
              :if={Map.get(assigns, :paused, false) && Map.get(assigns, :pending_updates, 0) > 0}
              class="px-2 py-1 text-xs bg-amber-600 text-white rounded-full animate-pulse whitespace-nowrap"
            >
              {Map.get(assigns, :pending_updates, 0)} pending
            </span>
            <button
              type="button"
              phx-click="toggle_pause"
              phx-disable-with="Processing..."
              class={"px-3 py-2 text-white rounded-md whitespace-nowrap text-sm focus:outline-none focus:ring-2 flex items-center " <> if(Map.get(assigns, :paused, false), do: "bg-amber-600 hover:bg-amber-700 focus:ring-amber-500", else: "bg-gray-600 hover:bg-gray-700 focus:ring-gray-500")}
            >
              <%= if Map.get(assigns, :paused, false) do %>
                <.icon name="hero-play" class="w-4 h-4" />
                <span class="hidden sm:inline ml-1">
                  Resume
                </span>
              <% else %>
                <.icon name="hero-pause" class="w-4 h-4" />
                <span class="hidden sm:inline ml-1">
                  Pause
                </span>
              <% end %>
            </button>
          </div>
        </.form>
      </div>

      <%!-- Rules Table --%>
      <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
        <div class="overflow-x-auto">
          <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
            <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
              <tr>
                <th colspan="7" class="p-0">
                  <div class="flex items-center w-full">
                    <%!-- Timestamp: show on sm+ --%>
                    <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Timestamp
                      <span class="text-[10px] text-gray-400 normal-case">
                        ({get_timezone_abbreviation(@timezone)})
                      </span>
                    </div>
                    <%!-- Rule: always visible, flexible --%>
                    <div class="flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Rule
                    </div>
                    <%!-- Host: show on lg+ --%>
                    <div class="hidden lg:block w-48 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Host
                    </div>
                    <%!-- Method: hidden on smallest screens --%>
                    <div class="hidden sm:block w-24 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Method
                    </div>
                    <%!-- Path: show on lg+, flexible --%>
                    <div class="hidden lg:block flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Path
                    </div>
                    <%!-- Status: always visible --%>
                    <div class="w-32 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Status
                    </div>
                    <%!-- Duration: show on md+ --%>
                    <div class="hidden md:block w-24 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                      Duration
                    </div>
                  </div>
                </th>
              </tr>
            </thead>
            <tbody
              id="applied-rules-stream"
              phx-update="stream"
              phx-hook="RuleRowExpander"
              class="bg-white dark:bg-gray-800 divide-y divide-gray-300 dark:divide-gray-600"
            >
              <tr
                :for={{dom_id, execution} <- @stream}
                id={dom_id}
                data-row-id={execution.id}
                class={[
                  "group transition-all duration-150",
                  if(MapSet.member?(@expanded_rules, execution.id),
                    do:
                      "bg-gray-50 dark:bg-gray-700 ring-1 ring-gray-300 dark:ring-gray-600 border-l-2 border-gray-300 dark:border-gray-600",
                    else:
                      "hover:bg-gray-50 dark:hover:bg-gray-700/50 border-l-2 border-transparent hover:border-gray-300 dark:hover:border-gray-600"
                  )
                ]}
              >
                <td colspan="7" class="p-0">
                  <!-- Main row content using flexbox for responsive alignment -->
                  <div class="main-row-content flex items-center w-full cursor-pointer">
                    <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                      {format_timestamp(execution.inserted_at, @timezone)}
                    </div>
                    <div class="flex-1 min-w-0 px-6 py-3 text-sm text-gray-900 dark:text-white">
                      <div class="truncate">
                        <span class="font-medium" title={get_rule_name(execution)}>
                          {get_rule_name(execution)}
                        </span>
                      </div>
                    </div>
                    <div class="hidden lg:block w-48 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-900 dark:text-white font-mono">
                      <div class="truncate">
                        {get_host_from_url(execution.original_url)}
                      </div>
                    </div>
                    <div class="hidden sm:block w-24 flex-shrink-0 px-6 py-3 whitespace-nowrap">
                      <.method_badge method={execution.method || "GET"} />
                    </div>
                    <div class="hidden lg:block flex-1 min-w-0 px-6 py-3 text-sm text-gray-900 dark:text-white font-mono">
                      <div class="truncate" title={get_path_from_url(execution.original_url)}>
                        {get_path_from_url(execution.original_url)}
                      </div>
                    </div>
                    <div class="w-32 flex-shrink-0 px-6 py-3 whitespace-nowrap">
                      <span
                        :if={execution.success}
                        class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"
                      >
                        <.icon name="hero-check-circle" class="w-3 h-3 mr-1" /> Success
                      </span>
                      <span
                        :if={!execution.success}
                        class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
                        title={execution.error_message}
                      >
                        <.icon name="hero-x-circle" class="w-3 h-3 mr-1" /> Failed
                      </span>
                    </div>
                    <div class="hidden md:block w-24 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                      <span :if={execution.execution_time_ms}>
                        {Float.round(execution.execution_time_ms, 2)}ms
                      </span>
                      <span :if={!execution.execution_time_ms} class="text-gray-400">
                        -
                      </span>
                    </div>
                  </div>
                  
    <!-- Expanded details (render based on server state) -->
                  <div
                    class="row-details bg-gray-50 dark:bg-gray-800 px-6 py-4 border-t border-gray-300 dark:border-gray-600"
                    style={"display: #{if MapSet.member?(@expanded_rules, execution.id), do: "block", else: "none"};"}
                  >
                    <!-- Collapse header -->
                    <div class="flex items-center mb-4">
                      <button
                        type="button"
                        class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-600 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                        title="Collapse details"
                        aria-label="Collapse row details"
                      >
                        <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                        <span class="hidden sm:inline">Collapse</span>
                      </button>
                      <h3 class="text-sm font-semibold text-gray-800 dark:text-gray-200">
                        Rule Execution Details
                      </h3>
                    </div>
                    <div class="space-y-6">
                      <%!-- URL Transformation --%>
                      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
                        <div>
                          <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">
                            Original URL
                          </h4>
                          <div class="bg-white dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
                            <code class="text-sm text-gray-900 dark:text-white break-all">
                              {execution.original_url}
                            </code>
                          </div>
                        </div>
                        <div>
                          <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">
                            Transformed URL
                          </h4>
                          <div class="bg-white dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
                            <code class={[
                              "text-sm break-all",
                              if(execution.transformed_url != execution.original_url,
                                do: "text-blue-600 dark:text-blue-400",
                                else: "text-gray-500 dark:text-gray-400 italic"
                              )
                            ]}>
                              {if execution.transformed_url != execution.original_url,
                                do: execution.transformed_url,
                                else: "No URL transformation"}
                            </code>
                          </div>
                        </div>
                      </div>

                      <%!-- Transformations Applied --%>
                      <div :if={
                        execution.transformations_applied &&
                          map_size(execution.transformations_applied) > 0
                      }>
                        <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">
                          Transformations Applied
                        </h4>
                        <div class="bg-white dark:bg-gray-800 rounded-lg border border-gray-200 dark:border-gray-700 divide-y divide-gray-200 dark:divide-gray-700">
                          <%= for {type, details} <- execution.transformations_applied || %{} do %>
                            <div class="p-3">
                              {render_transformation(type, details)}
                            </div>
                          <% end %>
                        </div>
                      </div>

                      <%!-- Execution Info --%>
                      <div class="grid grid-cols-2 lg:grid-cols-4 gap-4">
                        <div>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Status
                          </span>
                          <div class="mt-1">
                            <span
                              :if={execution.conditions_matched}
                              class="inline-flex items-center text-sm text-green-700 dark:text-green-400"
                            >
                              <.icon name="hero-check-circle" class="w-4 h-4 mr-1" />
                              Conditions Matched
                            </span>
                            <span
                              :if={!execution.conditions_matched}
                              class="inline-flex items-center text-sm text-red-700 dark:text-red-400"
                            >
                              <.icon name="hero-x-circle" class="w-4 h-4 mr-1" /> No Match
                            </span>
                          </div>
                        </div>

                        <div>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Execution Time
                          </span>
                          <div class="mt-1 text-sm font-medium text-gray-900 dark:text-white">
                            {if execution.execution_time_ms,
                              do: "#{Float.round(execution.execution_time_ms, 2)}ms",
                              else: "-"}
                          </div>
                        </div>

                        <div :if={execution.exchange_id}>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Exchange ID
                          </span>
                          <div class="mt-1">
                            <code class="text-xs text-gray-600 dark:text-gray-400">
                              {execution.exchange_id}
                            </code>
                          </div>
                        </div>

                        <div :if={is_loaded?(execution.routing_rule)}>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Priority
                          </span>
                          <div class="mt-1 text-sm font-medium text-gray-900 dark:text-white">
                            {execution.routing_rule.priority}
                          </div>
                        </div>
                      </div>

                      <%!-- Rule Info --%>
                      <div
                        :if={is_loaded?(execution.routing_rule)}
                        class="grid grid-cols-1 lg:grid-cols-2 gap-4"
                      >
                        <div>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Rule Name
                          </span>
                          <div class="mt-1">
                            <.link
                              navigate={
                                build_edit_link(
                                  "/routing-rules/#{execution.routing_rule.id}/edit",
                                  @return_to
                                )
                              }
                              class="text-sm font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
                            >
                              {execution.routing_rule.name}
                            </.link>
                          </div>
                        </div>

                        <div :if={execution.routing_rule.description}>
                          <span class="text-xs font-medium text-gray-500 dark:text-gray-400">
                            Rule Description
                          </span>
                          <div class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                            {execution.routing_rule.description}
                          </div>
                        </div>
                      </div>

                      <%!-- Error Message --%>
                      <div
                        :if={execution.error_message}
                        class="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded-lg p-4"
                      >
                        <div class="flex">
                          <.icon
                            name="hero-exclamation-triangle"
                            class="w-5 h-5 text-red-600 dark:text-red-400 mt-0.5"
                          />
                          <div class="ml-3">
                            <h3 class="text-sm font-medium text-red-800 dark:text-red-200">
                              Execution Error
                            </h3>
                            <div class="mt-1 text-sm text-red-700 dark:text-red-300">
                              {execution.error_message}
                            </div>
                          </div>
                        </div>
                      </div>
                    </div>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div
          :if={@stream.inserts == [] and @stream.deletes == []}
          class="text-center py-8 text-gray-500"
        >
          No routing rule executions to display
        </div>

        <%!-- New Rules Notification --%>
        <div
          :if={@page != 1 && Map.get(assigns, :new_rules_count, 0) > 0}
          class="bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-lg p-4 mb-4 flex items-center justify-between"
        >
          <div class="flex items-center gap-3">
            <.icon name="hero-information-circle" class="w-5 h-5 text-blue-600 dark:text-blue-400" />
            <div>
              <p class="text-sm font-medium text-blue-900 dark:text-blue-100">
                {Map.get(assigns, :new_rules_count, 0)} new {if Map.get(assigns, :new_rules_count, 0) ==
                                                                  1,
                                                                do: "rule execution",
                                                                else: "rule executions"}
              </p>
              <p class="text-xs text-blue-700 dark:text-blue-300">
                New rule executions are only shown on page 1
              </p>
            </div>
          </div>
          <.reactive_button
            variant="outline"
            size="sm"
            phx-click="rules_page_change"
            phx-value-page="1"
          >
            Go to Page 1
          </.reactive_button>
        </div>

        <%!-- Pagination Controls --%>
        <.reactive_pagination
          current_page={@page}
          total_pages={ceil(@total_count / @per_page)}
          total_count={@total_count}
          per_page={@per_page}
          page_event="rules_page_change"
        />
      </div>
    </div>
    """
  end

  # Helper function to build edit links with return_to parameter
  defp build_edit_link(base_path, nil), do: base_path

  defp build_edit_link(base_path, return_to) when is_binary(return_to) do
    "#{base_path}?return_to=#{URI.encode_www_form(return_to)}"
  end

  defp build_edit_link(base_path, _), do: base_path

  @doc """
  Renders a compact list of test executions for display in expanded test rows.
  """
  attr :executions, :list, required: true
  attr :timezone, :string, default: "UTC"

  def test_execution_list(assigns) do
    ~H"""
    <div class="space-y-2">
      <div :for={execution <- @executions} class="space-y-1">
        <div class="execution-row border border-gray-200 dark:border-gray-700 rounded p-3 hover:bg-gray-50 dark:hover:bg-gray-700 transition-colors">
          <%!-- Header row with main info --%>
          <div class="flex items-center gap-3 mb-2">
            <%!-- Timestamp --%>
            <span class="text-gray-600 dark:text-gray-400 text-xs w-20 flex-shrink-0">
              {format_relative_time(execution.inserted_at, @timezone)}
            </span>
            <%!-- Test Type Badge --%>
            <%= if execution.test do %>
              <%= cond do %>
                <% execution.test.type == :mock && execution.assertion_results && map_size(execution.assertion_results) > 0 -> %>
                  <%!-- Mock test with assertion evaluation --%>
                  <span class="inline-flex px-2 py-0.5 text-xs font-semibold rounded-full flex-shrink-0 bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200">
                    Assert
                  </span>
                <% execution.test.type == :mock -> %>
                  <%!-- Mock response execution --%>
                  <span class="inline-flex px-2 py-0.5 text-xs font-semibold rounded-full flex-shrink-0 bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200">
                    Mock
                  </span>
                <% execution.test.type == :assert -> %>
                  <%!-- Assert test execution --%>
                  <span class="inline-flex px-2 py-0.5 text-xs font-semibold rounded-full flex-shrink-0 bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200">
                    Assert
                  </span>
                <% true -> %>
                  <%!-- Fallback --%>
                  <span class="inline-flex px-2 py-0.5 text-xs font-semibold rounded-full flex-shrink-0 bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200">
                    {String.capitalize(to_string(execution.test.type))}
                  </span>
              <% end %>
            <% end %>
            <%!-- Result Badge --%>
            <span class={[
              "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium flex-shrink-0",
              result_badge_class(execution.execution_result)
            ]}>
              <.icon name={badge_icon(execution.execution_result)} class="w-3 h-3 mr-1" />
              {String.capitalize(to_string(execution.execution_result))}
            </span>
            <%!-- Match Type --%>
            <span class="text-xs text-gray-500 dark:text-gray-400 flex-shrink-0">
              {format_match_type(execution.match_type)}
            </span>
            <%!-- Duration --%>
            <%= if execution.execution_duration_ms do %>
              <span class="text-xs text-gray-500 dark:text-gray-400 flex-shrink-0">
                {execution.execution_duration_ms}ms
              </span>
            <% end %>
            <%!-- Link to Exchange (if available) --%>
            <%= if execution.http_exchange do %>
              <.link
                navigate={~p"/monitor?id=#{execution.http_exchange.id}"}
                class="text-xs text-blue-600 dark:text-blue-400 hover:underline ml-auto flex-shrink-0"
              >
                View Exchange →
              </.link>
            <% end %>
          </div>

          <%!-- Details row with HTTP exchange info --%>
          <%= if execution.http_exchange do %>
            <div class="text-xs text-gray-600 dark:text-gray-400 space-y-1 pl-2 border-l-2 border-gray-300 dark:border-gray-600">
              <div class="flex items-center gap-2">
                <span class="font-medium">{execution.http_exchange.method}</span>
                <span class="text-gray-400">→</span>
                <span class="truncate">{execution.http_exchange.url}</span>
              </div>
              <%= if execution.http_exchange.status_code do %>
                <div>
                  <span class="font-medium">Status:</span>
                  <span class={[
                    execution.http_exchange.status_code >= 200 &&
                      execution.http_exchange.status_code < 300 &&
                      "text-green-600 dark:text-green-400",
                    execution.http_exchange.status_code >= 400 && "text-red-600 dark:text-red-400"
                  ]}>
                    {execution.http_exchange.status_code}
                  </span>
                  <%= if execution.http_exchange.response_time_ms do %>
                    <span class="ml-2">
                      ({execution.http_exchange.response_time_ms}ms)
                    </span>
                  <% end %>
                </div>
              <% end %>
              <div class="flex items-center gap-1">
                <span class="font-medium">Exchange ID:</span>
                <span class="font-mono text-gray-900 dark:text-white">
                  {execution.http_exchange.id}
                </span>
                <button
                  type="button"
                  phx-hook="CopyContent"
                  id={"copy-execution-exchange-id-#{execution.id}"}
                  data-copy-text={execution.http_exchange.id}
                  class="inline-flex items-center p-0.5 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                  title="Copy exchange ID to clipboard"
                >
                  <.icon name="hero-clipboard-document" class="w-3 h-3" />
                </button>
              </div>
            </div>
          <% end %>

          <%!-- Assertion details (show all assertions from test) --%>
          <% # Extract assertion list from test.assertions structure
          # For request assertions: test.assertions["request"]["assertions"]
          # For response assertions: test.assertions["assertions"]
          test_assertions =
            cond do
              execution.test && execution.test.assertions && is_map(execution.test.assertions) ->
                request_assertions =
                  get_in(execution.test.assertions, ["request", "assertions"]) || []

                response_assertions = Map.get(execution.test.assertions, "assertions", [])
                request_assertions ++ response_assertions

              true ->
                []
            end %>
          <%= if length(test_assertions) > 0 do %>
            <div class="mt-2 pl-2 border-l-2 border-gray-300 dark:border-gray-600 text-xs">
              <div class="font-medium mb-1 text-gray-700 dark:text-gray-300">Assertion Rules:</div>
              <ul class="space-y-1">
                <%= for test_assertion <- test_assertions do %>
                  <% # Find if this assertion was evaluated in execution_results
                  assertion_type = test_assertion["type"]

                  # Get all assertion results from execution
                  all_assertion_results =
                    if execution.assertion_results && is_map(execution.assertion_results) do
                      Map.get(execution.assertion_results, "assertions", [])
                    else
                      []
                    end

                  execution_result =
                    Enum.find(all_assertion_results, fn a ->
                      Map.get(a, "assertion_type") == assertion_type
                    end)

                  # Determine pass/fail status:
                  # - If we have a specific result for this assertion, use it
                  # - If no results at all and execution failed/errored, show as unknown (gray)
                  # - If no results but execution succeeded, show as passed
                  {passed, unknown} =
                    cond do
                      execution_result != nil ->
                        {Map.get(execution_result, "passed", false), false}

                      all_assertion_results == [] and execution.execution_result in [:error, :failure] ->
                        {false, true}

                      true ->
                        {true, false}
                    end %>
                  <li class={[
                    "flex items-start gap-2",
                    passed && !unknown && "text-green-600 dark:text-green-400",
                    !passed && !unknown && "text-red-600 dark:text-red-400",
                    unknown && "text-gray-500 dark:text-gray-400"
                  ]}>
                    <span class="flex-shrink-0">
                      <%= cond do %>
                        <% unknown -> %>
                          ?
                        <% passed -> %>
                          ✓
                        <% true -> %>
                          ✗
                      <% end %>
                    </span>
                    <span>
                      <span class="font-medium">{test_assertion["type"]}</span>
                      <% # Format value - truncate body assertions to 100 chars
                      raw_value = test_assertion["value"] || test_assertion["expected"] || ""
                      value_str = if is_binary(raw_value), do: raw_value, else: inspect(raw_value)

                      display_value =
                        if String.contains?(test_assertion["type"] || "", "body") &&
                             String.length(value_str) > 100 do
                          String.slice(value_str, 0, 100) <> "..."
                        else
                          value_str
                        end %>
                      <span class="text-gray-600 dark:text-gray-400">
                        {test_assertion["operator"] || ""} {display_value}
                      </span>
                      <%= if !passed && execution_result do %>
                        <span class="text-gray-600 dark:text-gray-400">
                          - {Map.get(execution_result, "reason", "failed")}
                        </span>
                        <%= if actual_value = Map.get(execution_result, "actual") do %>
                          <span class="text-gray-500 dark:text-gray-500">
                            (actual: {inspect(actual_value)})
                          </span>
                        <% end %>
                      <% end %>
                    </span>
                  </li>
                <% end %>
              </ul>
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # Helper functions for test execution display

  defp format_relative_time(datetime, _timezone) when is_nil(datetime), do: "N/A"

  defp format_relative_time(datetime, _timezone) do
    now = DateTime.utc_now()
    diff_seconds = DateTime.diff(now, datetime, :second)

    cond do
      diff_seconds < 60 ->
        "#{diff_seconds}s ago"

      diff_seconds < 3600 ->
        minutes = div(diff_seconds, 60)
        "#{minutes}m ago"

      diff_seconds < 86400 ->
        hours = div(diff_seconds, 3600)
        "#{hours}h ago"

      true ->
        days = div(diff_seconds, 86400)
        "#{days}d ago"
    end
  end

  defp result_badge_class(:success),
    do: "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"

  defp result_badge_class(:failure),
    do: "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"

  defp result_badge_class(:error),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"

  defp result_badge_class(_), do: "bg-gray-100 text-gray-800 dark:bg-gray-900 dark:text-gray-200"

  defp badge_icon(:success), do: "hero-check-circle"
  defp badge_icon(:failure), do: "hero-x-circle"
  defp badge_icon(:error), do: "hero-exclamation-circle"
  defp badge_icon(_), do: "hero-question-mark-circle"

  defp format_match_type(:header), do: "Header Match"
  defp format_match_type(:conditions), do: "Conditions Match"
  defp format_match_type(_), do: "Unknown"
end
