defmodule ReactiveProxyWeb.ProxyMonitor.MetricsTab do
  @moduledoc """
  LiveComponent for the Metrics tab in the Proxy Monitor.

  Displays pool metrics including:
  - HTTP/1.1 pools: pool count, active/idle connections
  - HTTP/2 pools: connection count, stream utilization
  - Per-tenant pool configuration
  """

  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Settings

  @refresh_interval 5_000
  @default_per_page 10

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:pool_stats, %{pool_count: 0, pools: []})
     |> assign(:pool_config, %{})
     |> assign(:tenant_pools, [])
     |> assign(:host_search, "")
     |> assign(:pools_page, 1)
     |> assign(:pools_per_page, @default_per_page)
     |> assign(:sort_field, :total_pools)
     |> assign(:sort_direction, :desc)
     |> assign(:last_refresh, System.system_time(:second))}
  end

  @impl true
  def update(%{refresh: true}, socket) do
    {:ok, load_pool_data(socket)}
  end

  @impl true
  def update(%{pool_stats_update: stats}, socket) do
    {:ok, assign(socket, :pool_stats, stats)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      |> maybe_initialize()

    {:ok, socket}
  end

  defp maybe_initialize(socket) do
    if socket.assigns.initialized do
      socket
    else
      socket
      |> assign(:initialized, true)
      |> load_pool_data()
      |> schedule_refresh()
    end
  end

  defp load_pool_data(socket) do
    tenant_id = socket.assigns.tenant_id

    # Get pool statistics
    pool_stats = MintPoolHttpClient.get_stats()

    # Get tenant pool configuration
    pool_config =
      if tenant_id do
        Settings.get_pool_config(tenant_id)
      else
        Settings.Defaults.pool_defaults()
      end

    # Filter pools for current tenant
    tenant_pools =
      pool_stats.pools
      |> Enum.filter(fn pool -> pool.tenant_id == tenant_id end)
      |> Enum.group_by(&{&1.host, &1.port})
      |> Enum.map(fn {{host, port}, pools} ->
        http1_pools = Enum.filter(pools, &(&1.protocol == :http1))
        http2_pools = Enum.filter(pools, &(&1.protocol == :http2))

        %{
          host: host,
          port: port,
          http1_count: length(http1_pools),
          http2_count: length(http2_pools),
          total_pools: length(pools)
        }
      end)
      |> Enum.sort_by(& &1.total_pools, :desc)

    socket
    |> assign(:pool_stats, pool_stats)
    |> assign(:pool_config, pool_config)
    |> assign(:tenant_pools, tenant_pools)
    |> assign(:last_refresh, System.system_time(:second))
  end

  defp schedule_refresh(socket) do
    if connected?(socket) do
      Process.send_after(self(), {:metrics_refresh, socket.assigns.id}, @refresh_interval)
    end

    socket
  end

  @impl true
  def handle_event("refresh_metrics", _params, socket) do
    {:noreply, load_pool_data(socket)}
  end

  def handle_event("toggle_stats", _params, socket) do
    send(self(), {:toggle_stats_collapsed})
    {:noreply, socket}
  end

  def handle_event("search_hosts", %{"host_search" => search}, socket) do
    {:noreply,
     socket
     |> assign(:host_search, search)
     |> assign(:pools_page, 1)}
  end

  def handle_event("change_pools_page", %{"page" => page}, socket) do
    {:noreply, assign(socket, :pools_page, String.to_integer(page))}
  end

  def handle_event("sort_pools", %{"field" => field, "direction" => direction}, socket) do
    {:noreply,
     socket
     |> assign(:sort_field, String.to_existing_atom(field))
     |> assign(:sort_direction, String.to_existing_atom(direction))}
  end

  # Helper functions for filtering and pagination

  def filtered_pools(tenant_pools, host_search) do
    if host_search == "" do
      tenant_pools
    else
      search_lower = String.downcase(host_search)

      Enum.filter(tenant_pools, fn pool ->
        String.contains?(String.downcase(pool.host), search_lower)
      end)
    end
  end

  def sorted_pools(pools, sort_field, sort_direction) do
    Enum.sort_by(pools, &Map.get(&1, sort_field), sort_direction)
  end

  def paginated_pools(pools, page, per_page) do
    pools
    |> Enum.drop((page - 1) * per_page)
    |> Enum.take(per_page)
  end

  def total_pages(total_count, per_page) do
    max(1, ceil(total_count / per_page))
  end
end
