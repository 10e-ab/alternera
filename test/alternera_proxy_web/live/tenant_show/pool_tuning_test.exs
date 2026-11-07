defmodule AlterneraProxyWeb.TenantShow.PoolTuningTest do
  @moduledoc """
  The Connection pools section of the tenant page's Performance page: its
  fields, their defaults, what a save does to existing pools, and a save
  that leaves the disabled inbound stream limit alone.
  """
  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.Streaming.H1ConnectionPool
  alias AlterneraProxy.Settings

  setup %{conn: conn} do
    # Create a test tenant
    tenant = create_tenant()

    # Create a test user with admin access
    user =
      create_user(%{
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, user: user, tenant: tenant}
  end

  defp performance_page(conn, tenant),
    do: live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=performance")

  defp input(field), do: "#settings-card-pool-tuning input[name='form[#{field}]']"

  describe "pool_tuning section rendering" do
    test "the Performance page shows the pool tuning section", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      assert has_element?(view, "#settings-card-pool-tuning[data-section='pool_tuning']")
      assert has_element?(view, "#settings-card-pool-tuning", "Connection pools")
    end

    test "shows HTTP/1.1 settings group", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      for field <- ~w(streaming_h1_pool_size http1_pool_timeout_ms http1_idle_timeout_ms) do
        assert has_element?(view, input(field))
      end
    end

    test "shows HTTP/2 settings group", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      for field <- ~w(http2_max_connections_per_host http2_busy_threshold http2_idle_timeout_ms) do
        assert has_element?(view, input(field))
      end

      assert has_element?(
               view,
               "#settings-card-pool-tuning select#tenant-settings-http2-fallback-to-http1"
             )

      assert has_element?(view, "#settings-card-pool-tuning", "Fall back to HTTP/1.1")
    end

    test "shows read timeout setting", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      assert has_element?(view, input("read_timeout_ms"))
      assert has_element?(view, "#settings-card-pool-tuning", "Read timeout (ms)")
    end

    test "shows the request-body rate floor setting", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      assert has_element?(view, input("inbound_body_min_rate_bytes_per_sec"))
      assert has_element?(view, "#settings-card-pool-tuning", "Slowest request body")
    end
  end

  describe "default value display" do
    test "shows effective value from global defaults", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      defaults = Settings.Defaults.pool_defaults()

      assert has_element?(
               view,
               "#tenant-settings-http2-max-connections-per-host" <>
                 "[placeholder='#{defaults.http2_max_connections_per_host}']"
             )

      assert has_element?(
               view,
               "#tenant-settings-streaming-h1-pool-size[placeholder='#{H1ConnectionPool.default_size()}']"
             )
    end
  end

  describe "editing pool settings" do
    test "the pool tuning fields are editable in place", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      assert has_element?(view, "#tenant-settings-form " <> input("streaming_h1_pool_size"))
      refute has_element?(view, input("streaming_h1_pool_size") <> "[disabled]")
    end

    test "the retired legacy pool size is neither edited nor shown", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      html = render(view)
      refute html =~ "http1_pool_size"
      refute html =~ "Call Timeout"
      refute html =~ "Queue Timeout"
      refute html =~ "Retry Max Attempts"

      # And the column is no longer written by the pool action.
      assert {:error, _} =
               tenant
               |> Ash.Changeset.for_update(:update_pool_settings, %{http1_pool_size: 20})
               |> Ash.update(authorize?: false)
    end

    test "the section says what a save does to existing pools", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = performance_page(conn, tenant)

      html = render(view)
      assert html =~ "Saving recreates this tenant"
      assert html =~ "closed once idle"
    end
  end

  describe "stored pool values" do
    # The old read-only summary omitted two fields the form edits, so a value
    # saved there disappeared from view; the inputs now show what is stored.
    test "show the streaming pool size and upstream connect timeout", %{
      conn: conn,
      tenant: tenant
    } do
      tenant
      |> Ash.Changeset.for_update(:update_pool_settings, %{
        streaming_h1_pool_size: 7,
        upstream_connect_timeout_ms: 4321
      })
      |> Ash.update!(authorize?: false)

      {:ok, view, _html} = performance_page(conn, tenant)

      assert has_element?(view, input("streaming_h1_pool_size") <> "[value='7']")
      assert has_element?(view, input("upstream_connect_timeout_ms") <> "[value='4321']")
    end
  end

  describe "saving the section" do
    # The Inbound concurrent streams input is rendered disabled, so the
    # browser never submits it; casting the absent param used to reset the
    # stored value on every save.
    test "keeps the stored inbound max concurrent streams", %{conn: conn, tenant: tenant} do
      tenant
      |> Ash.Changeset.for_update(:update_pool_settings, %{
        inbound_http2_max_concurrent_streams: 64
      })
      |> Ash.update!(authorize?: false)

      {:ok, view, _html} = performance_page(conn, tenant)

      view
      |> form("#tenant-settings-form", %{"form" => %{"streaming_h1_pool_size" => "25"}})
      |> render_submit()

      reloaded = Ash.get!(Tenant, tenant.id, authorize?: false)
      assert reloaded.streaming_h1_pool_size == 25
      assert reloaded.inbound_http2_max_concurrent_streams == 64
    end
  end
end
