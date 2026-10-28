defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabDirectionFilterTest do
  @moduledoc """
  Monitor UI traffic-direction filter (feature 026, FR-025).

  The monitor must show reverse (inbound) exchanges alongside forward
  (outbound) ones and let tenants narrow the list by direction via the
  `#direction-filter` select in `#filter-form`.

  The direction affordances are gated on the installation flag (gating
  layer 1): an installation whose reverse-proxy ingress never starts can
  only ever record outbound traffic, so the filter and the Dir column are
  hidden there. These tests therefore switch the flag on, except for the
  gating test at the bottom which asserts the hidden case.
  """

  # async: false — the installation flag is global application config.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @forward_url "https://forward.example.test/only-forward"
  @reverse_url "https://reverse.example.test/only-reverse"

  setup do
    put_reverse_proxy_enabled(true)
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Direction Filter User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    create_http_exchange(tenant, %{direction: :forward, url: @forward_url})
    create_http_exchange(tenant, %{direction: :reverse, url: @reverse_url})

    {:ok, tenant: tenant, user: user}
  end

  test "direction filter select is rendered inside the filter form", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    assert has_element?(view, "#filter-form #direction-filter")
    assert has_element?(view, "#direction-filter option[value='forward']")
    assert has_element?(view, "#direction-filter option[value='reverse']")
  end

  test "shows forward and reverse exchanges together by default", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    html = render(view)
    assert html =~ "only-forward"
    assert html =~ "only-reverse"
  end

  test "filtering by reverse narrows to inbound exchanges", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> form("#filter-form", %{"filters" => %{"direction" => "reverse"}})
    |> render_change()

    html = render(view)
    assert html =~ "only-reverse"
    refute html =~ "only-forward"
  end

  test "filtering by forward narrows to outbound exchanges", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> form("#filter-form", %{"filters" => %{"direction" => "forward"}})
    |> render_change()

    html = render(view)
    assert html =~ "only-forward"
    refute html =~ "only-reverse"
  end

  test "resetting the filter to all shows both directions again", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> form("#filter-form", %{"filters" => %{"direction" => "reverse"}})
    |> render_change()

    refute render(view) =~ "only-forward"

    view
    |> form("#filter-form", %{"filters" => %{"direction" => ""}})
    |> render_change()

    html = render(view)
    assert html =~ "only-forward"
    assert html =~ "only-reverse"
  end

  test "direction filter round-trips through URL params", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor?direction=reverse")
    render_async(view, 5_000)

    assert has_element?(view, "#direction-filter option[value='reverse'][selected]")

    html = render(view)
    assert html =~ "only-reverse"
    refute html =~ "only-forward"
  end

  describe "installation-flag gating" do
    test "hides the direction filter when the reverse proxy is off for this installation",
         %{conn: conn, user: user} do
      put_reverse_proxy_enabled(false)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      refute has_element?(view, "#direction-filter")
    end

    test "still lists exchanges of both directions when the filter is hidden",
         %{conn: conn, user: user} do
      put_reverse_proxy_enabled(false)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor")
      html = render_async(view, 5_000)

      # Gating hides the affordance, never the recorded data — an operator
      # who turns the flag off must not lose sight of traffic already
      # recorded while it was on.
      assert html =~ "only-forward"
      assert html =~ "only-reverse"
    end
  end

  # Flips the installation flag for one test, restoring the prior value.
  defp put_reverse_proxy_enabled(enabled?) do
    previous = Application.get_env(:alternera_proxy, :reverse_proxy, [])

    Application.put_env(
      :alternera_proxy,
      :reverse_proxy,
      Keyword.put(previous, :enabled, enabled?)
    )

    on_exit(fn -> Application.put_env(:alternera_proxy, :reverse_proxy, previous) end)
  end

  # One forward + one reverse exchange row for the same tenant, distinct URLs.
  defp create_http_exchange(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    }

    attrs = Map.merge(default_attrs, attrs)

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
