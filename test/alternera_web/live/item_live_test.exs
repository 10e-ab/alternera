defmodule AlterneraWeb.ItemLiveTest do
  @moduledoc """
  The Workbench's items as pages (`AlterneraWeb.ItemLive`): each kind that
  has an address draws the same module as its tab, with its buttons, and
  one the user may not read goes back to its list. What an item shows is
  tested with the Workbench (`workbench_*_item_test.exs`).
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.ItemLive
  alias AlterneraWeb.Live.Hooks.AssistantHook
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(ItemLive, :info)
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Item Page User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant}
  end

  defp exchange(tenant, attrs \\ %{}),
    do: create_http_exchange(tenant, Map.merge(%{url: "https://item.example.test/orders"}, attrs))

  defp test_execution(tenant, attrs \\ %{}) do
    test =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Item Page Spy",
        type: :spy,
        enabled: true,
        priority: 50,
        status_code: 200,
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}},
        assertions: %{
          "assertions" => [
            %{
              "id" => "assert-1",
              "type" => "response_body",
              "operator" => "equals",
              "value" => "old-value"
            }
          ],
          "groups" => []
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          test_id: test.id,
          execution_type: :spy,
          execution_result: :failure,
          match_type: :conditions,
          failure_reason: "Assertions failed",
          assertion_results: %{
            "passed_count" => 0,
            "failed_count" => 1,
            "assertions" => [
              %{
                "assertion_id" => "assert-1",
                "assertion_type" => "response_body",
                "operator" => "equals",
                "passed" => false,
                "expected" => "old-value",
                "actual" => "new-value",
                "reason" => "Response body does not match"
              }
            ]
          }
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp item(key), do: "#item-page #" <> Workbench.item_dom_id(key, :page)

  describe "the address" do
    test "every address is routed to the page of its type" do
      [a, b] = [Ecto.UUID.generate(), Ecto.UUID.generate()]

      keys = %{
        "exchange" => a,
        "trace" => a,
        "pipeline-executions" => a,
        "test-execution" => a,
        "flow-compare" => "#{a}:#{b}",
        "flow-compare-many" => "#{a}:#{b}",
        "release-compare" => "live..#{b}",
        "schema-history" => "#{a}:#{b}",
        "api-definition-history" => "#{a}:#{b}"
      }

      for {type, id} <- keys do
        %URI{path: path} = URI.parse(Workbench.item_path("#{type}:#{id}"))

        assert %{phoenix_live_view: {ItemLive, action, _opts, _extra}} =
                 Phoenix.Router.route_info(AlterneraWeb.Router, "GET", path, "localhost")

        assert Atom.to_string(action) == type
      end
    end

    test "a parameter that is no id of the item's goes to its list", ctx do
      capture_log(fn ->
        for path <- [
              "/pipelines/releases/compare",
              "/pipelines/releases/compare?from[]=live&to=saved",
              "/exchanges/#{Ecto.UUID.generate()}/compare-many"
            ] do
          assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} =
                   live(ctx.conn, path)

          assert message =~ "That comparison could not be opened"
        end
      end)
    end
  end

  describe "an exchange" do
    test "is drawn by the tab's own module, with ids of the page's", ctx do
      exchange = exchange(ctx.tenant)
      key = "exchange:#{exchange.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

      assert has_element?(view, "#item-page-title", "https://item.example.test/orders")
      assert has_element?(view, item(key))
      refute has_element?(view, "#item-page [id^='p0-']")
      assert has_element?(view, "#item-page-open-in-workbench[data-workbench-open='#{key}']")
    end

    test "shows the same content as its tab", ctx do
      exchange = exchange(ctx.tenant)
      key = "exchange:#{exchange.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

      {:ok, tab, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})
      render_hook(tab, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(tab, "open", %{"item" => key})

      text = fn view, place ->
        view
        |> element("#" <> Workbench.item_dom_id(key, place))
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.split()
      end

      assert text.(view, :page) == text.(tab, 0)
    end

    test "is what the assistant is told is in front", ctx do
      exchange = exchange(ctx.tenant)
      key = "exchange:#{exchange.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))
      socket = :sys.get_state(view.pid).socket

      assert AssistantHook.page_context(socket).workbench_tab == key
    end

    test "of another tenant, gone or no id goes to the monitor with a message", ctx do
      foreign = exchange(create_tenant())

      log =
        capture_log(fn ->
          for id <- [foreign.id, Ecto.UUID.generate(), "not-a-uuid"] do
            assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
                     live(ctx.conn, "/exchanges/#{id}")

            assert to == "/monitor?monitor_tab=http&tenant_id=#{ctx.tenant.id}"
            assert flash["error"] =~ "That exchange could not be opened"
          end
        end)

      assert log =~ ~s([ItemLive] Could not open "exchange:#{foreign.id}")
    end
  end

  describe "a trace" do
    test "lists its members, and a member opens in the Workbench", ctx do
      root = exchange(ctx.tenant)
      child = exchange(ctx.tenant, %{parent_exchange_id: root.id, trace_id: root.id})
      key = "trace:#{root.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

      assert has_element?(view, "#item-page-title", "Trace")

      view
      |> element("#item-page [phx-click='show_parent_exchange'][phx-value-id='#{child.id}']")
      |> render_click()

      item = "exchange:#{child.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end
  end

  describe "pipeline executions" do
    test "are listed", ctx do
      pipeline =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Item Page Pipeline",
          host_pattern: "item.example.test",
          priority: 10
        })

      exchange = exchange(ctx.tenant, %{applied_pipeline_ids: [pipeline.id]})

      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        method: "GET",
        original_url: "https://item.example.test/old",
        transformed_url: "https://item.example.test/orders",
        conditions_matched: true,
        summary: %{"steps" => []},
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

      key = "pipeline-executions:#{exchange.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

      assert has_element?(view, item(key), "Item Page Pipeline")
      assert has_element?(view, "#item-page-actions #workbench-pipeline-executions-edit-page")
    end

    test "say that pipelines are off when they are", ctx do
      exchange = exchange(ctx.tenant)
      {:ok, _tenant} = TenantFeatures.put(ctx.tenant, :pipelines, false, SystemActor.new())

      assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} =
               live(ctx.conn, Workbench.item_path("pipeline-executions:#{exchange.id}"))

      assert message =~ "turned off for this tenant"
    end
  end

  describe "a test execution" do
    test "keeps what its component changes", ctx do
      execution = test_execution(ctx.tenant)
      key = "test-execution:#{execution.id}"
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path(key))

      view |> element("#page-wb-execution-assertion-assert-1-update") |> render_click()

      assert has_element?(view, item(key), "passes now")
      refute has_element?(view, "#page-wb-execution-assertion-assert-1-update")
    end

    # Without a Workbench in the test the request is the event its hook holds.
    test "opens its exchange in the Workbench", ctx do
      exchange = exchange(ctx.tenant)
      execution = test_execution(ctx.tenant, %{http_exchange_id: exchange.id})
      {:ok, view, _html} = live(ctx.conn, Workbench.item_path("test-execution:#{execution.id}"))

      view |> element("#workbench-test-execution-view-exchange-page") |> render_click()

      item = "exchange:#{exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end
  end
end
