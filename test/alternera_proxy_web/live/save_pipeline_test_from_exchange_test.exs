defmodule AlterneraProxyWeb.SavePipelineTestFromExchangeTest do
  @moduledoc """
  Spec 067 S3 (T032, T035): **Save as pipeline test** in the row menu of
  an exchange a pipeline ran on, in the monitor's HTTP tab, on Search and
  in a Workbench exchange tab.
  One pipeline: saved at once, with a notice linking to the test in its
  flow's Tests. Two (a
  wrapper and the endpoint inside it): a dialog lists them, the endpoint
  preselected. A log viewer gets no such item; an exchange no pipeline
  applied to gets none either.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest

  @notify_timeout 5_000
  @search "/search?url=parts.example&time_range=1440"

  setup do
    for module <- [AlterneraProxyWeb.Components.SavePipelineTest] do
      Logger.put_module_level(module, :warning)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    {:ok, tenant: tenant}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  # The notice's link: the saved test, picked in its pipeline's flow.
  defp test_link(tenant, pipeline) do
    [test] = tests_of(tenant)

    "/pipelines/#{pipeline.id}/flow?" <>
      URI.encode_query([
        {"tenant_id", tenant.id},
        {"pipeline_tab", "tests"},
        {"pipeline_test", test.id}
      ])
  end

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp exchange(tenant, applied, attrs \\ %{}) do
    ListFixtures.create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "http://parts.example/parts/1",
          direction: :reverse,
          request_headers: %{"accept" => "application/json"},
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: Enum.map(applied, & &1.id),
          response_headers: %{"content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"100000001D"}),
          response_body_size: 23
        },
        attrs
      )
    )
  end

  defp tests_of(tenant) do
    Ash.read!(PipelineTest, tenant: tenant.id, authorize?: false)
  end

  defp item(exchange),
    do: "#actions_dropdown_detail_#{exchange.id} button[phx-click='create_pipeline_test']"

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
    {:ok, view, _html} = live(conn, @search)
    render_async(view, 5_000)
    wait_until(fn -> render(view) =~ "data-row-id=\"#{exchange.id}\"" end)
    render_click(view, "toggle_expand", %{"id" => exchange.id})
    wait_until(fn -> has_element?(view, "#actions_dropdown_detail_#{exchange.id}") end)
    view
  end

  # The exchange as a Workbench tab (`Workbench.ExchangeItem`), whose
  # details send the menu's events to the tab, not to a page.
  defp open_workbench_exchange(conn, exchange) do
    set_feature_flag(:workbench_enabled, true)
    {:ok, view, _html} = live_isolated(conn, AlterneraProxyWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => nil
    })

    render_hook(view, "open", %{"item" => "exchange:#{exchange.id}"})
    view
  end

  defp workbench_item(exchange),
    do:
      "[data-workbench-item='exchange:#{exchange.id}'] " <>
        "button[phx-click='create_pipeline_test']"

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  describe "one pipeline ran on the exchange" do
    setup %{conn: conn, tenant: tenant} do
      pipeline = add_pipeline(tenant, %{})

      {:ok,
       conn: sign_in(conn, tenant, "test_admin"),
       pipeline: pipeline,
       exchange: exchange(tenant, [pipeline])}
    end

    test "the monitor saves it at once and links to the pipeline's tests", ctx do
      view = open_monitor_row(ctx.conn, ctx.exchange)

      view |> element(item(ctx.exchange)) |> render_click()

      assert_push_event(
        view,
        "notification",
        %{type: "success", message: message, link: link},
        @notify_timeout
      )

      assert message =~ ctx.pipeline.name
      assert link == test_link(ctx.tenant, ctx.pipeline)
      assert [%{pipeline_id: owner}] = tests_of(ctx.tenant)
      assert owner == ctx.pipeline.id
      refute has_element?(view, "#pipeline-test-owner-modal")
    end

    test "an answer recorded only in part is saved with a warning that says so", ctx do
      cut =
        exchange(ctx.tenant, [ctx.pipeline], %{
          response_text_body: ~s({"partNo":"5000),
          response_body_size: 210_000,
          response_is_truncated: true
        })

      view = open_monitor_row(ctx.conn, cut)
      view |> element(item(cut)) |> render_click()

      assert_push_event(
        view,
        "notification",
        %{type: "warning", message: message, link: link},
        @notify_timeout
      )

      assert message =~ "Saved test"
      assert message =~ "kept only part of the upstream's answer"
      assert link == test_link(ctx.tenant, ctx.pipeline)
      assert [_test] = tests_of(ctx.tenant)
    end

    test "Search saves it at once", ctx do
      view = open_search_row(ctx.conn, ctx.exchange)

      view |> element(item(ctx.exchange)) |> render_click()

      assert_push_event(view, "notification", %{type: "success", link: link}, @notify_timeout)
      assert link == test_link(ctx.tenant, ctx.pipeline)
      assert [_test] = tests_of(ctx.tenant)
    end

    test "a Workbench exchange tab saves it at once", ctx do
      view = open_workbench_exchange(ctx.conn, ctx.exchange)

      view |> element(workbench_item(ctx.exchange)) |> render_click()

      assert_push_event(view, "notification", %{type: "success", link: link}, @notify_timeout)
      assert link == "/pipelines/#{ctx.pipeline.id}/flow?pipeline_tab=tests"
      assert [%{pipeline_id: owner}] = tests_of(ctx.tenant)
      assert owner == ctx.pipeline.id
    end

    test "a refusal is shown as an error", ctx do
      Ash.destroy!(ctx.pipeline, authorize?: false, tenant: ctx.tenant.id)
      view = open_monitor_row(ctx.conn, ctx.exchange)

      ExUnit.CaptureLog.capture_log(fn ->
        view |> element(item(ctx.exchange)) |> render_click()
        assert_push_event(view, "notification", %{type: "error"}, @notify_timeout)
      end)

      assert tests_of(ctx.tenant) == []
    end
  end

  describe "a wrapper and an endpoint ran on the exchange" do
    setup %{conn: conn, tenant: tenant} do
      wrapper =
        add_pipeline(tenant, %{
          name: "wrapper",
          priority: 50,
          implementation: [%{"id" => "continue", "type" => "continue"}]
        })

      endpoint = add_pipeline(tenant, %{name: "endpoint"})

      {:ok,
       conn: sign_in(conn, tenant, "tenant_admin"),
       wrapper: wrapper,
       endpoint: endpoint,
       exchange: exchange(tenant, [wrapper, endpoint])}
    end

    test "the monitor asks for the owner, the endpoint preselected", ctx do
      view = open_monitor_row(ctx.conn, ctx.exchange)

      view |> element(item(ctx.exchange)) |> render_click()

      assert has_element?(view, "#pipeline-test-owner-modal")
      assert has_element?(view, "#pipeline-test-owner-#{ctx.endpoint.id}[checked]")
      refute has_element?(view, "#pipeline-test-owner-#{ctx.wrapper.id}[checked]")
      assert tests_of(ctx.tenant) == []

      view
      |> form("#pipeline-test-owner-form", %{"owner_id" => ctx.endpoint.id})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success", link: link}, @notify_timeout)
      assert link == test_link(ctx.tenant, ctx.endpoint)
      refute has_element?(view, "#pipeline-test-owner-modal")
      assert [%{pipeline_id: owner}] = tests_of(ctx.tenant)
      assert owner == ctx.endpoint.id
    end

    test "a Workbench exchange tab asks for the owner too", ctx do
      view = open_workbench_exchange(ctx.conn, ctx.exchange)

      view |> element(workbench_item(ctx.exchange)) |> render_click()
      assert has_element?(view, "#pipeline-test-owner-#{ctx.endpoint.id}[checked]")

      view |> element("#pipeline-test-owner-cancel") |> render_click()
      refute has_element?(view, "#pipeline-test-owner-modal")
      assert tests_of(ctx.tenant) == []

      view |> element(workbench_item(ctx.exchange)) |> render_click()

      view
      |> form("#pipeline-test-owner-form", %{"owner_id" => ctx.endpoint.id})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success", link: link}, @notify_timeout)
      assert link == "/pipelines/#{ctx.endpoint.id}/flow?pipeline_tab=tests"
      assert [%{pipeline_id: owner}] = tests_of(ctx.tenant)
      assert owner == ctx.endpoint.id
    end

    test "Search asks for the owner too, and Cancel saves nothing", ctx do
      view = open_search_row(ctx.conn, ctx.exchange)

      view |> element(item(ctx.exchange)) |> render_click()
      assert has_element?(view, "#pipeline-test-owner-#{ctx.endpoint.id}[checked]")

      view |> element("#pipeline-test-owner-cancel") |> render_click()
      refute has_element?(view, "#pipeline-test-owner-modal")
      assert tests_of(ctx.tenant) == []

      view |> element(item(ctx.exchange)) |> render_click()

      view
      |> form("#pipeline-test-owner-form", %{"owner_id" => ctx.endpoint.id})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
      assert [_test] = tests_of(ctx.tenant)
    end
  end

  test "a log viewer gets no Save as pipeline test", %{conn: conn, tenant: tenant} do
    pipeline = add_pipeline(tenant, %{})
    exchange = exchange(tenant, [pipeline])
    view = open_monitor_row(sign_in(conn, tenant, "log_viewer"), exchange)

    refute has_element?(view, item(exchange))
    refute has_element?(view, "[phx-click='create_pipeline_test']")
  end

  test "an exchange no pipeline applied to offers no Save as pipeline test",
       %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant, [])
    view = open_monitor_row(sign_in(conn, tenant, "tenant_admin"), exchange)

    assert has_element?(view, "#actions_dropdown_detail_#{exchange.id} [phx-click='create_mock']")
    refute has_element?(view, item(exchange))
  end
end
