defmodule AlterneraWeb.Components.PassthroughHostsTable do
  @moduledoc """
  Component for displaying a paginated table of passthrough hosts.
  Shows all hosts with passthrough traffic, sortable and searchable.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers,
    only: [format_bytes: 1, format_number: 1]

  attr :host, :string, required: true
  attr :recording_mode, :atom, default: :record_all
  attr :id_prefix, :string, default: "passthrough"
  attr :target, :any, default: nil

  defp passthrough_actions_dropdown(assigns) do
    ~H"""
    <.actions_menu
      id={"passthrough_actions_dropdown_#{@id_prefix}"}
      palette_scope={@host}
      fixed
    >
      <%!-- Actions for record_selected mode: add to recorded_hosts --%>
      <:group :if={@recording_mode == :record_selected}>
        <button
          type="button"
          phx-click="record_passthrough_host"
          phx-value-host={@host}
          phx-target={@target}
          class="alternera-menu-item"
          title="Add exact host to recorded list"
        >
          <.icon name="hero-check-circle" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
          <span>Record Host</span>
        </button>

        <button
          type="button"
          phx-click="record_passthrough_domain"
          phx-value-host={@host}
          phx-target={@target}
          class="alternera-menu-item"
          title="Add the domain and every host below it to recorded list (domain and *.domain)"
        >
          <.icon name="hero-globe-alt" class="w-4 h-4 mr-2 text-indigo-600 dark:text-indigo-400" />
          <span>Record Domain</span>
        </button>
      </:group>
      <%!-- Actions for record_all mode: remove from ignored_hosts (the
              Passthrough Hosts setting). One item: it removes every entry
              the host falls under (the exact host, a *.domain above it),
              which is all it takes to record this row's host. --%>
      <:group :if={@recording_mode == :record_all}>
        <button
          type="button"
          phx-click="stop_ignoring_host"
          phx-value-host={@host}
          phx-target={@target}
          class="alternera-menu-item"
          title="Remove the Passthrough Hosts entries matching this host to start recording it"
        >
          <.icon name="hero-eye" class="w-4 h-4 mr-2 text-green-600 dark:text-green-400" />
          <span>Record Host</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  attr :hosts_data, :map, required: true
  attr :loading, :boolean, default: false
  attr :left_out, :boolean, default: false, doc: "The database is away"
  attr :streams, :map, required: true
  attr :passthrough_hosts_stream, :any, default: nil
  attr :time_range, :any, default: 60
  attr :time_anchor, :any, default: nil, doc: "An earlier window the range's ‹ › stepped to"
  attr :date_from, :string, default: nil
  attr :date_to, :string, default: nil
  attr :range_limit, :integer, default: nil
  attr :paused, :boolean, default: false
  attr :pending_updates, :integer, default: 0
  attr :new_hosts_count, :integer, default: 0
  attr :recording_mode, :atom, default: :record_all
  attr :timezone, :string, default: "UTC"
  attr :filter_errors, :map, default: %{}
  attr :target, :any, default: nil

  slot :help, doc: "The help link in the filter card's row"

  def passthrough_hosts_table(assigns) do
    ~H"""
    <% counted? = @hosts_data != nil and @hosts_data.total_count > 0 %>
    <.alternera_filter_panel
      id="passthrough-hosts-filter-form"
      active_filter_count={active_filter_count(@hosts_data)}
      displayed_count={
        cond do
          counted? -> min(@hosts_data.page * @hosts_data.per_page, @hosts_data.total_count)
          @left_out -> nil
          true -> 0
        end
      }
      total_count={if counted?, do: @hosts_data.total_count}
      item_type="hosts"
      filter_description="Filter passthrough hosts"
      clear_event="clear_passthrough_filters"
      filter_event="filter_hosts"
      target={@target}
      paused={@paused}
      pause_event="toggle_pause"
      pending_updates={@pending_updates}
      refresh_event="refresh"
      loading={@loading}
      filter_errors={@filter_errors}
    >
      <.alternera_filter_text_input
        label="Host"
        name="host_filter"
        value={Map.get(@hosts_data || %{}, :host_filter, "")}
        placeholder="google|api"
        id="host-filter"
        phx-debounce="300"
      />
      <.alternera_filter_select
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
      <.alternera_filter_select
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
      <.range_select
        id="time-range"
        name="time_range"
        range={@time_range}
        anchor={@time_anchor}
        date_from={@date_from}
        date_to={@date_to}
        timezone={@timezone}
        limit={@range_limit}
        phx-change="change_time_range"
        phx-target={@target}
      />
      <.alternera_filter_text_input
        :if={@time_range == :custom or @time_range == "custom"}
        label="From"
        name="date_from"
        type="datetime-local"
        value={@date_from}
        id="passthrough-date-from"
        error={Map.get(@filter_errors, :date_from)}
        phx-change="change_passthrough_date_range"
        phx-target={@target}
      />
      <.alternera_filter_text_input
        :if={@time_range == :custom or @time_range == "custom"}
        label="To"
        name="date_to"
        type="datetime-local"
        value={@date_to}
        id="passthrough-date-to"
        error={Map.get(@filter_errors, :date_to)}
        phx-change="change_passthrough_date_range"
        phx-target={@target}
      />
      <:help>{render_slot(@help)}</:help>
    </.alternera_filter_panel>

    <%!-- Loading state --%>
    <div
      :if={@loading && (@passthrough_hosts_stream == nil || @passthrough_hosts_stream == [])}
      class="alternera-card px-6 py-12 text-center"
    >
      <div class="flex justify-center">
        <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-500"></div>
      </div>
      <p class="mt-2 text-sm text-gray-500 dark:text-gray-300">Loading hosts...</p>
    </div>

    <%!-- Table with Pagination --%>
    <div :if={!@loading || @passthrough_hosts_stream != nil}>
      <.alternera_simple_table
        id="passthrough-hosts-table"
        rows={@passthrough_hosts_stream || []}
        empty_message={
          if @left_out, do: "The hosts wait for the database.", else: "No passthrough hosts found"
        }
        timezone={@timezone}
        sort_field={@hosts_data[:sort_by]}
        sort_direction={@hosts_data[:sort_order]}
        sort_event="sort_hosts"
        sort_target={@target}
      >
        <:col
          :let={host}
          label="Last Accessed"
          class="hidden sm:block w-60"
          field={:last_accessed}
          sortable={true}
        >
          {format_datetime(host.last_seen, @timezone)}
        </:col>
        <:col :let={host} label="Host" field={:name} sortable={true}>
          <div class="font-medium truncate" data-title-from-text>
            {host.host}
          </div>
        </:col>
        <:col :let={host} label="Type" class="w-[9.5rem]">
          <div class="flex gap-1 items-center min-h-[20px]">
            <%= for type <- host.types |> Enum.reject(&nil_or_empty?/1) |> Enum.sort_by(&type_order/1) do %>
              <span key={type} class={type_badge_class(type)}>
                {format_type(type)}
              </span>
            <% end %>
          </div>
        </:col>
        <:col
          :let={host}
          label="Connections"
          class="hidden md:block w-36"
          field={:connection_count}
          sortable={true}
        >
          {format_count(Map.get(host, :connection_count, 0))}
        </:col>
        <:col :let={host} label="Requests" class="hidden md:block w-28">
          {format_count(Map.get(host, :request_count, 0))}
        </:col>
        <:col :let={host} label="Traffic" class="hidden lg:block w-60 whitespace-nowrap">
          ↑ {format_bytes(host.bytes_sent)} ↓ {format_bytes(host.bytes_received)}
        </:col>
        <:col :let={host} label="Fallbacks" class="hidden lg:block w-28">
          <div
            :if={host.fallback_rate && host.fallback_rate > 0}
            class={fallback_rate_class(host.fallback_rate)}
          >
            {Float.round(host.fallback_rate, 1)}%
          </div>
          <div
            :if={!host.fallback_rate || host.fallback_rate == 0}
            class="text-gray-600 dark:text-gray-300"
          >
            -
          </div>
        </:col>
        <:col :let={host} label="Actions" class="w-28">
          <.passthrough_actions_dropdown
            host={host.host}
            recording_mode={@recording_mode}
            id_prefix={"passthrough_#{host.host |> String.replace(".", "_")}"}
            target={@target}
          />
        </:col>
      </.alternera_simple_table>

      <%!-- New hosts arrive at the top of page 1 only. --%>
      <.callout
        :if={@hosts_data && @hosts_data.page != 1 && @new_hosts_count > 0}
        kind={:info}
        class="mx-4 mt-4"
      >
        <:title>
          {@new_hosts_count} new {if @new_hosts_count == 1, do: "host", else: "hosts"}
        </:title>
        <div class="flex flex-wrap items-center justify-between gap-2">
          <span>New hosts are only shown on page 1</span>
          <.alternera_button
            variant="outline"
            size="sm"
            phx-click="change_hosts_page"
            phx-target={@target}
            phx-value-page="1"
          >
            Go to Page 1
          </.alternera_button>
        </div>
      </.callout>

      <.alternera_pagination
        :if={@hosts_data}
        id="passthrough-hosts-pagination"
        current_page={@hosts_data.page}
        total_pages={@hosts_data.total_pages}
        total_count={@hosts_data.total_count}
        per_page={@hosts_data.per_page}
        page_event="change_hosts_page"
        target={@target}
      />
    </div>
    """
  end

  # Helper functions

  defp active_filter_count(hosts_data) do
    Enum.count([:host_filter, :protocol_filter, :reason_filter], fn key ->
      Map.get(hosts_data || %{}, key, "") != ""
    end)
  end

  defp type_badge_class(:https_passthrough),
    do: "alternera-pill alternera-pill-green"

  defp type_badge_class(:https_fallback),
    do: "alternera-pill alternera-pill-yellow"

  defp type_badge_class(:http_passthrough),
    do: "alternera-pill alternera-pill-blue"

  defp type_badge_class(_),
    do: "alternera-pill alternera-pill-gray"

  defp format_type(:https_passthrough), do: "HTTPS"
  defp format_type(:https_fallback), do: "Fallback"
  defp format_type(:http_passthrough), do: "HTTP"
  defp format_type(type), do: to_string(type)

  # Deterministic badge order so every row reads the same way (the accumulated
  # `host.types` list is otherwise unsorted — see the collector's merge paths).
  defp type_order(:https_passthrough), do: 0
  defp type_order(:http_passthrough), do: 1
  defp type_order(:https_fallback), do: 2
  defp type_order(_), do: 3

  defp format_datetime(nil, _timezone), do: "-"

  defp format_datetime(datetime, timezone) do
    dt =
      case DateTime.shift_zone(datetime, timezone) do
        {:ok, local_time} -> local_time
        {:error, _} -> datetime
      end

    base = Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")

    case dt.microsecond do
      {_, 0} -> base
      {us, _} -> "#{base}.#{String.pad_leading(to_string(us), 6, "0")}"
    end
  end

  defp nil_or_empty?(nil), do: true
  defp nil_or_empty?(""), do: true
  defp nil_or_empty?(_), do: false

  defp format_count(0), do: "-"
  defp format_count(nil), do: "-"
  defp format_count(num), do: format_number(num)

  defp fallback_rate_class(rate) when rate >= 10.0,
    do: "text-sm font-medium text-red-600 dark:text-red-400"

  defp fallback_rate_class(rate) when rate >= 5.0,
    do: "text-sm font-medium text-amber-600 dark:text-amber-400"

  defp fallback_rate_class(_), do: "text-sm font-medium text-yellow-600 dark:text-yellow-400"
end
