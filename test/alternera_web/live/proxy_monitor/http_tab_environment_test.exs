defmodule AlterneraWeb.ProxyMonitor.HttpTabEnvironmentTest do
  @moduledoc """
  The monitor HTTP tab's Environment filter and the Environment line of an
  expanded exchange.

  `http_exchanges.environment_id` is the environment the request ran in
  (`Proxy.RequestEnvironment`). The filter offers Any, None and each of the
  tenant's environments; it narrows loaded rows and live rows and survives
  in the URL, like `upstream`. Running requests in an environment is
  licensed, but for the tenant's built-in Saved one: without the licence
  the filter offers Saved alone, and a row still names the environment it
  ran in.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Licensing
  alias Alternera.Testing.Environment

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Environment User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    staging = create_environment(tenant, "Staging", "#F59E0B")
    production = create_environment(tenant, "Production", "#EF4444")

    rows = %{
      staging:
        create_http_exchange(tenant, %{
          url: "https://env.example.test/staging",
          environment_id: staging.id
        }),
      production:
        create_http_exchange(tenant, %{
          url: "https://env.example.test/production",
          environment_id: production.id
        }),
      none: create_http_exchange(tenant, %{url: "https://env.example.test/none"})
    }

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     rows: rows,
     staging: staging,
     production: production}
  end

  defp license_environments(on?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :environments, on?))
  end

  defp create_environment(tenant, name, color) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name, color: color})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp shown(view, rows),
    do: rows |> Enum.filter(fn {_name, r} -> has_element?(view, row(r.id)) end) |> names()

  defp names(rows), do: rows |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  defp change(view, filters) do
    view |> form("#filter-form", %{"filters" => filters}) |> render_change()
  end

  defp mount(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  # What the recorder broadcasts for a completed exchange, as in
  # http_tab_upstream_test.exs.
  defp broadcast_exchange(view, url, overrides) do
    exchange =
      Map.merge(
        %{
          id: Uniq.UUID.uuid7(),
          method: "GET",
          url: url,
          status_code: 200,
          response_time_us: 1000,
          upstream_protocol: "HTTP/1.1",
          client_protocol: "HTTP/1.1",
          request_headers: %{},
          response_headers: %{},
          query_params: %{},
          request_body_preview: nil,
          response_body_preview: nil,
          request_body_size: 0,
          response_body_size: 20,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now(),
          direction: :forward,
          pipelines_applied: false,
          applied_pipeline_ids: []
        },
        overrides
      )

    send(
      view.pid,
      {:stream_batch, :http_exchanges,
       %{messages: [{:new_exchange, exchange}], count: 1, dropped: 0}}
    )

    render(view)
    exchange
  end

  describe "licensed" do
    setup do
      license_environments(true)
      :ok
    end

    test "the filter offers Any, None and the environments in their order", %{
      conn: conn,
      staging: staging,
      production: production
    } do
      view = mount(conn, "/monitor")

      assert has_element?(view, "#filter-form #environment-filter option[value='']", "Any")
      assert has_element?(view, "#environment-filter option[value='none']", "None")
      assert has_element?(view, "#environment-filter option[value='#{staging.id}']", "Staging")

      html = view |> element("#environment-filter") |> render()
      {staging_at, _} = :binary.match(html, staging.id)
      {production_at, _} = :binary.match(html, production.id)
      assert staging_at < production_at
    end

    test "each value narrows the loaded rows", %{
      conn: conn,
      rows: rows,
      staging: staging,
      production: production
    } do
      view = mount(conn, "/monitor")
      assert shown(view, rows) == names(rows)

      for {value, expected} <- [
            {staging.id, [:staging]},
            {production.id, [:production]},
            {"none", [:none]},
            {"", [:none, :production, :staging]}
          ] do
        change(view, %{"environment" => value})
        assert shown(view, rows) == expected, "environment=#{value}"
      end
    end

    test "round-trips through the URL", %{conn: conn, rows: rows, staging: staging} do
      view = mount(conn, "/monitor?environment=#{staging.id}")

      assert has_element?(view, "#environment-filter option[value='#{staging.id}'][selected]")
      assert shown(view, rows) == [:staging]

      change(view, %{"environment" => "none"})
      assert assert_patch(view) =~ "environment=none"
    end

    test "narrows live exchanges too", %{conn: conn, staging: staging, production: production} do
      view = mount(conn, "/monitor?environment=#{staging.id}")

      in_staging =
        broadcast_exchange(view, "https://live.example.test/staging", %{
          environment_id: staging.id
        })

      in_production =
        broadcast_exchange(view, "https://live.example.test/production", %{
          environment_id: production.id
        })

      in_none = broadcast_exchange(view, "https://live.example.test/none", %{})

      assert has_element?(view, row(in_staging.id))
      refute has_element?(view, row(in_production.id))
      refute has_element?(view, row(in_none.id))
    end

    test "None admits a live exchange that ran in no environment", %{
      conn: conn,
      staging: staging
    } do
      view = mount(conn, "/monitor?environment=none")

      in_none = broadcast_exchange(view, "https://live.example.test/none", %{environment_id: nil})

      in_staging =
        broadcast_exchange(view, "https://live.example.test/staging", %{
          environment_id: staging.id
        })

      assert has_element?(view, row(in_none.id))
      refute has_element?(view, row(in_staging.id))
    end

    test "an expanded exchange names its environment", %{conn: conn, rows: rows} do
      view = mount(conn, "/monitor")

      view
      |> element("#http-tab [data-row-id='#{rows.staging.id}'] .main-row-content")
      |> render_click()

      assert has_element?(view, "[id$='req-environment-#{rows.staging.id}']", "Staging")

      view
      |> element("#http-tab [data-row-id='#{rows.none.id}'] .main-row-content")
      |> render_click()

      refute has_element?(view, "[id$='req-environment-#{rows.none.id}']")
    end
  end

  describe "unlicensed" do
    setup do
      license_environments(false)
      :ok
    end

    test "the filter offers Saved alone, and a row names where it ran", %{
      conn: conn,
      tenant: tenant,
      rows: rows,
      staging: staging
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      view = mount(conn, "/monitor")

      assert has_element?(view, "#environment-filter option[value='#{saved.id}']", "Saved")
      refute has_element?(view, "#environment-filter option[value='#{staging.id}']")
      assert shown(view, rows) == names(rows)

      view
      |> element("#http-tab [data-row-id='#{rows.staging.id}'] .main-row-content")
      |> render_click()

      assert has_element?(view, "[id$='req-environment-#{rows.staging.id}']", "Staging")
    end
  end
end
