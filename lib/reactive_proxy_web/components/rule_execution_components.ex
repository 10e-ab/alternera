defmodule ReactiveProxyWeb.Components.RuleExecutionComponents do
  @moduledoc """
  Components for displaying routing rule executions.
  Used by the Applied Rules tab in the Proxy Monitor.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  use ReactiveProxyWeb.Components.MishkaComponents
  import ReactiveProxyWeb.ReactiveButton
  import ReactiveProxyWeb.Components.ReactiveDetailsView
  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  import ReactiveProxyWeb.Components.HttpExchangeComponents, only: [method_badge: 1]
  import ReactiveProxyWeb.CoreComponents, only: [format_integer: 1]

  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers

  # Helper to check if an Ash relationship is loaded
  defp loaded?(%Ash.NotLoaded{}), do: false
  defp loaded?(nil), do: false
  defp loaded?(_), do: true

  @doc """
  Renders a table of routing rule executions with filters and pagination.
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :tenant_id, :string, default: nil
  attr :time_range, :any, default: 5
  attr :date_from, :string, default: ""
  attr :date_to, :string, default: ""
  attr :page, :integer, default: 1
  attr :per_page, :integer, default: 20
  attr :has_next_page, :boolean, default: false
  attr :new_rules_count, :integer, default: 0
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :rules_filters, :map, default: %{}
  attr :filter_form, :any, default: %{}
  attr :rules_active_filter_count, :integer, default: 0
  attr :return_to, :string, default: nil
  attr :filters_collapsed, :boolean, default: false
  attr :filter_errors, :map, default: %{}
  attr :target, :any, default: nil
  attr :loading, :boolean, default: false
  attr :scan_capped_from, :any, default: nil
  attr :scan_cap_limit, :any, default: nil

  def applied_rules_table(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Filter Panel --%>
      <div class={[
        "bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg transition-all",
        if(@filters_collapsed, do: "px-3 py-1.5", else: "p-4")
      ]}>
        <%!-- Collapsed State --%>
        <div :if={@filters_collapsed} class="flex items-center gap-2">
          <button
            type="button"
            phx-click="toggle_filters"
            phx-target={@target}
            data-palette-section="Actions"
            class="flex items-center gap-1.5 flex-1 min-w-0 text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
            aria-label="Expand filters"
          >
            <div class="flex-shrink-0 p-0.5 text-gray-500 dark:text-gray-400">
              <.icon name="hero-chevron-right" class="w-4 h-4" />
            </div>
            <h3 class="flex-1 text-sm font-semibold text-gray-900 dark:text-white">
              Filters
            </h3>
            <span
              :if={@rules_active_filter_count > 0}
              class="px-2 py-0.5 text-xs bg-blue-600 text-white rounded-full"
            >
              {@rules_active_filter_count}
            </span>
            <span class="text-sm text-gray-500 dark:text-gray-400">
              <%= if @loading do %>
                Loading...
              <% else %>
                Rule executions
              <% end %>
            </span>
          </button>
          <button
            type="button"
            phx-click="clear_rules_filters"
            phx-target={@target}
            disabled={@rules_active_filter_count == 0}
            class={[
              "p-1.5 rounded transition-colors",
              if(@rules_active_filter_count > 0,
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
            disabled={map_size(@filter_errors) > 0}
            title={
              if(map_size(@filter_errors) > 0, do: "Fix validation errors first", else: "Refresh")
            }
            class={[
              "p-1.5 rounded transition-colors",
              if(map_size(@filter_errors) > 0,
                do: "text-gray-300 dark:text-gray-600 cursor-not-allowed",
                else:
                  "text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 hover:bg-blue-100 dark:hover:bg-blue-900/30"
              )
            ]}
          >
            <.icon name="hero-arrow-path" class={["w-4 h-4", @loading && "animate-spin"]} />
          </button>
        </div>

        <%!-- Expanded State --%>
        <button
          :if={!@filters_collapsed}
          type="button"
          phx-click="toggle_filters"
          phx-target={@target}
          data-palette-section="Actions"
          class="flex items-center gap-1.5 mb-4 w-full text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700 rounded transition-colors p-1 -m-1"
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
          phx-debounce="300"
          phx-target={@target}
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
                placeholder="rule1|rule2"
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
                placeholder="google|api"
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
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
                placeholder="/api|/users"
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

            <%!-- Time Range --%>
            <div>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Time Range
              </label>
              <select
                name="time_range"
                phx-change="change_rules_time_range"
                phx-target={@target}
                class="w-full px-3 py-2 text-sm border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <%= for {label, value} <- FilterHelpers.time_range_options() do %>
                  <option
                    value={value}
                    selected={
                      cond do
                        value == "custom" -> @time_range == :custom or @time_range == "custom"
                        true -> to_string(@time_range) == value
                      end
                    }
                  >
                    {label}
                  </option>
                <% end %>
              </select>
            </div>
            <%!-- Custom Date Range Inputs --%>
            <div :if={@time_range == :custom or @time_range == "custom"}>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                From
              </label>
              <input
                type="datetime-local"
                name="rules_date_from"
                value={@date_from}
                phx-change="change_rules_date_range"
                phx-target={@target}
                class={[
                  "w-full px-3 py-2 text-sm border rounded-md focus:outline-none focus:ring-2 dark:bg-gray-700 dark:text-white",
                  if(Map.get(@filter_errors, :date_from),
                    do: "border-red-500 focus:ring-red-500 dark:border-red-500",
                    else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                  )
                ]}
              />
              <p
                :if={Map.get(@filter_errors, :date_from)}
                class="mt-1 text-xs text-red-600 dark:text-red-400"
              >
                {Map.get(@filter_errors, :date_from)}
              </p>
            </div>
            <div :if={@time_range == :custom or @time_range == "custom"}>
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                To
              </label>
              <input
                type="datetime-local"
                name="rules_date_to"
                value={@date_to}
                phx-change="change_rules_date_range"
                phx-target={@target}
                class={[
                  "w-full px-3 py-2 text-sm border rounded-md focus:outline-none focus:ring-2 dark:bg-gray-700 dark:text-white",
                  if(Map.get(@filter_errors, :date_to),
                    do: "border-red-500 focus:ring-red-500 dark:border-red-500",
                    else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                  )
                ]}
              />
              <p
                :if={Map.get(@filter_errors, :date_to)}
                class="mt-1 text-xs text-red-600 dark:text-red-400"
              >
                {Map.get(@filter_errors, :date_to)}
              </p>
            </div>
          </div>

          <%!-- Filter Actions --%>
          <div class="flex flex-wrap items-center justify-between gap-2 mt-4">
            <div class="text-sm text-gray-600 dark:text-gray-400">
              <%= if @loading do %>
                Loading...
              <% else %>
                Rule executions
              <% end %>
            </div>
            <div class="flex items-center gap-2">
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
                phx-target={@target}
                disabled={Map.get(assigns, :rules_active_filter_count, 0) == 0}
                aria-label="Clear Filters"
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
                phx-target={@target}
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
              <button
                type="button"
                phx-click="refresh"
                phx-target={@target}
                disabled={map_size(@filter_errors) > 0}
                title={
                  if(map_size(@filter_errors) > 0,
                    do: "Fix validation errors first",
                    else: "Refresh"
                  )
                }
                class={[
                  "px-3 py-2 rounded-md focus:outline-none focus:ring-2 whitespace-nowrap text-sm flex items-center phx-click-loading:opacity-75",
                  if(map_size(@filter_errors) > 0,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed",
                    else: "bg-blue-600 text-white hover:bg-blue-700 focus:ring-blue-500"
                  )
                ]}
              >
                <.icon
                  name="hero-arrow-path"
                  class={["w-4 h-4", @loading && "animate-spin"]}
                />
                <span class="hidden sm:inline ml-1">Refresh</span>
              </button>
            </div>
          </div>
        </.form>
      </div>

      <%!-- Scan cap indicator --%>
      <div
        :if={@scan_capped_from}
        class="mb-2 flex items-center gap-1.5 text-xs text-amber-600 dark:text-amber-400"
      >
        <.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 flex-shrink-0" />
        <span>
          Filtered search limited to most recent {format_integer(@scan_cap_limit)} rows
          (from {ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap.format_scan_cap_time(
            @scan_capped_from,
            @timezone
          )}).
          Use
          <.link
            navigate="/search"
            class="underline hover:text-amber-700 dark:hover:text-amber-300"
          >
            Search
          </.link>
          for full history.
        </span>
      </div>

      <%!-- Rules Table --%>
      <.reactive_expandable_table
        id="applied-rules-stream"
        rows={@stream}
        row_id={fn execution -> execution.id end}
        empty_message="No routing rule executions to display"
        timezone={@timezone}
        expanded_title="Rule Execution Details"
      >
        <:col label="Timestamp" class="hidden sm:block w-60" type="datetime" field={:inserted_at}>
        </:col>
        <:col :let={execution} label="Rule">
          <div class="truncate">
            <span class="font-medium" title={get_rule_name(execution)}>
              {get_rule_name(execution)}
            </span>
          </div>
        </:col>
        <:col :let={execution} label="Host" class="hidden lg:block w-48">
          <div class="truncate font-mono">
            {get_host_from_url(execution.original_url)}
          </div>
        </:col>
        <:col :let={execution} label="Method" class="hidden sm:block w-24">
          <.method_badge method={execution.method || "GET"} />
        </:col>
        <:col :let={execution} label="Path" class="hidden lg:block">
          <div class="truncate font-mono" title={get_path_from_url(execution.original_url)}>
            {get_path_from_url(execution.original_url)}
          </div>
        </:col>
        <:col :let={execution} label="Status" class="w-32">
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
        </:col>
        <:col :let={execution} label="Duration" class="hidden md:block w-32">
          <span :if={execution.execution_time_ms}>
            {Float.round(execution.execution_time_ms, 2)}ms
          </span>
          <span :if={!execution.execution_time_ms} class="text-gray-400">-</span>
        </:col>
        <:expanded :let={execution}>
          <.details_grid>
            <%!-- Left Column: URL Transformation --%>
            <.details_section title="URL Transformation">
              <.details_field
                label="Original URL"
                value={execution.original_url}
                id={"copy-original-url-#{execution.id}"}
                monospace
                break_all
                copy
              />

              <.details_field
                label="Transformed URL"
                id={"copy-transformed-url-#{execution.id}"}
                monospace
                break_all
                copy
                copy_value={execution.transformed_url}
              >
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
              </.details_field>

              <.details_collapsible
                :if={
                  execution.transformations_applied &&
                    map_size(execution.transformations_applied) > 0
                }
                title={"Transformations Applied (#{map_size(execution.transformations_applied)})"}
                id={"transformations-#{execution.id}"}
              >
                <div class="divide-y divide-gray-200 dark:divide-gray-700">
                  <%= for {type, details} <- execution.transformations_applied || %{} do %>
                    <div class="py-2 first:pt-0 last:pb-0">
                      {render_transformation(type, details)}
                    </div>
                  <% end %>
                </div>
              </.details_collapsible>
            </.details_section>

            <%!-- Right Column: Execution Info & Rule --%>
            <.details_section title="Execution Details">
              <.details_field label="Status">
                <span
                  :if={execution.conditions_matched}
                  class="inline-flex items-center text-sm text-green-700 dark:text-green-400"
                >
                  <.icon name="hero-check-circle" class="w-4 h-4 mr-1" /> Conditions Matched
                </span>
                <span
                  :if={!execution.conditions_matched}
                  class="inline-flex items-center text-sm text-red-700 dark:text-red-400"
                >
                  <.icon name="hero-x-circle" class="w-4 h-4 mr-1" /> No Match
                </span>
              </.details_field>

              <.details_field
                label="Execution Time"
                value={
                  if execution.execution_time_ms,
                    do: "#{Float.round(execution.execution_time_ms, 2)}ms",
                    else: "-"
                }
              />

              <.details_field
                :if={execution.exchange_id}
                label="Exchange ID"
                value={execution.exchange_id}
                id={"copy-exchange-id-#{execution.id}"}
                monospace
                copy
              />

              <.details_field
                :if={loaded?(execution.routing_rule)}
                label="Priority"
                value={to_string(execution.routing_rule.priority)}
              />

              <.details_field :if={loaded?(execution.routing_rule)} label="Rule Name">
                <.link
                  navigate={
                    build_edit_link("/routing-rules/#{execution.routing_rule.id}/edit", @return_to)
                  }
                  class="text-sm font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
                  data-no-expand
                >
                  {execution.routing_rule.name}
                </.link>
              </.details_field>

              <.details_field
                :if={loaded?(execution.routing_rule) && execution.routing_rule.description}
                label="Rule Description"
                value={execution.routing_rule.description}
              />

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
            </.details_section>
          </.details_grid>
        </:expanded>
      </.reactive_expandable_table>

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
          phx-target={@target}
          phx-value-page="1"
        >
          Go to Page 1
        </.reactive_button>
      </div>

      <%!-- Pagination Controls --%>
      <.reactive_pagination
        current_page={@page}
        has_next_page={@has_next_page}
        per_page={@per_page}
        page_event="rules_page_change"
        target={@target}
      />
    </div>
    """
  end

  # Helper functions

  defp get_rule_name(execution) do
    cond do
      loaded?(Map.get(execution, :routing_rule)) &&
        is_binary(execution.routing_rule.name) &&
          execution.routing_rule.name != "" ->
        execution.routing_rule.name

      is_binary(Map.get(execution, :routing_rule_id)) ->
        "Rule #{String.slice(execution.routing_rule_id, 0, 8)}..."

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
    Enum.map_join(details, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)
  end

  defp format_transformation_details(details), do: inspect(details)

  defp build_edit_link(base_path, nil), do: base_path

  defp build_edit_link(base_path, return_to) when is_binary(return_to) do
    "#{base_path}?return_to=#{URI.encode_www_form(return_to)}"
  end

  defp build_edit_link(base_path, _), do: base_path
end
