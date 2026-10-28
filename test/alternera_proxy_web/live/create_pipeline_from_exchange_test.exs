defmodule AlterneraProxyWeb.CreatePipelineFromExchangeTest do
  @moduledoc """
  "Create Pipeline" on a recorded exchange opens the pipeline editor on a
  pipeline seeded from that exchange, and writes nothing. Writing a pipeline
  needs the tenant admin role: in the monitor's HTTP tab and on the Search
  page anyone else gets a row menu without the item, and the event is
  refused when it is pushed by hand. A pipeline acts on the request, so the
  item is offered for an exchange without a response too.

  What the editor does with the seed is pinned by
  `pipelines_live/new_from_exchange_test.exs`.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.CreateFromExchangeDriver
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  @notify_timeout 5_000
  @denied "You don't have permission to create pipelines"
  @by_url "/search?url=pipelinefrom.example.test&time_range=1440"

  setup do
    # The test env runs at `level: :none`.
    Logger.put_module_level(AlterneraProxyWeb.PipelineWriteAccess, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.PipelineWriteAccess) end)

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        method: "PUT",
        url: "https://pipelinefrom.example.test/orders/7"
      })

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp pipelines(tenant), do: Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)

  defp menu_item(exchange),
    do: "#actions_dropdown_detail_#{exchange.id} button[phx-click='create_pipeline']"

  defp assert_refused(view) do
    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == @denied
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
    view
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      has_element?(view, "[data-row-id='#{id}']") -> :ok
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
        Map.merge(%{exchange: exchange, id_prefix: "detail"}, assigns)
      )
    end

    test "leaves Create Pipeline out unless told the viewer may write pipelines", ctx do
      for html <- [menu(ctx.exchange, %{}), menu(ctx.exchange, %{can_create_pipeline: false})] do
        refute html =~ "create_pipeline"
        assert html =~ "data-actions-menu"
      end

      assert menu(ctx.exchange, %{can_create_pipeline: true}) =~
               ~s(phx-click="create_pipeline")
    end

    test "offers Create Pipeline for an exchange without a response", ctx do
      html = menu(%{ctx.exchange | status_code: nil}, %{can_create_pipeline: true})

      assert html =~ ~s(phx-click="create_pipeline")
      refute html =~ "create_mock"
    end
  end

  for role <- ["log_viewer", "test_admin"] do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "gets a monitor row menu without Create Pipeline", ctx do
        view = open_monitor_row(ctx.conn, ctx.exchange)

        refute has_element?(view, menu_item(ctx.exchange))
        refute has_element?(view, "[phx-click='create_pipeline']")
      end

      test "is refused when the monitor event is pushed by hand", ctx do
        view = open_monitor_row(ctx.conn, ctx.exchange)

        log =
          capture_log(fn ->
            view
            |> with_target("#http-tab")
            |> render_click("create_pipeline", %{"request_id" => ctx.exchange.id})

            assert_refused(view)
          end)

        assert log =~ "ProxyMonitor.HttpTab create_pipeline refused"
        assert pipelines(ctx.tenant) == []
      end

      test "gets a search row menu without Create Pipeline", ctx do
        view = open_search_row(ctx.conn, ctx.exchange)

        refute has_element?(view, menu_item(ctx.exchange))
        refute has_element?(view, "[phx-click='create_pipeline']")
      end

      test "is refused when the search event is pushed by hand", ctx do
        {:ok, view, _html} = live(ctx.conn, "/search")
        render_async(view, 5_000)

        log =
          capture_log(fn ->
            render_click(view, "create_pipeline", %{"request_id" => ctx.exchange.id})
            assert_refused(view)
          end)

        assert log =~ "SearchLive create_pipeline refused"
        assert pipelines(ctx.tenant) == []
      end
    end
  end

  describe "a tenant_admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "creates a pipeline from the monitor row menu", ctx do
      view = open_monitor_row(ctx.conn, ctx.exchange)
      assert has_element?(view, menu_item(ctx.exchange), "Create Pipeline")

      path =
        view
        |> element(menu_item(ctx.exchange))
        |> render_click()
        |> CreateFromExchangeDriver.editor_path()

      assert %URI{path: "/pipelines/new", query: query} = URI.parse(path)
      params = URI.decode_query(query)
      assert params["from_exchange"] == ctx.exchange.id
      assert params["return_to"] =~ "/monitor"
      assert pipelines(ctx.tenant) == []

      {:ok, editor, _html} = live(ctx.conn, path)
      render_async(editor, 5_000)
      editor |> form("#pipeline-editor-form") |> render_submit()

      # Save keeps the editor open, now on the stored pipeline; Close goes back.
      assert [pipeline] = pipelines(ctx.tenant)

      assert_patch(
        editor,
        "/pipelines/#{pipeline.id}/edit?" <> URI.encode_query(%{return_to: params["return_to"]})
      )

      editor |> element("#pipeline-editor-cancel") |> render_click()
      assert_redirect(editor, params["return_to"])

      assert pipeline.host_pattern == "pipelinefrom.example.test"

      assert pipeline.conditions == [
               %{"type" => "method", "value" => "PUT"},
               %{"type" => "path", "pattern" => "/orders/7", "operator" => "equals"}
             ]
    end

    test "is sent to the editor from the search row menu", ctx do
      view = open_search_row(ctx.conn, ctx.exchange)
      assert has_element?(view, menu_item(ctx.exchange), "Create Pipeline")

      path =
        view
        |> element(menu_item(ctx.exchange))
        |> render_click()
        |> CreateFromExchangeDriver.editor_path()

      assert %URI{path: "/pipelines/new", query: query} = URI.parse(path)
      params = URI.decode_query(query)
      assert params["from_exchange"] == ctx.exchange.id
      assert params["return_to"] =~ "/search"
      assert pipelines(ctx.tenant) == []
    end
  end

  describe "a member demoted while the page is open" do
    test "is refused by the monitor, whatever the menu still shows", ctx do
      user = MaskingFixtures.member(ctx.tenant, "tenant_admin")
      view = open_monitor_row(log_in_user(ctx.conn, user), ctx.exchange)
      assert has_element?(view, menu_item(ctx.exchange))

      # Unannounced: the broadcast would reload the page (LV-1), and this is
      # about the handler's own check on a page that is still open.
      MaskingFixtures.set_role_unannounced(user, ctx.tenant, "log_viewer")

      log =
        capture_log(fn ->
          view |> element(menu_item(ctx.exchange)) |> render_click()
          assert_refused(view)
        end)

      assert log =~ "ProxyMonitor.HttpTab create_pipeline refused"
      assert pipelines(ctx.tenant) == []
    end
  end
end
