defmodule AlterneraWeb.CreateTestFromExchangeNeedsTestAdminTest do
  @moduledoc """
  "Create Mock" and "Create Spy" on a recorded exchange create a test, which
  needs the tenant admin or test admin role. In the monitor's HTTP tab and on
  the Search page a `log_viewer` gets a row menu without those items, and
  the events are refused when they are pushed by hand. A test admin and a
  tenant admin get the items, and the click takes them to the editor, where
  saving creates the test.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Alternera.SearchLiveSettle
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.RefusalLogHelpers

  alias Alternera.CreateFromExchangeDriver
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Test
  alias AlterneraWeb.Components.HttpExchangeComponents

  @notify_timeout 5_000
  @denied "You don't have permission to create tests"
  @by_url "/search?url=createfrom.example.test&time_range=1440"
  @events ["create_mock", "create_assertion"]

  setup do
    # The test env runs at `level: :none`.
    for module <- [AlterneraWeb.TestWriteAccess, AlterneraWeb.ProxyMonitorLive] do
      raise_module_level(module, :warning)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "https://createfrom.example.test/orders/7",
        response_storage_type: :inline_text,
        response_text_body: ~s({"order": 7}),
        response_body_size: 12,
        response_content_type: "application/json"
      })

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp tests(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    tests
  end

  defp menu_item(exchange, event),
    do: "#actions_dropdown_detail_#{exchange.id} button[phx-click='#{event}']"

  defp assert_refused(view, message) do
    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == message
  end

  defp open_monitor_row(conn, exchange) do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> element("[data-row-id='#{exchange.id}'] .main-row-content")
    |> render_click()

    assert has_element?(view, "#actions_dropdown_detail_#{exchange.id}")
    view
  end

  defp open_search_row(conn, exchange) do
    {:ok, view, _html} = live(conn, @by_url)
    render_async(view, 5_000)
    assert_row_rendered(view, exchange.id)
    render_click(view, "toggle_expand", %{"id" => exchange.id})
    assert_menu_rendered(view, exchange.id)
    # A click on the menu may leave the page, which kills a query in flight.
    await_search_settled(view)
    view
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      render(view) =~ "data-row-id=\"#{id}\"" -> :ok
      tries == 0 -> flunk("row #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, id, tries - 1)
    end
  end

  defp assert_menu_rendered(view, id, tries \\ 200) do
    cond do
      has_element?(view, "#actions_dropdown_detail_#{id}") -> :ok
      tries == 0 -> flunk("the row menu of #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_menu_rendered(view, id, tries - 1)
    end
  end

  describe "the row menu component" do
    defp menu(exchange, assigns) do
      render_component(
        &HttpExchangeComponents.actions_dropdown/1,
        Map.merge(%{exchange: exchange, id_prefix: "detail", probes_enabled: true}, assigns)
      )
    end

    test "leaves the create items out unless told the viewer may create tests", ctx do
      for html <- [menu(ctx.exchange, %{}), menu(ctx.exchange, %{can_create_test: false})] do
        refute html =~ "create_mock"
        refute html =~ "create_assertion"
        refute html =~ "create_probe"
        # The rest of the menu is untouched.
        assert html =~ "data-actions-menu"
      end

      html = menu(ctx.exchange, %{can_create_test: true})
      assert html =~ ~s(phx-click="create_mock")
      assert html =~ ~s(phx-click="create_assertion")
      assert html =~ ~s(phx-click="create_probe")
    end
  end

  describe "a log_viewer" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "log_viewer")}
    end

    test "gets a monitor row menu without Create Mock and Create Spy", ctx do
      view = open_monitor_row(ctx.conn, ctx.exchange)

      for event <- @events ++ ["create_probe"] do
        refute has_element?(view, menu_item(ctx.exchange, event))
        refute has_element?(view, "[phx-click='#{event}']")
      end
    end

    test "is refused when a monitor create event is pushed by hand", ctx do
      view = open_monitor_row(ctx.conn, ctx.exchange)

      for event <- @events do
        log =
          capture_log(fn ->
            view
            |> with_target("#http-tab")
            |> render_click(event, %{"request_id" => ctx.exchange.id})

            assert_refused(view, @denied)
          end)

        assert_refusal_logged(log, "ProxyMonitor.HttpTab #{event}", ctx.tenant.id)
      end

      assert tests(ctx.tenant) == []
    end

    test "has no command palette event that creates a test", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")
      render_async(view, 5_000)

      log =
        capture_log(fn ->
          render_hook(view, "palette_action", %{
            "event" => "create_test_from_exchange",
            "params" => Jason.encode!(%{"request_id" => ctx.exchange.id})
          })
        end)

      assert log =~
               ~s(palette_action: rejected unknown or malformed event="create_test_from_exchange")

      assert Process.alive?(view.pid)
      assert tests(ctx.tenant) == []
    end

    test "gets a search row menu without Create Mock and Create Spy", ctx do
      view = open_search_row(ctx.conn, ctx.exchange)

      for event <- @events ++ ["create_probe"] do
        refute has_element?(view, menu_item(ctx.exchange, event))
        refute has_element?(view, "[phx-click='#{event}']")
      end
    end

    test "is refused when a search create event is pushed by hand", ctx do
      {:ok, view, _html} = live(ctx.conn, "/search")
      render_async(view, 5_000)

      for event <- @events do
        log =
          capture_log(fn ->
            render_click(view, event, %{"request_id" => ctx.exchange.id})
            assert_refused(view, @denied)
          end)

        assert_refusal_logged(log, "SearchLive #{event}", ctx.tenant.id)
      end

      assert tests(ctx.tenant) == []
    end
  end

  for role <- ["test_admin", "tenant_admin"] do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "gets Create Mock and Create Spy in the monitor row menu", ctx do
        view = open_monitor_row(ctx.conn, ctx.exchange)

        assert has_element?(view, menu_item(ctx.exchange, "create_mock"), "Create Mock")
        assert has_element?(view, menu_item(ctx.exchange, "create_assertion"), "Create Spy")
      end

      test "creates a mock from the monitor row menu", ctx do
        view = open_monitor_row(ctx.conn, ctx.exchange)

        path =
          view
          |> element(menu_item(ctx.exchange, "create_mock"))
          |> render_click()
          |> CreateFromExchangeDriver.editor_path()

        assert path =~ "from_exchange=#{ctx.exchange.id}"
        CreateFromExchangeDriver.create_via_editor(ctx.conn, path)

        assert [%{type: :mock} = mock] = tests(ctx.tenant)
        assert mock.created_from_request_id == ctx.exchange.id
      end

      test "gets Create Mock and Create Spy in the search row menu", ctx do
        view = open_search_row(ctx.conn, ctx.exchange)

        assert has_element?(view, menu_item(ctx.exchange, "create_mock"), "Create Mock")
        assert has_element?(view, menu_item(ctx.exchange, "create_assertion"), "Create Spy")
      end

      test "creates a spy from the search row menu", ctx do
        view = open_search_row(ctx.conn, ctx.exchange)

        path =
          view
          |> element(menu_item(ctx.exchange, "create_assertion"))
          |> render_click()
          |> CreateFromExchangeDriver.editor_path()

        assert path =~ "from_exchange=#{ctx.exchange.id}"
        CreateFromExchangeDriver.create_via_editor(ctx.conn, path)

        assert [%{type: :spy} = spy] = tests(ctx.tenant)
        assert spy.created_from_request_id == ctx.exchange.id
      end
    end
  end

  describe "a member demoted while the page is open" do
    test "is refused by the monitor, whatever the menu still shows", ctx do
      user = MaskingFixtures.member(ctx.tenant, "test_admin")
      view = open_monitor_row(log_in_user(ctx.conn, user), ctx.exchange)
      assert has_element?(view, menu_item(ctx.exchange, "create_mock"))

      MaskingFixtures.set_role_unannounced(user, ctx.tenant, "log_viewer")

      log =
        capture_log(fn ->
          view |> element(menu_item(ctx.exchange, "create_mock")) |> render_click()
          assert_refused(view, @denied)
        end)

      assert_refusal_logged(log, "ProxyMonitor.HttpTab create_mock", ctx.tenant.id)
      assert tests(ctx.tenant) == []
    end
  end
end
