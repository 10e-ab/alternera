defmodule AlterneraWeb.ProxyMonitor.ConnectionsTabKeyExchangeTest do
  @moduledoc """
  What the Connections tab shows of a connection's key exchange: a pill in
  words in the row's Key Exchange column (sky Post-quantum, orange Classical),
  the group and the client's offer in the expanded row, and the share of TLS connections that
  were post-quantum in the statistics. Which rows a Key exchange filter keeps
  is the filter oracle's job (`ConnectionsTabFilterOracleTest`).
  """

  use AlterneraWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Alternera.ListFixtures
  import Alternera.TestHelpers

  @tab "/monitor?monitor_tab=connections"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    pq =
      create_inbound_connection(tenant, %{
        target_host: "pq.example.test",
        tls_version: "TLS 1.3",
        key_exchange: "X25519MLKEM768"
      })

    classical =
      create_inbound_connection(tenant, %{
        target_host: "classical.example.test",
        tls_version: "TLS 1.3",
        key_exchange: "x25519"
      })

    old =
      create_inbound_connection(tenant, %{
        target_host: "old.example.test",
        tls_version: "TLS 1.2",
        key_exchange: "secp256r1"
      })

    unknown =
      create_inbound_connection(tenant, %{
        target_host: "unknown.example.test",
        tls_version: "TLS 1.3"
      })

    create_inbound_connection(tenant, %{
      target_host: "plain.example.test",
      connection_type: "http"
    })

    # The recorder sets it from the hello; the create action does not take it.
    {1, _} =
      from(c in "inbound_connections", where: c.id == type(^pq.id, :binary_id))
      |> Alternera.Repo.update_all(set: [client_offered_post_quantum: true])

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     pq: pq,
     classical: classical,
     old: old,
     unknown: unknown}
  end

  defp open_tab(conn) do
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)
    view
  end

  test "each row says how its key exchange stands, in words", %{conn: conn} = ctx do
    view = open_tab(conn)

    assert view |> element("#connections-#{ctx.pq.id}") |> render() =~
             ~r/alternera-pill-sky[^>]*>\s*Post-quantum\s*</

    assert view |> element("#connections-#{ctx.classical.id}") |> render() =~
             ~r/alternera-pill-orange[^>]*>\s*Classical\s*</

    assert view |> element("#connections-#{ctx.old.id}") |> render() =~
             ~r/alternera-pill-orange[^>]*>\s*Classical\s*</

    unknown = view |> element("#connections-#{ctx.unknown.id}") |> render()
    refute unknown =~ "Post-quantum"
    refute unknown =~ "Classical"
  end

  test "a row the policy marked says Would refuse, and only that row", %{conn: conn} = ctx do
    marked =
      create_inbound_connection(ctx.tenant, %{
        target_host: "marked.example.test",
        tls_version: "TLS 1.3",
        key_exchange: "x25519",
        key_exchange_would_refuse: true
      })

    view = open_tab(conn)

    assert view |> element("#connections-#{marked.id}") |> render() =~
             ~r/alternera-pill-amber[^>]*>\s*Would refuse\s*</

    refute view |> element("#connections-#{ctx.classical.id}") |> render() =~ "Would refuse"
  end

  test "the Classical filter keeps every row whose pill reads Classical", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, @tab <> "&key_exchange=classical")
    render_async(view, 5_000)

    assert has_element?(view, "#connections-#{ctx.classical.id}")
    assert has_element?(view, "#connections-#{ctx.old.id}")
    refute has_element?(view, "#connections-#{ctx.pq.id}")
    refute has_element?(view, "#connections-#{ctx.unknown.id}")

    {:ok, view, _html} = live(conn, @tab <> "&key_exchange=tls12")
    render_async(view, 5_000)

    assert has_element?(view, "#connections-#{ctx.old.id}")
    refute has_element?(view, "#connections-#{ctx.classical.id}")
  end

  test "the statistics count post-quantum TLS connections whose group is known", %{conn: conn} do
    view = open_tab(conn)

    # 1 of 3: the TLS 1.3 row with no recorded group and the plain one are out.
    tile = view |> element("#conn-stat-post-quantum") |> render()
    assert tile =~ "33%"
    assert tile =~ "of 3 TLS connections"
  end

  test "the expanded row names the group and what the client offered", %{conn: conn} = ctx do
    view = open_tab(conn)

    pq =
      view
      |> with_target("#connections-tab")
      |> render_click("toggle_expand", %{"id" => ctx.pq.id})

    assert pq =~ "X25519MLKEM768"
    assert pq =~ "Client Offered"

    classical =
      view
      |> with_target("#connections-tab")
      |> render_click("toggle_expand", %{"id" => ctx.classical.id})

    assert classical =~ "x25519"
  end

  test "an outbound row's details name the groups the proxy offered", %{conn: conn} = ctx do
    offered =
      create_outbound_connection(ctx.tenant, %{
        host: "bank.example.test",
        tls_version: "TLSv1.3",
        key_exchange: "X25519MLKEM768",
        key_exchange_offered: ["X25519MLKEM768", "SecP256r1MLKEM768"]
      })

    older =
      create_outbound_connection(ctx.tenant, %{host: "old.example.test", tls_version: "TLSv1.3"})

    view = open_tab(conn)

    view
    |> with_target("#connections-tab")
    |> render_click("switch_subtab", %{"subtab" => "outbound"})

    # A row recorded before the field was says nothing rather than guess.
    refute view
           |> with_target("#connections-tab")
           |> render_click("toggle_expand", %{"id" => older.id}) =~ "Proxy Offered"

    html =
      view
      |> with_target("#connections-tab")
      |> render_click("toggle_expand", %{"id" => offered.id})

    assert html =~ "Proxy Offered"
    assert html =~ "X25519MLKEM768, SecP256r1MLKEM768"
  end
end
