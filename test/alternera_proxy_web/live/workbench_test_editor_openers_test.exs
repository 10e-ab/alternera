defmodule AlterneraProxyWeb.WorkbenchTestEditorOpenersTest do
  @moduledoc """
  Where the test editor opens from with the Workbench on (step 3 of
  `docs/WORKBENCH_DESIGN.md`): the Tests page's Edit and New, the
  `/tests/:id/edit` and `/tests/new` routes (which then show the list), the
  test execution item's Edit Test, an exchange's Edit test links, Create
  test from an exchange (the monitor, Search, the trace item) and the
  Executions tab's Edit Test. Each opens a tab; the page behind stays. The
  Workbench is not connected in a page test, so each request waits for it
  as the `workbench:open` event the hook holds.

  With the feature off the pages behave as before (`tests_live/`,
  `create_test_from_exchange_needs_test_admin_test.exs`, …); two of those
  are checked here too. Last, the Tests list follows a save made in the
  Workbench.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and the Tests list hears test writes on the tenant's topic.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.Components.HttpExchangeComponents
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "WB openers #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    mock = create_mock(tenant, "Opened mock")

    exchange =
      create_http_exchange(tenant, %{
        url: "https://wbedit.example.test/orders/7",
        response_storage_type: :inline_text,
        response_text_body: ~s({"order": 7}),
        response_body_size: 12,
        response_content_type: "application/json"
      })

    on_exit(fn -> stop_sessions(tenant) end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, mock: mock, exchange: exchange}
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "#{name} #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      host_pattern: "opened.example.com",
      response_text_body: ~s({"ok":true}),
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(AlterneraProxy.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
  end

  defp params(path),
    do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  defp new_key(exchange, type),
    do: "test:new?" <> URI.encode_query(%{"from_exchange" => exchange.id, "type" => type})

  defp menu_item(exchange, event, prefix \\ ""),
    do: "#actions_dropdown_#{prefix}detail_#{exchange.id} button[phx-click='#{event}']"

  # The Edit of a row's actions menu in the list's table view.
  defp edit_from_list(view, test) do
    view |> element(~s([data-row-id="#{test.id}"] .main-row-content)) |> render_click()

    view
    |> element(~s(#actions_dropdown_#{test.id} button[phx-click="edit_test"]))
    |> render_click()
  end

  defp await(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp open_monitor_row(conn, exchange) do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    view
    |> element("[data-row-id='#{exchange.id}'] .main-row-content")
    |> render_click()

    view
  end

  defp open_search_row(conn, exchange) do
    {:ok, view, _html} = live(conn, "/search?url=wbedit.example.test&time_range=1440")
    render_async(view, 5_000)
    await(fn -> render(view) =~ ~s(data-row-id="#{exchange.id}") end)
    render_click(view, "toggle_expand", %{"id" => exchange.id})
    await(fn -> has_element?(view, "#actions_dropdown_detail_#{exchange.id}") end)
    view
  end

  describe "with the Workbench on" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

    test "the Tests list's Edit opens the tab", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      edit_from_list(view, ctx.mock)

      item = "test:#{ctx.mock.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
      refute has_element?(view, "#p0-test-editor-form")
    end

    test "the Tests list's New Mock and New Spy open a new test's tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#new-test-menu-mock") |> render_click()
      assert_push_event(view, "workbench:open", %{item: "test:new?type=mock"})

      view |> element("#new-test-menu-spy") |> render_click()
      assert_push_event(view, "workbench:open", %{item: "test:new?type=spy"})
      refute has_element?(view, "#p0-test-editor-form")
    end

    test "/tests/:id/edit opens the tab and shows the list with its parameters",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(conn, "/tests/#{ctx.mock.id}/edit?tests_name=Opened&return_to=%2Fmonitor")

      item = "test:#{ctx.mock.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})

      path = assert_patch(view)
      assert URI.parse(path).path == "/tests"
      assert params(path)["tests_name"] == "Opened"
      refute Map.has_key?(params(path), "return_to")
      refute has_element?(view, "#p0-test-editor-form")
    end

    test "/tests/new opens a new test's tab with its seed and shows the list",
         %{conn: conn} = ctx do
      {:ok, view, _html} =
        live(conn, "/tests/new?type=spy&from_exchange=#{ctx.exchange.id}&return_to=%2Fmonitor")

      item = new_key(ctx.exchange, "spy")
      assert_push_event(view, "workbench:open", %{item: ^item})

      path = assert_patch(view)
      assert URI.parse(path).path == "/tests"
      refute Map.has_key?(params(path), "from_exchange")
      refute Map.has_key?(params(path), "type")
      refute has_element?(view, "#p0-test-editor-form")
    end

    test "Create Mock in the monitor's row menu opens a new test's tab", %{conn: conn} = ctx do
      view = open_monitor_row(conn, ctx.exchange)
      view |> element(menu_item(ctx.exchange, "create_mock")) |> render_click()

      item = new_key(ctx.exchange, "mock")
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "Create Spy in Search's row menu opens a new test's tab", %{conn: conn} = ctx do
      view = open_search_row(conn, ctx.exchange)
      view |> element(menu_item(ctx.exchange, "create_assertion")) |> render_click()

      item = new_key(ctx.exchange, "spy")
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "Create Mock in a trace tab's member opens a new test's tab after it",
         %{conn: conn} = ctx do
      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbedit.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id,
          response_storage_type: :inline_text,
          response_text_body: ~s({"child": 1}),
          response_body_size: 11,
          response_content_type: "application/json"
        })

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "trace:#{ctx.exchange.id}"})
      view |> element("#p0-trace-modal-toggle-#{child.id}") |> render_click()
      view |> element(menu_item(child, "create_mock", "p0-trace-modal-")) |> render_click()

      [trace, new] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
        |> LazyHTML.attribute("data-workbench-tab")

      assert trace == "trace:#{ctx.exchange.id}"
      assert new =~ ~r/^test:new:/
      assert has_element?(view, "#p0-test-editor-form")
      refute has_element?(view, "#workbench-state[data-state=\'minimised\']")
    end

    test "the Tests list follows a save made in the Workbench", %{conn: conn} = ctx do
      {:ok, page, _html} = live(conn, "/tests?tests_view=table")
      refute render(page) =~ "Saved in the Workbench"

      {:ok, workbench, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(workbench, "init", %{"url" => "http://localhost/tests", "stored" => nil})
      render_hook(workbench, "open", %{"item" => "test:#{ctx.mock.id}"})

      workbench
      |> form("#p0-test-editor-form", %{"test" => %{"name" => "Saved in the Workbench"}})
      |> render_submit()

      await(fn -> render(page) =~ "Saved in the Workbench" end)
    end
  end

  describe "with or without the Workbench" do
    test "an exchange's Edit test link names the editor's tab", %{conn: conn} = ctx do
      _ = conn

      execution =
        TestExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            test_id: ctx.mock.id,
            http_exchange_id: ctx.exchange.id,
            execution_type: :mock,
            execution_result: :success,
            match_type: :conditions,
            triggered_by: :manual
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      html =
        render_component(&HttpExchangeComponents.test_execution_details/1,
          test_executed: true,
          test_id: ctx.mock.id,
          test_execution_id: execution.id,
          exchange_id: ctx.exchange.id,
          tenant_id: ctx.tenant.id,
          return_to: "/monitor"
        )

      [opens] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#edit-test-#{ctx.mock.id}")
        |> LazyHTML.attribute("data-workbench-open")

      assert opens == "test:#{ctx.mock.id}"
    end

    test "the Executions tab's Edit Test names the editor's tab", %{conn: conn} = ctx do
      execution =
        TestExecution
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            test_id: ctx.mock.id,
            http_exchange_id: ctx.exchange.id,
            execution_type: :mock,
            execution_result: :success,
            match_type: :conditions,
            triggered_by: :manual
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")
      await(fn -> render(view) =~ ~s(data-row-id="#{execution.id}") end)

      view
      |> element(~s([data-row-id="#{execution.id}"] div.main-row-content))
      |> render_click()

      assert has_element?(
               view,
               "#execution-edit-test-#{execution.id}[data-workbench-open='test:#{ctx.mock.id}?run=#{execution.id}']"
             )
    end
  end

  describe "with the Workbench off" do
    test "the Tests list's Edit goes to the editor route", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      edit_from_list(view, ctx.mock)
      {to, _flash} = assert_redirect(view)

      assert URI.parse(to).path == "/tests/#{ctx.mock.id}/edit"
    end

    test "Create Mock in the monitor goes to /tests/new", %{conn: conn} = ctx do
      view = open_monitor_row(conn, ctx.exchange)

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element(menu_item(ctx.exchange, "create_mock")) |> render_click()

      assert URI.parse(to).path == "/tests/new"
      assert params(to)["from_exchange"] == ctx.exchange.id
    end
  end
end
