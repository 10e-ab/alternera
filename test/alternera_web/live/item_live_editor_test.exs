defmodule AlterneraWeb.ItemLiveEditorTest do
  @moduledoc """
  The items that are edited, on their own pages (`AlterneraWeb.ItemLive`):
  each opens at its address, says whether anything is unsaved, asks before
  it is left, and a new one saved goes on at its own address. What an editor
  does is tested with the Workbench (`workbench_*_item_test.exs`).
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.Client
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Schema
  alias Alternera.Proxy.ReverseSite
  alias AlterneraWeb.ItemLive
  alias AlterneraWeb.Workbench

  setup %{conn: conn} do
    raise_module_level(ItemLive, :info)
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, role: :tenant_admin})
    client = create_client(tenant, %{display_name: "Billing service"})
    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, client: client}
  end

  defp opts(ctx), do: [actor: ctx.user, tenant: ctx.tenant.id]

  defp open(ctx, key) do
    {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))
    assert has_element?(view, "#item-page #" <> Workbench.item_dom_id(key, :page))
    refute has_element?(view, "#item-page [id^='p0-']")
    view
  end

  defp rename(view, name) do
    view
    |> form("#page-client-name-form", %{"user" => %{"display_name" => name}})
    |> render_change()
  end

  # What the browser sends for the dialog's button, but the last event,
  # `save_tried`: a page that has left is gone by then.
  defp save_and_leave(view, target) do
    assert has_element?(view, "#item-page-save-leave")
    render_hook(view, "save_and_leave", %{})
    view |> element(target) |> render_click()
  end

  defp leave(view, href \\ "http://localhost/monitor?monitor_tab=http"),
    do: render_hook(view, "leave_page", %{"href" => href})

  defp client_page(ctx), do: open(ctx, "client:#{ctx.tenant.id}:#{ctx.client.id}")

  defp client(ctx),
    do: Ash.get!(Client, ctx.client.id, tenant: ctx.tenant.id, authorize?: false)

  defp create_mock(ctx) do
    Alternera.Testing.Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      type: :mock,
      name: "Orders mock",
      enabled: false,
      status_code: 200,
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp name_test(view, name),
    do: view |> form("#page-test-editor-form", test: %{"name" => name}) |> render_change()

  describe "a test" do
    test "opens at its address, at the layout and tab in it", ctx do
      mock = create_mock(ctx)

      {:ok, view, _html} =
        live(ctx.conn, "/tests/#{mock.id}/edit?test_layout=parallel&test_tab=configuration")

      assert has_element?(view, "#item-page-title", "Orders mock")
      assert has_element?(view, "#page-test-layout-parallel[aria-checked=true]")
      assert has_element?(view, "#item-page-saved", "No unsaved changes")
      assert has_element?(view, "#item-page-open-in-workbench[data-workbench-open]")
      refute has_element?(view, "#item-page [id^='p0-']")
    end

    test "keeps its draft when it is left, and does not ask", ctx do
      mock = create_mock(ctx)
      {:ok, view, _html} = live(ctx.conn, "/tests/#{mock.id}/edit?test_layout=parallel")
      name_test(view, "Renamed mock")

      assert has_element?(view, "#item-page-saved", "Kept in your draft")
      refute has_element?(view, "#item-page-leave-guard")
    end

    test "a new one asks before it is left, and takes its address once saved", ctx do
      {:ok, view, _html} = live(ctx.conn, "/tests/new?type=mock&test_layout=parallel")
      assert has_element?(view, "#item-page-saved", "Not created yet")

      name_test(view, "Fresh mock")
      assert has_element?(view, "#item-page-saved", "Only here until you save")
      leave(view)
      assert has_element?(view, "#item-page-leave", "Leave without saving?")
      view |> element("#item-page-stay") |> render_click()

      view |> form("#page-test-editor-form", test: %{"name" => "Fresh mock"}) |> render_submit()

      assert [test] =
               Alternera.Testing.Test
               |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id)
               |> Ash.read!(authorize?: false)

      assert_patch(view, "/tests/#{test.id}/edit?tenant_id=#{ctx.tenant.id}")
    end
  end

  describe "each editor opens at its address" do
    test "a client, with its buttons in the bar at the foot", ctx do
      view = client_page(ctx)

      assert has_element?(view, "#item-page-title", "Billing service")
      assert has_element?(view, "#item-page-bar #wb-client-page-save[disabled]")
      assert has_element?(view, "#item-page-saved", "No unsaved changes")
      refute has_element?(view, "#item-page-leave-guard")
    end

    test "a reverse site", ctx do
      site =
        ReverseSite
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Public API",
            hostnames: ["site-#{System.unique_integer([:positive])}.alternera-test.example"],
            upstream_scheme: :http,
            upstream_host: "origin.example",
            upstream_port: 8080
          },
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      view = open(ctx, "reverse-site:#{ctx.tenant.id}:#{site.id}")
      assert has_element?(view, "#item-page-title", "Public API")
      assert has_element?(view, "#item-page-bar #wb-reverse-site-page-save")
    end

    test "a new trigger, a new schema", ctx do
      view = open(ctx, "pipeline-trigger:#{ctx.tenant.id}:new-schedule")
      assert has_element?(view, "#item-page-bar button", "Create")
      assert has_element?(view, "#item-page-saved")

      view = open(ctx, "schema:#{ctx.tenant.id}:new")
      assert has_element?(view, "#page-pipelines-schema-form")
    end

    test "an API definition and one of its schemas", ctx do
      {:ok, schema} =
        Schema.create(
          %{tenant_id: ctx.tenant.id, name: "orders/Order", body: %{"type" => "object"}},
          opts(ctx)
        )

      {:ok, definition} = ApiDefinition.get_by_name(ctx.tenant.id, "orders", opts(ctx))

      view = open(ctx, "schema:#{ctx.tenant.id}:#{schema.id}")
      assert has_element?(view, "#item-page-title", "orders/Order")

      view = open(ctx, "api-definition:#{ctx.tenant.id}:#{definition.id}")
      assert has_element?(view, "#item-page-bar #wb-api-definition-page-save")
    end

    test "a new pipeline test, whose Save is in the editor", ctx do
      pipeline =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Item Page Parts",
          host_pattern: "item.example.test",
          priority: 10
        })

      path = Workbench.item_path("pipeline-test:new?pipeline=#{pipeline.id}")
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, "#item-page [phx-click='save']")
      refute has_element?(view, "#item-page-bar")
    end

    test "Replay of an exchange, with its buttons in it", ctx do
      exchange = create_http_exchange(ctx.tenant, %{url: "https://item.example.test/orders"})

      view = open(ctx, "replay:#{exchange.id}")
      refute has_element?(view, "#item-page-bar")
    end

    test "a resource package's own item, whose address follows what is picked", ctx do
      view = open(ctx, "resource-ui:#{ctx.tenant.id}:finance:converter?arg=KG")

      view
      |> element("#page-rui-converter-form")
      |> render_change(%{"from" => "KG", "amount" => "500"})

      assert assert_patch(view) =~ "p_amount=500"
    end
  end

  describe "unsaved changes" do
    test "are said, and gone once saved", ctx do
      view = client_page(ctx)
      rename(view, "Invoices")

      assert has_element?(view, "#item-page-saved", "Unsaved changes")
      assert has_element?(view, "#item-page-saved", "Only here until you save")
      assert has_element?(view, "#item-page-leave-guard[phx-hook='LeaveGuard']")
      assert has_element?(view, "#item-page-open-in-workbench[disabled]")

      view |> element("#wb-client-page-save") |> render_click()

      assert client(ctx).display_name == "Invoices"
      assert has_element?(view, "#item-page-saved", "No unsaved changes")
      assert has_element?(view, "#item-page-title", "Invoices")
      refute has_element?(view, "#item-page-leave-guard")
    end

    test "are asked about when the page is left, and Stay keeps them", ctx do
      view = client_page(ctx)
      rename(view, "Invoices")
      leave(view)

      assert has_element?(view, "#item-page-leave", "Leave without saving?")
      view |> element("#item-page-stay") |> render_click()

      refute has_element?(view, "#item-page-leave")
      assert has_element?(view, "#page-client-display-name[value='Invoices']")
    end

    test "are left behind with Discard and leave", ctx do
      view = client_page(ctx)
      rename(view, "Invoices")
      leave(view)
      view |> element("#item-page-discard-leave") |> render_click()

      assert_redirect(view, "/monitor?monitor_tab=http")
      assert client(ctx).display_name == "Billing service"
    end

    test "are saved with Save and leave", ctx do
      view = client_page(ctx)
      rename(view, "Invoices")
      leave(view)
      save_and_leave(view, "#wb-client-page-save")

      assert_redirect(view, "/monitor?monitor_tab=http")
      assert client(ctx).display_name == "Invoices"
    end

    test "that a save refuses keep the page, and a later save stays on it", ctx do
      view = open(ctx, "reverse-site:#{ctx.tenant.id}:new")

      change = fn params ->
        view |> form("#page-reverse-site-form", %{"site_form" => params}) |> render_change()
      end

      change.(%{"name" => "Half a site"})
      leave(view)
      save_and_leave(view, "#wb-reverse-site-page-save")
      render_hook(view, "save_tried", %{})

      refute has_element?(view, "#item-page-leave")
      assert has_element?(view, "#item-page-saved", "Unsaved changes")

      change.(%{
        "hostnames" => "site-#{System.unique_integer([:positive])}.alternera-test.example",
        "upstream_scheme" => "http",
        "upstream_host" => "origin.example",
        "upstream_port" => "8080"
      })

      view |> element("#wb-reverse-site-page-save") |> render_click()

      assert [site] = Ash.read!(ReverseSite, tenant: ctx.tenant.id, authorize?: false)
      assert assert_patch(view) == "/reverse-sites/#{site.id}?tenant_id=#{ctx.tenant.id}"
      assert has_element?(view, "#item-page-title", "Half a site")
    end

    test "leave for no address outside the app", ctx do
      view = client_page(ctx)
      rename(view, "Invoices")
      leave(view, "https://elsewhere.example//evil.example")
      refute has_element?(view, "#item-page-leave")
    end

    test "kept in a shared draft are not asked about, and are there on coming back", ctx do
      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Orders",
            namespace: "orders",
            hosts: ["orders.example.test"],
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Orders", "version" => "1"},
              "paths" => %{}
            }
          },
          opts(ctx)
        )

      key = "api-definition:#{ctx.tenant.id}:#{definition.id}"
      view = open(ctx, key)

      view
      |> element("#page-api-definition-tabs button[phx-value-tab=settings]")
      |> render_click()

      view
      |> form("#page-api-definition-settings-form",
        api_definition: %{description: "From the page"}
      )
      |> render_change()

      assert has_element?(view, "#item-page-saved", "Kept in your draft")
      refute has_element?(view, "#item-page-leave-guard")

      GenServer.stop(view.pid)
      view = open(ctx, key)
      assert has_element?(view, "#item-page-saved", "Kept in your draft")

      view |> element("#wb-api-definition-page-save") |> render_click()
      {:ok, saved} = ApiDefinition.get_by_name(ctx.tenant.id, "Orders", opts(ctx))
      assert saved.description == "From the page"
    end
  end
end
