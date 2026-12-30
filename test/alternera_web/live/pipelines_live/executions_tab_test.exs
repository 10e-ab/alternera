defmodule AlterneraWeb.PipelinesLive.ExecutionsTabTest do
  @moduledoc """
  Coverage for the Executions tab on the Pipelines page:

    * Tab bar renders with Pipelines | Executions, Pipelines is the default tab.
    * `?pipelines_tab=executions` shows the executions view and hides the pipelines view.
    * Clicking the Executions tab patches `pipelines_tab=executions` into the URL.
    * `pipelines_exchange_id` deep links pre-fill the exchange filter.
    * The Refresh button (#pipeline-executions-refresh) reloads without crashing.
    * Old `monitor_tab=applied_pipelines` deep links redirect here.
    * The Client column, and an expanded row's client and usage plan.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "R1",
      host_pattern: "a.example.com",
      priority: 10
    })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "default view shows the Pipelines tab with tab navigation", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    render_async(view, 5_000)

    assert has_element?(view, "#pipelines-tabs")
    assert has_element?(view, "#pipelines-filter-form")
    refute has_element?(view, "#pipeline-executions-tab")
  end

  test "pipelines_tab=executions shows the executions view and hides the pipelines view", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    html = render_async(view, 5_000)

    assert has_element?(view, "#pipeline-executions-tab")
    assert has_element?(view, "#pipeline-executions-filter-form")
    assert has_element?(view, "#pipeline-executions-refresh")
    refute has_element?(view, "#pipelines-filter-form")
    assert html =~ "No pipeline executions to display"
  end

  test "switching to the Executions tab patches pipelines_tab into the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    render_async(view, 5_000)

    view
    |> element("#pipelines-tabs button[phx-value-tab='executions']")
    |> render_click()

    path = assert_patch(view)
    assert path =~ "pipelines_tab=executions"
    assert has_element?(view, "#pipeline-executions-tab")
  end

  test "switching back to the Pipelines tab drops pipelines_tab from the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    render_async(view, 5_000)

    view
    |> element("#pipelines-tabs button[phx-value-tab='pipelines']")
    |> render_click()

    path = assert_patch(view)
    refute path =~ "pipelines_tab"
    assert has_element?(view, "#pipelines-filter-form")
    refute has_element?(view, "#pipeline-executions-tab")
  end

  test "pipelines_exchange_id deep link pre-fills the exchange filter", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_exchange_id=#{exchange_id}")

    assert has_element?(
             view,
             "#pipeline-executions-filter-form input[name='pipelines_filters[exchange_id]'][value='#{exchange_id}']"
           )
  end

  test "Refresh button reloads the executions list", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    render_async(view, 5_000)

    view
    |> element("#pipeline-executions-refresh")
    |> render_click()

    assert has_element?(view, "#pipeline-executions-tab")
  end

  test "old monitor applied_pipelines deep links redirect to the executions tab", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    assert {:error, {:live_redirect, %{to: to}}} =
             live(
               conn,
               "/monitor?monitor_tab=applied_pipelines&pipelines_exchange_id=#{exchange_id}"
             )

    assert to =~ "/pipelines?"
    assert to =~ "pipelines_tab=executions"
    assert to =~ "pipelines_exchange_id=#{exchange_id}"
  end

  test "the monitor no longer offers a tab of pipeline executions", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")
    html = render_async(view, 5_000)

    assert has_element?(view, "#monitor-tabs")
    refute html =~ "Applied Rules"
  end

  test "the Client column names the exchange's client, and the details its plan", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      insert_pipeline(%{tenant_id: tenant.id, name: "Client demo", host_pattern: "c.test"})

    plan =
      Alternera.Accounts.UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Gold partners", rate_requests: 10, rate_per_seconds: 1},
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false)

    signed_in =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "https://c.test/orders",
        client_ref: "client:0192f3a0-0000-7000-8000-000000000001",
        client_name: "Partner A",
        usage_plan_id: plan.id
      })

    anonymous =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "https://c.test/public"
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")

    assert view
           |> element("#pipeline-executions-stream [data-row-id='#{signed_in.id}']")
           |> render() =~
             "Partner A"

    refute view
           |> element("#pipeline-executions-stream [data-row-id='#{anonymous.id}']")
           |> render() =~
             "Partner A"

    view
    |> element("#pipeline-executions-stream [data-row-id='#{signed_in.id}'] [phx-value-id]")
    |> render_click()

    client = view |> element("#execution-client-#{signed_in.id}-content") |> render()
    assert client =~ "Partner A"
    assert client =~ "Gold partners"
  end

  test "triggered runs are listed under Started by Trigger, kept out of Traffic", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      insert_pipeline(%{tenant_id: tenant.id, name: "Consumer", host_pattern: "q.test"})

    traffic =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "https://q.test/orders"
      })

    triggered =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "http://triggers.alternera/orders"
      })

    # Recorded while triggers were called schedules.
    before_rename =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "http://schedules.alternera/orders"
      })

    row = &"#pipeline-executions-stream [data-row-id='#{&1.id}']"

    # All, the default, lists traffic and runs together.
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    assert has_element?(view, "#pipeline-executions-source option[value='all'][selected]")
    assert has_element?(view, row.(traffic))
    assert has_element?(view, row.(triggered))
    assert has_element?(view, row.(before_rename))

    view
    |> form("#pipeline-executions-filter-form", %{"pipelines_filters" => %{"source" => "traffic"}})
    |> render_change()

    assert assert_patch(view) =~ "pipelines_source=traffic"
    assert has_element?(view, row.(traffic))
    refute has_element?(view, row.(triggered))
    refute has_element?(view, row.(before_rename))

    view
    |> form("#pipeline-executions-filter-form", %{
      "pipelines_filters" => %{"source" => "triggered"}
    })
    |> render_change()

    assert assert_patch(view) =~ "pipelines_source=triggered"
    assert has_element?(view, row.(triggered))
    refute has_element?(view, row.(traffic))

    # Clear resets Started by to All along with the other filters.
    view
    |> form("#pipeline-executions-filter-form", %{
      "pipelines_filters" => %{"source" => "triggered", "host" => "triggers"}
    })
    |> render_change()

    view
    |> element("#pipeline-executions-filter-form button[phx-click='clear_executions_filters']")
    |> render_click()

    assert has_element?(
             view,
             "#pipeline-executions-source option[value='all'][selected]"
           )

    assert has_element?(
             view,
             "#pipeline-executions-filter-form input[name='pipelines_filters[host]'][value='']"
           )

    assert has_element?(view, row.(traffic))
    assert has_element?(view, row.(triggered))

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_source=triggered")

    assert has_element?(view, row.(triggered))
    assert has_element?(view, row.(before_rename))
    refute has_element?(view, row.(traffic))
  end

  test "Async runs are listed under Started by Async step, kept out of Traffic, a scope's run marked",
       %{
         conn: conn,
         tenant: tenant
       } do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Holder", host_pattern: "q.test"})
    starting = Ecto.UUID.generate()

    traffic =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "https://q.test/orders"
      })

    run =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: Ecto.UUID.generate(),
        original_url: "http://async.alternera/Holder/audit",
        summary: %{
          "async_by" => %{
            "pipeline_id" => pipeline.id,
            "step_id" => "audit",
            "path" => "before/0",
            "exchange_id" => starting
          },
          "steps" => []
        }
      })

    row = &"#pipeline-executions-stream [data-row-id='#{&1.id}']"

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_source=traffic")

    assert has_element?(view, row.(traffic))
    refute has_element?(view, row.(run))

    view
    |> form("#pipeline-executions-filter-form", %{"pipelines_filters" => %{"source" => "async"}})
    |> render_change()

    assert assert_patch(view) =~ "pipelines_source=async"
    assert has_element?(view, row.(run))
    refute has_element?(view, row.(traffic))
    assert has_element?(view, "#pipeline-execution-async-#{run.id}", "async run")
    refute has_element?(view, "#pipeline-execution-async-#{traffic.id}")

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&pipelines_source=async")
    assert has_element?(view, row.(run))

    # Expanded, the row links to the exchange that started the run.
    view |> element(row.(run) <> " [phx-value-id]") |> render_click()

    assert view
           |> element("#pipeline-execution-started-by-#{run.id}")
           |> render() =~ "/search?exchange_id=#{starting}"
  end

  test "a consumed message's run is marked, and expanded shows its message and verdict", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      insert_pipeline(%{tenant_id: tenant.id, name: "Order worker", host_pattern: "q.test"})

    consumed = fn message_id, status ->
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: Ecto.UUID.generate(),
        original_url: "http://triggers.alternera/orders-in/#{message_id}",
        status_code: status,
        summary: %{
          "consumed" => %{"message_id" => message_id, "receive_count" => 3},
          "steps" => []
        }
      })
    end

    acked = consumed.("m-1", 204)
    rejected = consumed.("m-2", 422)
    retried = consumed.("m-3", 503)

    plain =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        original_url: "http://triggers.alternera/nightly"
      })

    row = &"#pipeline-executions-stream [data-row-id='#{&1.id}']"

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_source=triggered")

    assert has_element?(view, "#pipeline-execution-message-#{acked.id}", "message")
    assert view |> element("#pipeline-execution-message-#{acked.id}") |> render() =~ "delivery 3"
    refute has_element?(view, "#pipeline-execution-message-#{plain.id}")
    refute has_element?(view, "#pipeline-execution-consumed-#{acked.id}")

    for {execution, verdict, text} <- [
          {acked, "ack", "Acked"},
          {rejected, "reject", "Rejected"},
          {retried, "retry", "Retried"}
        ] do
      view |> element(row.(execution) <> " [phx-value-id]") |> render_click()

      assert has_element?(view, "#pipeline-execution-consumed-#{execution.id}", "Delivery")

      assert has_element?(
               view,
               "#pipeline-execution-verdict-#{execution.id}[data-verdict=#{verdict}]",
               text
             )
    end
  end

  test "an exchange ID lists that exchange's executions whatever started them", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Consumer", host_pattern: "q.test"})
    exchange_id = Ecto.UUID.generate()

    scheduled =
      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange_id,
        original_url: "http://triggers.alternera/orders"
      })

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_exchange_id=#{exchange_id}")

    assert has_element?(view, "#pipeline-executions-stream [data-row-id='#{scheduled.id}']")
  end

  describe "the sidebar's quick filters" do
    test "Failed sets the Status filter; both are counted within the others", ctx do
      pipeline = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})
      base = %{tenant_id: ctx.tenant.id, pipeline_id: pipeline.id}
      ok = insert_pipeline_execution(Map.put(base, :success, true))
      failed = insert_pipeline_execution(Map.put(base, :success, false))

      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_tab=executions")
      render_async(view, 5_000)
      _ = render(view)

      assert has_element?(view, "#executions-quick-all[aria-pressed=true]")
      assert has_element?(view, "#executions-quick-all .tabular-nums", "2")
      assert has_element?(view, "#executions-quick-error .tabular-nums", "1")

      view |> element("#executions-quick-error") |> render_click()
      assert assert_patch(view) =~ "pipelines_status=error"
      render_async(view, 5_000)
      _ = render(view)

      assert has_element?(view, "#executions-quick-error[aria-pressed=true]")
      assert has_element?(view, "#pipeline-executions-tab [data-row-id='#{failed.id}']")
      refute has_element?(view, "#pipeline-executions-tab [data-row-id='#{ok.id}']")
      assert has_element?(view, "#executions-quick-all .tabular-nums", "2")

      view |> element("#executions-quick-all") |> render_click()
      refute assert_patch(view) =~ "pipelines_status"
      assert has_element?(view, "#pipeline-executions-tab [data-row-id='#{ok.id}']")
    end
  end
end
