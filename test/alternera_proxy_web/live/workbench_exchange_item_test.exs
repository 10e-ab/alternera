defmodule AlterneraProxyWeb.WorkbenchExchangeItemTest do
  @moduledoc """
  The exchange viewer (`Workbench.ExchangeItem`, `"exchange:<id>"`): its
  label, heading and refusals, its details with masking and peek, its
  footer (Show trace, Show in Search, Replay over the Workbench), a reload,
  and the places it opens from with the Workbench on: a test execution's
  View Exchange, a trace member's Open, the Pipeline Executions item's
  Show, the editors' Linked Exchange Show and the pipeline preview's View
  Exchange, and the Tests page's Executions row. With the Workbench off
  the editors offer no Show and the Executions row's View Exchange still
  goes to Search.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # async: false — the Workbench's process reads the application-wide
  # settings cache (the tenant's mask lists must be in the global one), and
  # editing sessions run under the application's supervisor.
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  @mask AlterneraProxy.Settings.default_mask_value()
  @bearer "Bearer wb-exchange-sekrit"

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant =
      create_tenant(%{
        name: "WB exchange #{System.unique_integer([:positive])}",
        mask_headers: ["authorization"],
        mask_query_params: ["token"]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    exchange =
      create_http_exchange(tenant, %{
        method: "GET",
        url: "https://wbexchange.example.test/erp-sapi/v1/parts/100000001?token=tok-1",
        request_headers: %{"Authorization" => @bearer, "X-Visible" => "shown-header"},
        query_params: %{"token" => "tok-1"}
      })

    on_exit(fn -> stop_sessions(tenant) end)

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin, exchange: exchange}
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(AlterneraProxy.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => nil
    })

    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp attribute(view, selector, name) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp query(href), do: href |> URI.parse() |> Map.get(:query) |> URI.decode_query()

  defp await(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp key(exchange), do: "exchange:#{exchange.id}"

  describe "the exchange item" do
    test "opens with the method and path as its label and the URL as its heading",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))

      assert tab_keys(view) == [key(ctx.exchange)]

      assert has_element?(
               view,
               "#workbench-tab-0-select",
               "GET /erp-sapi/v1/parts/100000001"
             )

      heading = "GET https://wbexchange.example.test/erp-sapi/v1/parts/100000001"
      assert attribute(view, "#workbench-tab-0-select", "title") == heading
      assert has_element?(view, "#workbench-modal-title", heading)
      # The query, which masking may hide, is in neither.
      refute render(view) =~ "tok-1"

      item = "#" <> Workbench.item_dom_id(key(ctx.exchange))
      assert has_element?(view, "#{item} #p0-wb-exchange-copy-exchange-id-#{ctx.exchange.id}")
      # A lone viewer is centred.
      refute has_element?(view, "#workbench-modal-row[data-modal-pinned]")
    end

    test "one of another tenant, or no exchange, opens nothing and is logged",
         %{conn: conn} = ctx do
      foreign = create_http_exchange(create_tenant(), %{url: "https://other.example.test/x"})
      view = mount_workbench(conn)

      log =
        capture_log(fn ->
          open(view, key(foreign))
          open(view, "exchange:#{Ecto.UUID.generate()}")
          open(view, "exchange:not-a-uuid")
        end)

      assert log =~
               ~s(Could not open "exchange:#{foreign.id}": not readable in tenant #{ctx.tenant.id})

      assert log =~ "not a Workbench item"
      refute has_element?(view, "#workbench-modal")
    end

    test "draws a masked header masked, and peeking shows it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      html = open(view, key(ctx.exchange))

      refute html =~ @bearer
      assert html =~ @mask
      assert html =~ "shown-header"

      ref = MaskingFixtures.ref("http", ctx.exchange, "request_header", "Authorization")
      button = "[data-peek][phx-value-row='#{ref}']"
      assert has_element?(view, button)

      view |> element(button) |> render_click()
      assert_push_event(view, "peek_value", %{ref: ^ref, shown: true, text: @bearer})
    end

    test "has no table actions and no Replay in its row menu", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))
      menu = "#actions_dropdown_p0-wb-exchange-detail_#{ctx.exchange.id}"

      assert has_element?(view, "#{menu} button[phx-click='create_mock']")
      refute has_element?(view, "#{menu} button[phx-click='replay_exchange']")
      refute has_element?(view, "#{menu} button[phx-click='add_host_to_ignore']")
      refute has_element?(view, "[phx-click='add_filter']")
    end

    test "Show trace is offered only in a trace of two or more, and opens it after",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))
      refute has_element?(view, "#workbench-exchange-show-trace")

      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbexchange.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id
        })

      open(view, key(child))
      assert has_element?(view, "#workbench-exchange-show-trace", "Show trace (2)")
      view |> element("#workbench-exchange-show-trace") |> render_click()

      assert tab_keys(view) == [key(ctx.exchange), key(child), "trace:#{child.id}"]
    end

    test "Show in Search moves the page behind to Search and minimises", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))
      view |> element("#workbench-exchange-show-in-search") |> render_click()

      assert_push_event(view, "workbench:navigate", %{href: href})
      assert URI.parse(href).path == "/search"
      assert query(href) == %{"exchange_id" => ctx.exchange.id, "tenant_id" => ctx.tenant.id}
      assert has_element?(view, "#workbench-pill")
    end

    test "Replay opens the Replay dialog over the Workbench", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.exchange))
      assert has_element?(view, "#workbench-modal[phx-window-keydown='close_selected']")

      view |> element("#workbench-exchange-replay") |> render_click()

      assert has_element?(view, "#workbench #workbench-replay-modal-dialog")
      assert has_element?(view, "#workbench-replay-modal-form")
      # The recorded Authorization stays masked in the dialog too.
      refute render(view) =~ @bearer
      # Escape is the dialog's while it is open.
      refute has_element?(view, "#workbench-modal[phx-window-keydown]")

      view |> element("#workbench-replay-modal-dialog-backdrop") |> render_click()

      refute has_element?(view, "#workbench-replay-modal-dialog")
      assert has_element?(view, "#workbench-modal[phx-window-keydown='close_selected']")
      assert tab_keys(view) == [key(ctx.exchange)]
    end

    test "Replay is not offered to a role that may not create tests", %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = mount_workbench(log_in_user(conn, viewer))
      open(view, key(ctx.exchange))

      assert has_element?(view, "#workbench-exchange-show-in-search")
      refute has_element?(view, "#workbench-exchange-replay")
    end

    test "a reload restores it", %{conn: conn} = ctx do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/tests",
        "stored" => %{
          "items" => [%{"key" => key(ctx.exchange), "tenant_id" => ctx.tenant.id}],
          "selected" => key(ctx.exchange),
          "minimised" => false
        }
      })

      assert tab_keys(view) == [key(ctx.exchange)]
      assert has_element?(view, "#workbench-exchange-show-in-search")
    end
  end

  describe "where it opens from, with the Workbench on" do
    test "a test execution's View Exchange opens it after the execution", %{conn: conn} = ctx do
      execution = create_execution(ctx.tenant, create_test(ctx.tenant), ctx.exchange)

      view = mount_workbench(conn)
      open(view, "test-execution:#{execution.id}")
      view |> element("#workbench-test-execution-view-exchange") |> render_click()

      assert tab_keys(view) == ["test-execution:#{execution.id}", key(ctx.exchange)]
      refute has_element?(view, "#workbench-pill")
    end

    test "a trace member's Open opens the member after the trace", %{conn: conn} = ctx do
      child =
        create_http_exchange(ctx.tenant, %{
          url: "https://wbexchange.example.test/child",
          parent_exchange_id: ctx.exchange.id,
          trace_id: ctx.exchange.id
        })

      view = mount_workbench(conn)
      open(view, "trace:#{ctx.exchange.id}")
      view |> element("#p0-trace-modal-open-#{child.id}") |> render_click()

      assert tab_keys(view) == ["trace:#{ctx.exchange.id}", key(child)]
      refute_push_event(view, "workbench:navigate", %{})
    end

    test "the Pipeline Executions item's Exchange ID has a Show", %{conn: conn} = ctx do
      pipeline = create_pipeline(ctx.tenant)
      record_pipeline_execution(ctx.tenant, pipeline, ctx.exchange)

      view = mount_workbench(conn)
      open(view, "pipeline-executions:#{ctx.exchange.id}")
      show = "#p0-wb-pipeline-executions-exchange-show"

      assert attribute(view, show, "data-workbench-open") == key(ctx.exchange)
      href = attribute(view, show, "href")
      assert URI.parse(href).path == "/search"
      assert query(href) == %{"exchange_id" => ctx.exchange.id, "tenant_id" => ctx.tenant.id}
    end

    test "the test editor's Linked Exchange has a Show", %{conn: conn} = ctx do
      test_record = create_test(ctx.tenant, %{created_from_request_id: ctx.exchange.id})

      view = mount_workbench(conn)
      open(view, "test:#{test_record.id}")

      assert attribute(view, "#p0-test-linked-exchange-show", "data-workbench-open") ==
               key(ctx.exchange)
    end

    test "the pipeline editor's Connected Exchange and preview open it", %{conn: conn} = ctx do
      pipeline = create_pipeline(ctx.tenant, %{source_exchange_id: ctx.exchange.id})

      view = mount_workbench(conn)
      open(view, "pipeline:#{pipeline.id}")

      assert attribute(view, "#p0-pipeline-linked-exchange-show", "data-workbench-open") ==
               key(ctx.exchange)

      await(fn -> has_element?(view, "#p0-pipeline-preview-view-exchange") end)

      assert attribute(view, "#p0-pipeline-preview-view-exchange", "data-workbench-open") ==
               key(ctx.exchange)
    end
  end

  describe "with the Workbench off" do
    setup do
      set_feature_flag(:workbench_enabled, false)
      :ok
    end

    test "the Executions row's View Exchange still goes to Search", %{conn: conn} = ctx do
      execution = create_execution(ctx.tenant, create_test(ctx.tenant), ctx.exchange)

      {:ok, view, _html} = live(conn, "/tests?tests_tab=executions")
      await(fn -> render(view) =~ ~s(data-row-id="#{execution.id}") end)

      view
      |> element(~s([data-row-id="#{execution.id}"] div.main-row-content))
      |> render_click()

      link = "#execution-view-exchange-#{execution.id}"
      assert attribute(view, link, "href") == "/search?exchange_id=#{ctx.exchange.id}"
      assert attribute(view, link, "data-workbench-open") == key(ctx.exchange)
    end

    test "the test editor's Linked Exchange offers no Show", %{conn: conn} = ctx do
      test_record = create_test(ctx.tenant, %{created_from_request_id: ctx.exchange.id})

      {:ok, view, _html} = live(conn, "/tests/#{test_record.id}/edit")

      await(fn -> has_element?(view, "#copy-exchange-id-#{ctx.exchange.id}") end)
      refute has_element?(view, "#p0-test-linked-exchange-show")
    end
  end

  defp create_test(tenant, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "WB exchange mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{
            "0" => %{"type" => "method", "value" => "GET"},
            "1" => %{"type" => "path", "pattern" => "/api/wbx", "operator" => "matches"}
          }
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_execution(tenant, test_record, exchange) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test_record.id,
        http_exchange_id: exchange.id,
        execution_type: :mock,
        execution_result: :success,
        match_type: :conditions,
        triggered_by: :manual
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "WB exchange pipeline #{System.unique_integer([:positive])}",
          host_pattern: "wbexchange.example.test",
          priority: 50,
          before: [],
          implementation: [%{"id" => "next", "plugin" => "continue"}],
          after: []
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp record_pipeline_execution(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => []},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end
end
