defmodule ReactiveProxyWeb.Components.PassthroughHostsTable do
  @moduledoc """
  Component for displaying a paginated table of passthrough hosts.
  Shows all hosts with passthrough traffic, sortable and searchable.
  """

  use ReactiveProxyWeb, :html
  alias Phoenix.LiveView.JS

  attr :host, :string, required: true
  attr :recording_mode, :atom, default: :record_all
  attr :id_prefix, :string, default: "passthrough"
  attr :target, :any, default: nil

  defp passthrough_actions_dropdown(assigns) do
    ~H"""
    <div
      class="relative actions-dropdown"
      phx-click-away={JS.hide(to: "#passthrough_menu_#{@id_prefix}")}
      data-no-expand="true"
    >
      <button
        type="button"
        phx-click={JS.toggle(to: "#passthrough_menu_#{@id_prefix}")}
        class="inline-flex items-center px-3 py-1.5 text-xs font-medium text-gray-700 dark:text-gray-200 bg-white dark:bg-gray-700 border border-gray-300 dark:border-gray-600 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 rounded-md shadow-sm"
        id={"passthrough_button_#{@id_prefix}"}
        data-no-expand="true"
      >
        <.icon name="hero-ellipsis-vertical" class="w-4 h-4" />
        <span class="ml-1">Actions</span>
      </button>

      <div
        id={"passthrough_menu_#{@id_prefix}"}
        class="hidden fixed right-4 w-56 rounded-md shadow-lg bg-white dark:bg-gray-800 ring-1 ring-black ring-opacity-5 divide-y divide-gray-100 dark:divide-gray-700"
        style="z-index: 9999;"
      >
        <%!-- Actions for record_selected mode: add to recorded_hosts --%>
        <div :if={@recording_mode == :record_selected} class="py-1">
          <button
            type="button"
            phx-click={
              JS.push("record_passthrough_host", value: %{host: @host}, target: @target)
              |> JS.hide(to: "#passthrough_menu_#{@id_prefix}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            title="Add exact host to recorded list"
          >
            <.icon name="hero-check-circle" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
            <span>Record Host</span>
          </button>

          <button
            type="button"
            phx-click={
              JS.push("record_passthrough_domain", value: %{host: @host}, target: @target)
              |> JS.hide(to: "#passthrough_menu_#{@id_prefix}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            title="Add entire domain to recorded list (includes all subdomains)"
          >
            <.icon name="hero-globe-alt" class="w-4 h-4 mr-2 text-indigo-600 dark:text-indigo-400" />
            <span>Record Domain</span>
          </button>
        </div>
        <%!-- Actions for record_all mode: remove from ignored_hosts --%>
        <div :if={@recording_mode == :record_all} class="py-1">
          <button
            type="button"
            phx-click={
              JS.push("stop_ignoring_host", value: %{host: @host}, target: @target)
              |> JS.hide(to: "#passthrough_menu_#{@id_prefix}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            title="Remove exact host from ignored list to start recording"
          >
            <.icon name="hero-eye" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
            <span>Stop Ignoring Host</span>
          </button>

          <button
            type="button"
            phx-click={
              JS.push("stop_ignoring_domain", value: %{host: @host}, target: @target)
              |> JS.hide(to: "#passthrough_menu_#{@id_prefix}")
            }
            class="w-full text-left px-4 py-2 text-sm text-gray-700 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 flex items-center"
            title="Remove domain from ignored list (stops ignoring all subdomains)"
          >
            <.icon name="hero-globe-alt" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
            <span>Stop Ignoring Domain</span>
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :hosts_data, :map, required: true
  attr :loading, :boolean, default: false
  attr :streams, :map, required: true
  attr :passthrough_hosts_stream, :any, default: nil
  attr :time_range, :any, default: 5
  attr :date_from, :string, default: nil
  attr :date_to, :string, default: nil
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :new_hosts_count, :integer, default: 0
  attr :recording_mode, :atom, default: :record_all
  attr :timezone, :string, default: "UTC"
  attr :filters_collapsed, :boolean, default: false
  attr :target, :any, default: nil

  def passthrough_hosts_table(assigns) do
    ~H"""
    <%!-- Filter Panel --%>
    <div class={[
      "bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg transition-all",
      if(@filters_collapsed, do: "px-3 py-1.5", else: "p-4")
    ]}>
      <%!-- Collapsed State --%>
      <% active_filter_count =
        Enum.count(
          [
            Map.get(@hosts_data || %{}, :host_filter, "") != "",
            Map.get(@hosts_data || %{}, :protocol_filter, "") != "",
            Map.get(@hosts_data || %{}, :reason_filter, "") != ""
          ],
          & &1
        ) %>
      <div :if={@filters_collapsed} class="flex items-center gap-2">
        <button
          type="button"
          phx-click="toggle_filters"
          phx-target={@target}
          class="flex items-center gap-1.5 flex-1 text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
          aria-label="Expand filters"
        >
          <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
            <.icon name="hero-chevron-right" class="w-4 h-4" />
          </div>
          <h3 class="flex-1 text-sm font-semibold text-gray-900 dark:text-white">
            Filters
          </h3>
          <span
            :if={active_filter_count > 0}
            class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
          >
            {active_filter_count}
          </span>
          <span
            :if={@hosts_data && @hosts_data.total_count > 0}
            class="text-sm text-gray-500 dark:text-gray-400"
          >
            Showing {min(@hosts_data.page * @hosts_data.per_page, @hosts_data.total_count)} of {@hosts_data.total_count} hosts
          </span>
        </button>
        <button
          type="button"
          phx-click="clear_passthrough_filters"
          phx-target={@target}
          disabled={active_filter_count == 0}
          class={[
            "p-1.5 rounded transition-colors",
            if(active_filter_count > 0,
              do:
                "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700",
              else: "text-gray-300 dark:text-gray-600 cursor-not-allowed"
            )
          ]}
          title="Clear all filters"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
        <button
          type="button"
          phx-click="toggle_pause"
          phx-target={@target}
          class={"p-1.5 rounded transition-colors " <> if(@paused, do: "text-amber-600 hover:text-amber-700 dark:text-amber-400 dark:hover:text-amber-300 hover:bg-amber-100 dark:hover:bg-amber-900/30", else: "text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700")}
          title={if @paused, do: "Resume", else: "Pause"}
        >
          <%= if @paused do %>
            <.icon name="hero-play" class="w-4 h-4" />
          <% else %>
            <.icon name="hero-pause" class="w-4 h-4" />
          <% end %>
        </button>
        <button
          type="button"
          phx-click="refresh"
          phx-target={@target}
          class="p-1.5 text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 hover:bg-blue-100 dark:hover:bg-blue-900/30 rounded transition-colors"
          title="Refresh"
        >
          <.icon name="hero-arrow-path" class="w-4 h-4" />
        </button>
      </div>

      <%!-- Expanded State --%>
      <button
        :if={!@filters_collapsed}
        type="button"
        phx-click="toggle_filters"
        phx-target={@target}
        class="flex items-center gap-1.5 mb-4 w-full text-left hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
        aria-label="Collapse filters"
      >
        <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
          <.icon name="hero-chevron-down" class="w-4 h-4" />
        </div>
        <p class="flex-1 text-sm text-gray-600 dark:text-gray-400">
          Filter passthrough hosts
        </p>
      </button>

      <form :if={!@filters_collapsed} phx-change="filter_hosts" phx-target={@target}>
        <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-6 gap-4">
          <%!-- Host Filter --%>
          <.reactive_filter_text_input
            label="Host"
            name="host_filter"
            value={Map.get(@hosts_data || %{}, :host_filter, "")}
            placeholder="Search host..."
            id="host-filter"
            phx-debounce="300"
          />
          <%!-- Protocol Filter --%>
          <.reactive_filter_select
            label="Type"
            name="protocol_filter"
            value={Map.get(@hosts_data || %{}, :protocol_filter, "")}
            options={[
              {"All", ""},
              {"HTTPS", "https"},
              {"HTTP", "http"},
              {"Fallback", "fallback"}
            ]}
            id="protocol-filter"
          />
          <%!-- Reason Filter --%>
          <.reactive_filter_select
            label="Reason"
            name="reason_filter"
            value={Map.get(@hosts_data || %{}, :reason_filter, "")}
            options={[
              {"All", ""},
              {"Rate Limited", "rate_limited_http"},
              {"Normal", "normal"}
            ]}
            id="reason-filter"
          />
          <%!-- Time Range Filter --%>
          <.reactive_filter_select
            label="Time Range"
            name="time_range"
            value={to_string(@time_range)}
            options={FilterHelpers.time_range_options()}
            id="time-range"
            phx-change="change_time_range"
            phx-target={@target}
          />
          <%!-- Custom Date Range Inputs --%>
          <.reactive_filter_text_input
            :if={@time_range == :custom or @time_range == "custom"}
            label="From"
            name="date_from"
            type="datetime-local"
            value={@date_from}
            id="passthrough-date-from"
            phx-change="change_passthrough_date_range"
            phx-target={@target}
          />
          <.reactive_filter_text_input
            :if={@time_range == :custom or @time_range == "custom"}
            label="To"
            name="date_to"
            type="datetime-local"
            value={@date_to}
            id="passthrough-date-to"
            phx-change="change_passthrough_date_range"
            phx-target={@target}
          />
        </div>

        <%!-- Filter Actions --%>
        <.reactive_filter_action_bar
          pending_updates={@pending_updates}
          show_pending={@paused && @pending_updates > 0}
          show_default_buttons={false}
          justify="between"
          class="mt-4"
        >
          <:left_content>
            <%= if @hosts_data && @hosts_data.total_count > 0 do %>
              Showing {min(@hosts_data.page * @hosts_data.per_page, @hosts_data.total_count)} of {@hosts_data.total_count} hosts
            <% end %>
          </:left_content>
          <:action>
            <% has_filters =
              Map.get(@hosts_data || %{}, :host_filter, "") != "" ||
                Map.get(@hosts_data || %{}, :protocol_filter, "") != "" %>
            <button
              type="button"
              phx-click="clear_passthrough_filters"
              phx-target={@target}
              disabled={!has_filters}
              class={[
                "px-3 py-2 rounded-md focus:outline-none focus:ring-2 focus:ring-gray-500 flex items-center",
                if(has_filters,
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
          </:action>
          <:action>
            <button
              type="button"
              phx-click="toggle_pause"
              phx-target={@target}
              phx-disable-with="Processing..."
              class={"px-3 py-2 text-white rounded-md whitespace-nowrap focus:outline-none focus:ring-2 flex items-center " <> if(@paused, do: "bg-amber-600 hover:bg-amber-700 focus:ring-amber-500", else: "bg-gray-600 hover:bg-gray-700 focus:ring-gray-500")}
            >
              <%= if @paused do %>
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
          </:action>
          <:action>
            <button
              type="button"
              phx-click="refresh"
              phx-target={@target}
              class="px-3 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 whitespace-nowrap flex items-center phx-click-loading:opacity-75"
              title="Refresh"
            >
              <.icon name="hero-arrow-path" class="w-4 h-4 phx-click-loading:animate-spin" />
              <span class="hidden sm:inline ml-1">Refresh</span>
            </button>
          </:action>
        </.reactive_filter_action_bar>
      </form>
    </div>

    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg">
      <%!-- Table --%>
      <div class="overflow-x-auto overflow-y-visible rounded-lg">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
            <tr>
              <th colspan="8" class="p-0">
                <div class="flex items-center w-full">
                  <%!-- Last Accessed: show on sm+ --%>
                  <div class="hidden sm:block w-56 flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Last Accessed
                    <span class="text-[10px] text-gray-400 normal-case">
                      ({get_timezone_abbreviation(@timezone)})
                    </span>
                  </div>
                  <%!-- Host: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-3 text-left">
                    <button
                      phx-click="sort_hosts"
                      phx-target={@target}
                      phx-value-field="name"
                      class="text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider flex items-center hover:text-gray-900 dark:hover:text-white"
                    >
                      Host
                      <.sort_indicator
                        field="name"
                        current_sort={@hosts_data[:sort_by]}
                        sort_order={@hosts_data[:sort_order]}
                      />
                    </button>
                  </div>
                  <%!-- Type: always visible --%>
                  <div class="w-[8.5rem] flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Type
                  </div>
                  <%!-- Connections: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Connections
                  </div>
                  <%!-- Requests: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Requests
                  </div>
                  <%!-- Traffic: show on lg+ --%>
                  <div class="hidden lg:block w-48 flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Traffic
                  </div>
                  <%!-- Fallbacks: show on lg+ --%>
                  <div class="hidden lg:block w-32 flex-shrink-0 px-6 py-3 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Fallbacks
                  </div>
                  <%!-- Actions: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-3 text-right text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Actions
                  </div>
                </div>
              </th>
            </tr>
          </thead>
          <tbody
            id="passthrough-hosts-table"
            phx-update="stream"
            class="bg-white dark:bg-gray-800"
          >
            <tr
              :if={@loading && (@passthrough_hosts_stream == nil || @passthrough_hosts_stream == [])}
              id="passthrough-hosts-loading"
              class="bg-white dark:bg-gray-800"
            >
              <td colspan="7" class="px-6 py-8 text-center">
                <div class="flex justify-center">
                  <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-500"></div>
                </div>
                <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">Loading hosts...</p>
              </td>
            </tr>

            <tr
              :if={
                !@loading && (!@hosts_data || @hosts_data.hosts == [] || @hosts_data.total_count == 0)
              }
              id="passthrough-hosts-empty"
              class="bg-white dark:bg-gray-800"
            >
              <td colspan="7" class="px-6 py-8 text-center text-sm text-gray-500 dark:text-gray-400">
                No passthrough hosts found
              </td>
            </tr>

            <tr
              :for={{id, host} <- @passthrough_hosts_stream || []}
              id={id}
              class="hover:bg-gray-50 dark:hover:bg-gray-700"
            >
              <td colspan="8" class="p-0">
                <div class="flex items-center w-full">
                  <%!-- Last Accessed: show on sm+ --%>
                  <div class="hidden sm:block w-56 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                    {format_timestamp(host.last_seen, @timezone)}
                  </div>
                  <%!-- Host: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-3 whitespace-nowrap">
                    <div
                      class="text-sm font-medium text-gray-900 dark:text-white truncate"
                      title={host.host}
                    >
                      {host.host}
                    </div>
                  </div>
                  <%!-- Type: always visible --%>
                  <div class="w-[8.5rem] flex-shrink-0 px-6 py-3 whitespace-nowrap">
                    <div class="flex gap-1 items-center min-h-[20px]">
                      <%= for type <- Enum.reject(host.types, &nil_or_empty?/1) do %>
                        <span key={type} class={type_badge_class(type)}>
                          {format_type(type)}
                        </span>
                      <% end %>
                    </div>
                  </div>
                  <%!-- Connections: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                    {format_count(Map.get(host, :connection_count, 0))}
                  </div>
                  <%!-- Requests: show on md+ --%>
                  <div class="hidden md:block w-32 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                    {format_count(Map.get(host, :request_count, 0))}
                  </div>
                  <%!-- Traffic: show on lg+ --%>
                  <div class="hidden lg:block w-48 flex-shrink-0 px-6 py-3 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                    ↑ {format_bytes(host.bytes_sent)} ↓ {format_bytes(host.bytes_received)}
                  </div>
                  <%!-- Fallbacks: show on lg+ --%>
                  <div class="hidden lg:block w-32 flex-shrink-0 px-6 py-3 whitespace-nowrap">
                    <div
                      :if={host.fallback_rate && host.fallback_rate > 0}
                      class={fallback_rate_class(host.fallback_rate)}
                    >
                      {Float.round(host.fallback_rate, 1)}%
                    </div>
                    <div
                      :if={!host.fallback_rate || host.fallback_rate == 0}
                      class="text-sm text-gray-400 dark:text-gray-500"
                    >
                      -
                    </div>
                  </div>
                  <%!-- Actions: show on xl+ --%>
                  <div class="hidden xl:block w-32 flex-shrink-0 px-6 py-4 whitespace-nowrap text-right">
                    <.passthrough_actions_dropdown
                      host={host.host}
                      recording_mode={@recording_mode}
                      id_prefix={"passthrough_#{host.host |> String.replace(".", "_")}"}
                      target={@target}
                    />
                  </div>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <%!-- Pagination Controls --%>
      <div
        :if={@hosts_data && @hosts_data.total_count > 0}
        class="px-6 py-4 border-t border-gray-200 dark:border-gray-700 flex items-center justify-between relative z-10"
      >
        <div class="hidden sm:flex sm:flex-1 sm:items-center sm:justify-between">
          <div>
            <p class="text-sm text-gray-700 dark:text-gray-300">
              Showing
              <span class="font-medium">{(@hosts_data.page - 1) * @hosts_data.per_page + 1}</span>
              to
              <span class="font-medium">
                {min(
                  @hosts_data.page * @hosts_data.per_page,
                  @hosts_data.total_count
                )}
              </span>
              of <span class="font-medium">{@hosts_data.total_count}</span>
              hosts
            </p>
          </div>

          <%!-- New Hosts Notification --%>
          <div
            :if={@hosts_data.page != 1 && Map.get(assigns, :new_hosts_count, 0) > 0}
            class="col-span-2 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-lg p-4 mb-4 flex items-center justify-between"
          >
            <div class="flex items-center gap-3">
              <.icon name="hero-information-circle" class="w-5 h-5 text-blue-600 dark:text-blue-400" />
              <div>
                <p class="text-sm font-medium text-blue-900 dark:text-blue-100">
                  {Map.get(assigns, :new_hosts_count, 0)} new {if Map.get(
                                                                    assigns,
                                                                    :new_hosts_count,
                                                                    0
                                                                  ) == 1,
                                                                  do: "host",
                                                                  else: "hosts"}
                </p>
                <p class="text-xs text-blue-700 dark:text-blue-300">
                  New hosts are only shown on page 1
                </p>
              </div>
            </div>
            <.reactive_button
              variant="outline"
              size="sm"
              phx-click="change_hosts_page"
              phx-target={@target}
              phx-value-page="1"
            >
              Go to Page 1
            </.reactive_button>
          </div>

          <div>
            <nav
              class="relative z-0 inline-flex rounded-md shadow-sm -space-x-px"
              aria-label="Pagination"
            >
              <button
                phx-click="change_hosts_page"
                phx-target={@target}
                phx-value-page={@hosts_data.page - 1}
                disabled={@hosts_data.page <= 1}
                class={[
                  "relative inline-flex items-center px-2 py-2 rounded-l-md text-sm font-medium",
                  if @hosts_data.page <= 1 do
                    "bg-gray-200 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500"
                  else
                    "bg-white text-gray-500 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-400 dark:border-gray-600 dark:hover:bg-gray-700"
                  end
                ]}
              >
                <span class="sr-only">Previous</span>
                <svg class="h-5 w-5" fill="currentColor" viewBox="0 0 20 20">
                  <path
                    fill-rule="evenodd"
                    d="M12.707 5.293a1 1 0 010 1.414L9.414 10l3.293 3.293a1 1 0 01-1.414 1.414l-4-4a1 1 0 010-1.414l4-4a1 1 0 011.414 0z"
                    clip-rule="evenodd"
                  />
                </svg>
              </button>
              <%!-- Page numbers --%>
              <%= for page_num <- pagination_range(@hosts_data.page, @hosts_data.total_pages) do %>
                <button
                  phx-click="change_hosts_page"
                  phx-target={@target}
                  phx-value-page={page_num}
                  class={[
                    "relative inline-flex items-center px-4 py-2 text-sm font-medium",
                    if page_num == @hosts_data.page do
                      "z-10 bg-blue-600 text-white border-blue-600"
                    else
                      "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
                    end
                  ]}
                >
                  {page_num}
                </button>
              <% end %>

              <button
                phx-click="change_hosts_page"
                phx-target={@target}
                phx-value-page={@hosts_data.page + 1}
                disabled={@hosts_data.page * @hosts_data.per_page >= @hosts_data.total_count}
                class={[
                  "relative inline-flex items-center px-2 py-2 rounded-r-md text-sm font-medium",
                  if @hosts_data.page * @hosts_data.per_page >= @hosts_data.total_count do
                    "bg-gray-200 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500"
                  else
                    "bg-white text-gray-500 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-400 dark:border-gray-600 dark:hover:bg-gray-700"
                  end
                ]}
              >
                <span class="sr-only">Next</span>
                <svg class="h-5 w-5" fill="currentColor" viewBox="0 0 20 20">
                  <path
                    fill-rule="evenodd"
                    d="M7.293 14.707a1 1 0 010-1.414L10.586 10 7.293 6.707a1 1 0 011.414-1.414l4 4a1 1 0 010 1.414l-4 4a1 1 0 01-1.414 0z"
                    clip-rule="evenodd"
                  />
                </svg>
              </button>
            </nav>
          </div>
        </div>
        <div class="flex flex-1 justify-between sm:hidden">
          <button
            phx-click="change_hosts_page"
            phx-target={@target}
            phx-value-page={@hosts_data.page - 1}
            disabled={@hosts_data.page <= 1}
            class={[
              "relative inline-flex items-center px-4 py-2 text-sm font-medium rounded-md",
              if @hosts_data.page <= 1 do
                "bg-gray-200 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500"
              else
                "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
              end
            ]}
          >
            Previous
          </button>
          <button
            phx-click="change_hosts_page"
            phx-target={@target}
            phx-value-page={@hosts_data.page + 1}
            disabled={@hosts_data.page * @hosts_data.per_page >= @hosts_data.total_count}
            class={[
              "ml-3 relative inline-flex items-center px-4 py-2 text-sm font-medium rounded-md",
              if @hosts_data.page * @hosts_data.per_page >= @hosts_data.total_count do
                "bg-gray-200 text-gray-400 cursor-not-allowed dark:bg-gray-700 dark:text-gray-500"
              else
                "bg-white text-gray-700 hover:bg-gray-50 border border-gray-300 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-700"
              end
            ]}
          >
            Next
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp sort_indicator(assigns) do
    ~H"""
    <span :if={@current_sort == String.to_atom(@field)} class="ml-1">
      <%= if @sort_order == :asc do %>
        <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M5 15l7-7 7 7" />
        </svg>
      <% else %>
        <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
        </svg>
      <% end %>
    </span>
    """
  end

  # Helper functions

  defp format_timestamp(nil, _timezone), do: "Never"

  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end

  defp type_badge_class(:https_passthrough),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100"

  defp type_badge_class(:https_fallback),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-100"

  defp type_badge_class(:http_passthrough),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-100"

  defp type_badge_class(_),
    do:
      "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-100"

  defp format_type(:https_passthrough), do: "HTTPS"
  defp format_type(:https_fallback), do: "Fallback"
  defp format_type(:http_passthrough), do: "HTTP"
  defp format_type(type), do: to_string(type)

  defp nil_or_empty?(nil), do: true
  defp nil_or_empty?(""), do: true
  defp nil_or_empty?(_), do: false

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

  defp format_count(0), do: "-"
  defp format_count(nil), do: "-"
  defp format_count(num), do: format_number(num)

  defp format_number(num) when is_integer(num) and num >= 1_000_000 do
    "#{Float.round(num / 1_000_000, 1)}M"
  end

  defp format_number(num) when is_integer(num) and num >= 1_000 do
    "#{Float.round(num / 1_000, 1)}K"
  end

  defp format_number(num) when is_integer(num), do: Integer.to_string(num)
  defp format_number(_), do: "0"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824 do
    "#{Float.round(bytes / 1_073_741_824, 2)} GB"
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 2)} MB"
  end

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1024 do
    "#{Float.round(bytes / 1024, 2)} KB"
  end

  defp format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp format_bytes(_), do: "0 B"

  defp fallback_rate_class(rate) when rate >= 10.0,
    do: "text-sm font-medium text-red-600 dark:text-red-400"

  defp fallback_rate_class(rate) when rate >= 5.0,
    do: "text-sm font-medium text-amber-600 dark:text-amber-400"

  defp fallback_rate_class(_), do: "text-sm font-medium text-yellow-600 dark:text-yellow-400"

  defp pagination_range(current_page, total_pages) do
    # Show up to 7 page buttons
    max_buttons = 7
    half = div(max_buttons, 2)

    cond do
      total_pages <= max_buttons ->
        1..total_pages |> Enum.to_list()

      current_page <= half ->
        1..min(max_buttons, total_pages) |> Enum.to_list()

      current_page >= total_pages - half ->
        max(1, total_pages - max_buttons + 1)..total_pages |> Enum.to_list()

      true ->
        (current_page - half)..(current_page + half) |> Enum.to_list()
    end
  end
end
