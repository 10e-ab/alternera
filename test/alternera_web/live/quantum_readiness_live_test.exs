defmodule AlterneraWeb.QuantumReadinessLiveTest do
  @moduledoc """
  The Quantum readiness view: its figures, a row per system or host, the
  filters, the export, and the link to it from Systems and People.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Accounts.Tenant
  alias Alternera.Landscape.Systems
  alias Alternera.Settings
  alias AlterneraWeb.QuantumReadinessLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, "/quantum-readiness")
    render_async(view)
    view
  end

  defp outbound(ctx, host, tls, key_exchange),
    do:
      create_outbound_connection(ctx.tenant, %{
        host: host,
        tls_version: tls,
        key_exchange: key_exchange
      })

  test "shows the figures and a row per system and per host not named yet", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    outbound(ctx, "api.erp.example", "TLSv1.3", "X25519MLKEM768")
    outbound(ctx, "old.example", "TLSv1.2", nil)

    view = open(ctx.conn)

    assert has_element?(view, "#quantum-tile-connections [data-field=share]", "50%")
    assert has_element?(view, "#quantum-tile-upstreams [data-field=count]", "1")
    assert has_element?(view, "#quantum-tile-upstreams", "1 still on TLS 1.2")

    assert has_element?(view, "#quantum-row-upstream-system-#{erp.id}", "ERP")
    assert has_element?(view, "#quantum-row-upstream-system-#{erp.id}", "Post-quantum")
    assert has_element?(view, "#quantum-row-upstream-host-old\\.example", "Not named yet")
    assert has_element?(view, "#quantum-row-upstream-host-old\\.example", "TLS 1.2")

    # Classical takes TLS 1.2 in, as in the Monitor.
    view |> form("#quantum-filters", filters: %{kind: "classical"}) |> render_change()
    assert has_element?(view, "#quantum-row-upstream-host-old\\.example")
    refute has_element?(view, "#quantum-row-upstream-system-#{erp.id}")

    view |> form("#quantum-filters", filters: %{kind: "", named: "named"}) |> render_change()
    assert has_element?(view, "#quantum-row-upstream-system-#{erp.id}")
    refute has_element?(view, "#quantum-row-upstream-host-old\\.example")

    view
    |> form("#quantum-filters", filters: %{named: "", find: "nothing like it"})
    |> render_change()

    assert has_element?(view, "#quantum-empty")
  end

  test "the policy tile and column say each host's policy and what it marked", ctx do
    {:ok, tenant} =
      Tenant.update(
        ctx.tenant,
        %{
          key_exchange_upstream: :require,
          key_exchange_upstream_report_only: true,
          key_exchange_exceptions: [
            %{
              "pattern" => "box.legacy.example",
              "direction" => "upstream",
              "setting" => "allow_classical",
              "reason" => "Old appliance"
            }
          ]
        },
        authorize?: false
      )

    Settings.update_tenant_settings(tenant.id, tenant)

    create_outbound_connection(ctx.tenant, %{
      host: "old.example",
      tls_version: "TLSv1.2",
      key_exchange_would_refuse: true
    })

    outbound(ctx, "box.legacy.example", "TLSv1.2", nil)

    view = open(ctx.conn)

    assert has_element?(
             view,
             "#quantum-tile-policy [data-field=upstream]",
             "Require, report only"
           )

    assert has_element?(view, "#quantum-tile-policy [data-field=client]", "Prefer")

    assert has_element?(
             view,
             "#quantum-tile-policy [data-field=note]",
             "Upstream: 1 host would have been refused"
           )

    assert has_element?(view, "#quantum-tile-policy [data-field=note]", "1 exception by host")
    assert has_element?(view, "#quantum-policy-link[href*='tenants_tab=key_exchange']")

    row = "#quantum-row-upstream-host-old\\.example [data-field=policy]"
    assert has_element?(view, row, "Require, report only")
    assert has_element?(view, "#{row} [data-field=would-refuse]", "Would refuse")

    legacy = "#quantum-row-upstream-host-box\\.legacy\\.example [data-field=policy]"
    assert has_element?(view, legacy, "Allow classical")
    assert has_element?(view, legacy, "exception")
    refute has_element?(view, "#{legacy} [data-field=would-refuse]")
  end

  test "the policy tile names each side when one is enforced and one reports", ctx do
    {:ok, tenant} =
      Tenant.update(
        ctx.tenant,
        %{
          key_exchange_upstream: :require,
          key_exchange_upstream_report_only: false,
          key_exchange_client: :require,
          key_exchange_client_report_only: true
        },
        authorize?: false
      )

    Settings.update_tenant_settings(tenant.id, tenant)
    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")

    view = open(ctx.conn)

    assert has_element?(
             view,
             "#quantum-tile-policy [data-field=note]",
             "Upstream: not post-quantum is refused; Clients: nothing would have been refused"
           )
  end

  test "the policy tile counts the marked side and names the enforced one", ctx do
    {:ok, tenant} =
      Tenant.update(
        ctx.tenant,
        %{
          key_exchange_upstream: :require,
          key_exchange_upstream_report_only: false,
          key_exchange_client: :require,
          key_exchange_client_report_only: true
        },
        authorize?: false
      )

    Settings.update_tenant_settings(tenant.id, tenant)

    create_inbound_connection(ctx.tenant, %{
      target_host: "shop.example",
      tls_version: "TLS 1.3",
      key_exchange: "x25519",
      key_exchange_would_refuse: true
    })

    view = open(ctx.conn)

    assert has_element?(
             view,
             "#quantum-tile-policy [data-field=note]",
             "Upstream: not post-quantum is refused; Clients: 1 host would have been refused"
           )
  end

  test "a row's policy lines: one per label, the exceptions together" do
    assert [
             %{label: "Allow classical", exceptions: ["a.legacy.example", "b.legacy.example"]},
             %{label: "Prefer", exceptions: []},
             %{label: "Not covered", exceptions: []}
           ] =
             AlterneraWeb.QuantumReadinessLive.policy_lines([
               %{mode: :prefer, exception: "b.legacy.example"},
               %{mode: :not_covered, exception: nil},
               %{mode: :prefer, exception: nil},
               %{mode: :prefer, exception: "a.legacy.example"}
             ])
  end

  test "exports the rows the filters keep", ctx do
    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")
    outbound(ctx, "old.example", "TLSv1.2", nil)

    view = open(ctx.conn)
    view |> form("#quantum-filters", filters: %{kind: "tls12"}) |> render_change()
    view |> element("#inventory-export-json") |> render_click()

    assert_push_event(view, "download", %{content: content, filename: filename})
    assert filename =~ ~r/^key-exchange-inventory-.*\.json$/
    assert [%{"host" => "old.example"}] = content |> Base.decode64!() |> Jason.decode!()
  end

  test "a log viewer reads the inventory and cannot export it", ctx do
    viewer = Alternera.MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = open(log_in_user(build_conn(), viewer))
    refute has_element?(view, "#inventory-export")

    assert render_hook(view, "export", %{"format" => "csv"}) =~ "needs the developer"
    refute_push_event(view, "download", %{}, 50)
  end

  test "an export in a format it does not offer is refused, not a crash", ctx do
    # The test env logs nothing; the shared helper raises the module's level
    # for as long as any async file needs it.
    raise_module_level(QuantumReadinessLive, :warning)
    view = open(ctx.conn)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn -> render_hook(view, "export", %{"format" => "xml"}) end)

    assert result =~ "That export format is not offered."
    assert log =~ "unknown format"
    assert Process.alive?(view.pid)
  end

  test "says so when nothing was recorded", ctx do
    view = open(ctx.conn)
    assert has_element?(view, "#quantum-empty")
    assert has_element?(view, "#quantum-tile-clients", "No client's offer is known yet")
  end

  test "Systems and People have a tab for it, and its own tab strip is active here", ctx do
    {:ok, view, _html} = live(ctx.conn, "/systems")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/quantum-readiness']")

    {:ok, view, _html} = live(ctx.conn, "/people")
    assert has_element?(view, "#systems-tabs [phx-value-tab='/quantum-readiness']")

    view = open(ctx.conn)

    assert has_element?(
             view,
             "#systems-tabs .alternera-tab-active[phx-value-tab='/quantum-readiness']"
           )

    assert {:error, {:live_redirect, %{to: "/systems"}}} =
             view |> element("#systems-tabs [phx-value-tab='/systems']") |> render_click()
  end

  test "a system's page says its key exchange and links here, found to it", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "*.erp.example"}
      ])

    {:ok, _pq} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "bank", name: "Bank"}, [
        %{host_pattern: "api.bank.example"}
      ])

    {:ok, _quiet} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "quiet", name: "Quiet"}, [])

    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")
    outbound(ctx, "old.erp.example", "TLSv1.2", nil)
    outbound(ctx, "api.bank.example", "TLSv1.3", "X25519MLKEM768")

    # The read starts once the page is connected, and can be done before the
    # live view is first looked at: only the disconnected render is sure to
    # show it loading.
    conn = get(ctx.conn, "/systems/erp")

    loading =
      conn
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#system-key-exchange[data-kind=loading]")

    assert LazyHTML.text(loading) =~ "Reading"

    {:ok, view, _html} = live(conn)
    render_async(view)

    assert has_element?(view, "#system-key-exchange[data-kind=classical]", "Classical")

    assert has_element?(
             view,
             "#system-key-exchange",
             "2 hosts not post-quantum, 1 on TLS\u00A01.2"
           )

    {:ok, view, _html} =
      view
      |> element("#system-key-exchange a[href='/quantum-readiness?find=ERP']")
      |> render_click()
      |> follow_redirect(ctx.conn)

    render_async(view)
    assert has_element?(view, "#quantum-row-upstream-system-#{erp.id}")
    refute has_element?(view, "#quantum-table", "Bank")

    {:ok, view, _html} = live(ctx.conn, "/systems/bank")
    render_async(view)
    assert has_element?(view, "#system-key-exchange[data-kind=post_quantum]", "1 host")

    {:ok, view, _html} = live(ctx.conn, "/systems/quiet")
    render_async(view)
    assert has_element?(view, "#system-key-exchange", "No TLS in 7 days")
  end

  test "a share never reads 0% or 100% when it is not" do
    assert QuantumReadinessLive.share(0, 10) == "0%"
    assert QuantumReadinessLive.share(1, 1000) == "<1%"
    assert QuantumReadinessLive.share(999, 1000) == ">99%"
    assert QuantumReadinessLive.share(5, 5) == "100%"
    assert QuantumReadinessLive.share(0, 0) == "-"
  end
end
