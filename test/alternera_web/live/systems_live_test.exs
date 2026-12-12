defmodule AlterneraWeb.SystemsLiveTest do
  @moduledoc """
  The Systems page and a system's page (spec 070): the list with its
  traffic and unassigned hosts, creating a system (and a tie refused),
  adding hosts to a system, dismissing and restoring, the system's
  endpoints and configuration, and a member who only reads.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias AlterneraWeb.SystemsLive.Components

  setup %{conn: conn} do
    tenant = create_tenant()
    # A tenant_admin membership comes with the current tenant.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp system!(ctx, key, patterns) do
    {:ok, system} =
      Systems.create(
        ctx.tenant.id,
        ctx.admin,
        %{key: key, name: String.upcase(key)},
        Enum.map(patterns, &%{host_pattern: &1})
      )

    system
  end

  defp host_row(host), do: "#unassigned-hosts tr[data-host='#{host}']"

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "lists the systems with their traffic and the unassigned hosts", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "api.erp.example", bytes_received: 2048})
    create_outbound_connection(ctx.tenant, %{host: "cdn.example", bytes_received: 5})

    view = open(ctx.conn, "/systems")

    assert has_element?(view, "#system-link-#{erp.id}", "ERP")
    assert has_element?(view, "#system-#{erp.id} [data-field=connections]", "1")
    assert has_element?(view, "#system-#{erp.id} [data-field=traffic]", "KB")
    assert has_element?(view, host_row("cdn.example"))
    refute has_element?(view, host_row("api.erp.example"))
    refute has_element?(view, "#systems-traffic-error")
    assert has_element?(view, "#systems-window-30[aria-checked=true]")

    view |> element("#systems-window-1") |> render_click()
    assert_patch(view, "/systems?days=1")
    render_async(view)
    assert has_element?(view, "#systems-window-1[aria-checked=true]")
    assert has_element?(view, host_row("cdn.example"))
  end

  test "creates a system from the modal, its key suggested from the name", ctx do
    view = open(ctx.conn, "/systems")
    assert has_element?(view, "#systems-empty")

    view |> element("#new-system") |> render_click()
    assert has_element?(view, "#system-form")

    view
    |> form("#system-form", system: %{name: "Billing Service"})
    |> render_change(%{"_target" => ["system", "name"]})

    assert has_element?(view, "#system-form-key[value='billing-service']")

    view
    |> form("#system-form",
      system: %{
        name: "Billing Service",
        key: "billing-service",
        kind: "saas",
        criticality: "high",
        endpoints: "api.billing.example\n*.billing.example:8443\n"
      }
    )
    |> render_submit()

    assert {:ok, system} = Systems.get(ctx.tenant.id, ctx.admin, "billing-service")
    assert system.kind == :saas
    assert system.criticality == :high

    assert system.endpoints |> Enum.map(& &1.host_pattern) |> Enum.sort() ==
             ["*.billing.example:8443", "api.billing.example"]

    refute has_element?(view, "#system-form")
    assert has_element?(view, "#system-link-#{system.id}", "Billing Service")
  end

  test "an endpoint another system has is refused, naming it, in the form", ctx do
    system!(ctx, "erp", ["api.erp.example"])
    view = open(ctx.conn, "/systems")

    view |> element("#new-system") |> render_click()

    view
    |> form("#system-form",
      system: %{name: "Billing", key: "billing", endpoints: "api.erp.example"}
    )
    |> render_submit()

    assert has_element?(view, "#system-form-error", "already belongs to the system ERP (erp)")
    assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "billing")
  end

  test "creates a system from the selected hosts", ctx do
    create_outbound_connection(ctx.tenant, %{host: "pay.example"})
    view = open(ctx.conn, "/systems")

    view |> element("#select-host-pay\\.example") |> render_click()
    view |> element("#unassigned-create-system") |> render_click()

    assert has_element?(view, "#system-form-endpoints", "pay.example")
  end

  test "adds the selected hosts to a system", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "files.erp.example"})
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})

    view = open(ctx.conn, "/systems")

    view |> element("#select-host-files\\.erp\\.example") |> render_click()
    view |> element("#unassigned-add-to-system") |> render_click()

    view
    |> form("#add-to-system-form", add: %{system_id: erp.id})
    |> render_submit()

    {:ok, erp} = Systems.get(ctx.tenant.id, ctx.admin, "erp")

    assert erp.endpoints |> Enum.map(& &1.host_pattern) |> Enum.sort() ==
             ["api.erp.example", "files.erp.example"]

    refute has_element?(view, host_row("files.erp.example"))
    assert has_element?(view, host_row("cdn.example"))
    assert has_element?(view, "#system-#{erp.id} [data-field=hosts]", "1")
  end

  test "dismisses hosts and restores them", ctx do
    create_outbound_connection(ctx.tenant, %{host: "telemetry.example", bytes_received: 10})
    view = open(ctx.conn, "/systems")

    view |> element("#select-host-telemetry\\.example") |> render_click()
    view |> element("#unassigned-dismiss") |> render_click()

    refute has_element?(view, host_row("telemetry.example"))
    assert has_element?(view, "#dismissed-toggle", "Dismissed hosts (1)")

    view |> element("#dismissed-toggle") |> render_click()
    assert has_element?(view, "#dismissed-hosts-list tr[data-host='telemetry.example']")

    view |> element("#restore-telemetry\\.example") |> render_click()

    assert has_element?(view, host_row("telemetry.example"))
    assert has_element?(view, "#dismissed-toggle", "Dismissed hosts (0)")
  end

  describe "a system's page" do
    test "lists its endpoints, its configuration full and partial, and its traffic", ctx do
      erp = system!(ctx, "erp", ["api.erp.example"])

      full =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "ERP orders",
          host_pattern: "api.erp.example"
        })

      partial =
        PipelineFactory.insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Everything in example",
          host_pattern: "*.example"
        })

      create_outbound_connection(ctx.tenant, %{
        host: "api.erp.example",
        bytes_sent: 10,
        bytes_received: 90
      })

      view = open(ctx.conn, "/systems/erp")

      assert has_element?(view, "#system-name", "ERP")
      assert has_element?(view, "#system-endpoints", "api.erp.example")
      assert has_element?(view, "#system-endpoints", "Every environment")

      assert has_element?(view, "#link-pipelines-#{full.id} [data-match=full]", "Full match")

      assert has_element?(
               view,
               "#link-pipelines-#{partial.id} [data-match=partial]",
               "Partial match"
             )

      assert has_element?(view, "#links-reverse_sites", "None")
      assert has_element?(view, "#system-traffic tr[id='traffic-api.erp.example']", "100 B")
      assert has_element?(view, "#traffic-total", "1 host")

      # The same page by id.
      view = open(ctx.conn, "/systems/#{erp.id}")
      assert has_element?(view, "#system-name", "ERP")
    end

    test "adds an endpoint, and shows a tie in the form", ctx do
      system!(ctx, "erp", ["api.erp.example"])
      billing = system!(ctx, "billing", [])
      view = open(ctx.conn, "/systems/billing")

      view
      |> form("#add-endpoint-form", endpoint: %{host_pattern: "api.erp.example"})
      |> render_submit()

      assert has_element?(view, "#add-endpoint-error", "already belongs to the system ERP (erp)")

      view
      |> form("#add-endpoint-form", endpoint: %{host_pattern: "pay.billing.example"})
      |> render_submit()

      refute has_element?(view, "#add-endpoint-error")
      assert has_element?(view, "#system-endpoints", "pay.billing.example")
      {:ok, billing} = Systems.get(ctx.tenant.id, ctx.admin, billing.id)
      assert [%{host_pattern: "pay.billing.example"}] = billing.endpoints
    end

    test "edits and deletes the system", ctx do
      system!(ctx, "erp", [])
      view = open(ctx.conn, "/systems/erp")

      view |> element("#system-edit") |> render_click()

      view
      |> form("#edit-system-form", system: %{name: "Enterprise", lifecycle: "retiring"})
      |> render_submit()

      assert has_element?(view, "#system-name", "Enterprise")
      assert has_element?(view, "#system-lifecycle", "Retiring")

      view |> element("#system-delete") |> render_click()
      assert_redirect(view, "/systems")
      assert {:ok, nil} = Systems.get(ctx.tenant.id, ctx.admin, "erp")
    end

    test "a system that is not there goes back to the list", ctx do
      assert {:error, {:live_redirect, %{to: "/systems"}}} = live(ctx.conn, "/systems/nothing")
    end
  end

  test "a log viewer sees the systems but no write controls", ctx do
    erp = system!(ctx, "erp", ["api.erp.example"])
    create_outbound_connection(ctx.tenant, %{host: "cdn.example"})

    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    conn = log_in_user(build_conn(), viewer)

    view = open(conn, "/systems")
    assert has_element?(view, "#system-link-#{erp.id}")
    assert has_element?(view, host_row("cdn.example"))
    refute has_element?(view, "#new-system")
    refute has_element?(view, "#unassigned-actions")
    refute has_element?(view, "#select-host-cdn\\.example")

    # A forged write is refused.
    render_click(view, "dismiss", %{})
    assert has_element?(view, host_row("cdn.example"))

    view = open(conn, "/systems/erp")
    assert has_element?(view, "#system-endpoints")
    refute has_element?(view, "#system-actions")
    refute has_element?(view, "#add-endpoint-form")
    refute has_element?(view, "#edit-endpoint-#{hd(erp.endpoints).id}")
  end

  # The failed read itself is not injected (`Traffic.read/3` has no seam);
  # the callout both pages show for it is.
  test "the traffic error callout says the traffic could not be read" do
    html = render_component(&Components.traffic_error/1, id: "traffic-error")
    assert html =~ "The traffic could not be read"
  end
end
