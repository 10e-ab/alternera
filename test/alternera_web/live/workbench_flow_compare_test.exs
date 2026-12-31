defmodule AlterneraWeb.WorkbenchFlowCompareTest do
  @moduledoc """
  A recorded request compared with a pipeline as a Workbench tab
  (`Workbench.FlowCompareItem`): which pipelines it offers, what it says of a
  run (`Testing.FlowComparison`), and one tab per request. How the request
  runs is `Alternera.Testing.FlowRunTest`'s.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Proxy.HttpExchange
  alias Alternera.UUIDv7TestHelper
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.Tabs
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant =
      create_tenant(%{
        mask_headers: ["x-correlation-id"],
        mask_body_patterns: [~S("phone":\s*"[^"]*")]
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    client = create_client(tenant, %{pipelines_may_act_as: true})

    # Not an administrator, who sees recorded traffic unmasked.
    user = MaskingFixtures.member(tenant, "developer", %{name: "Compare User"})

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, client: client}
  end

  # -- Building blocks -----------------------------------------------------------

  @answer ~s({"id":5512,"state":"NEW","phone":"555-0100"})

  # A request that came in, and the one backend call made for it.
  defp flow(tenant, attrs \\ %{}, call_attrs \\ %{}) do
    number = System.unique_integer([:positive])
    id = "flow-#{number}"
    # An id is made of its time, so each flow has one of its own.
    at = DateTime.add(DateTime.utc_now(), -300_000 - rem(number, 100_000) * 10, :millisecond)

    json = %{
      correlation_id: id,
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json"
    }

    record(
      tenant,
      DateTime.add(at, 1, :second),
      json
      |> Map.merge(%{
        direction: :forward,
        url: "https://crm.example.com/customers/5512",
        response_text_body: ~s({"id":5512})
      })
      |> Map.merge(call_attrs)
    )

    record(
      tenant,
      at,
      json
      |> Map.merge(%{
        direction: :reverse,
        url: "https://old.example.com/customers/5512",
        response_text_body: @answer
      })
      |> Map.merge(attrs)
    )
  end

  # A flow is read by the time in the exchanges' ids, so they get the one they
  # were made at.
  defp record(tenant, at, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          status_code: 200,
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          request_headers: %{},
          requested_at: at,
          responded_at: at
        },
        attrs
      )

    HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request_step(client, id, url),
    do: %{
      "id" => id,
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => url,
        "as_client_id" => client.id,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => id}}]
      }
    }

  defp pipeline(ctx, name, attrs \\ %{}) do
    steps =
      Map.get(attrs, :steps, [
        request_step(ctx.client, "customer", "https://crm.example.com/customers/5512")
      ])

    answer = %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{
        "status" => 200,
        "content_type" => "application/json",
        "body" => Map.get(attrs, :answer, @answer)
      }
    }

    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: name,
      enabled: false,
      host_pattern: "new.example.com",
      conditions: [
        %{"type" => "method", "operator" => "equals", "value" => Map.get(attrs, :method, "GET")}
      ],
      implementation: steps ++ [answer]
    })
  end

  defp mount_workbench(conn, stored \\ nil) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/monitor?monitor_tab=http",
      "stored" => stored
    })

    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp compare(view, exchange) do
    open(view, "flow-compare:#{exchange.id}")
    settled(view)
  end

  defp pick(view, pipeline) do
    view |> element("#p0-flow-compare-pick") |> render_change(%{"pipeline_id" => pipeline.id})
    settled(view)
  end

  # The run's rows go to the Workbench, which draws them in its own turn.
  defp settled(view) do
    render_async(view, 5_000)
    render(view)
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp offered(view, group) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#p0-flow-compare-pipeline optgroup[label='#{group}'] option")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # -- Which pipeline ------------------------------------------------------------

  test "the only pipeline that matches is picked, and the rest say they do not", ctx do
    exchange = flow(ctx.tenant)
    pipeline(ctx, "Customer")
    pipeline(ctx, "Create order", %{method: "POST"})

    view = mount_workbench(ctx.conn)
    compare(view, exchange)

    assert offered(view, "Matches this request") == ["Customer"]
    assert offered(view, "Does not match this request") == ["Create order"]
    assert has_element?(view, "#p0-flow-compare-summary[data-result=same]", "Same answer")
    assert has_element?(view, "#p0-flow-compare-call-0[data-outcome=same]", "customer")
  end

  test "with several that match, nothing runs until one is picked", ctx do
    exchange = flow(ctx.tenant)
    pipeline(ctx, "A")
    chosen = pipeline(ctx, "B")

    view = mount_workbench(ctx.conn)
    compare(view, exchange)

    assert offered(view, "Matches this request") == ["A", "B"]
    refute has_element?(view, "#p0-flow-compare-summary")
    refute has_element?(view, "#workbench-flow-compare-run")

    pick(view, chosen)
    assert has_element?(view, "#p0-flow-compare-summary[data-result=same]")
  end

  test "a pipeline that does not match says which condition stopped it", ctx do
    exchange = flow(ctx.tenant)
    other = pipeline(ctx, "Create order", %{method: "POST"})

    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    assert has_element?(view, "#p0-flow-compare-no-match")

    pick(view, other)
    assert has_element?(view, "#p0-flow-compare-refused", "method POST")
  end

  # -- What it says --------------------------------------------------------------

  test "differences, missing and extra calls are named, and masked values stay masked", ctx do
    exchange = flow(ctx.tenant)

    pipeline(ctx, "Customer", %{
      steps: [
        request_step(ctx.client, "orders", "https://erp.example.com/orders")
        |> Map.put("on_error", "continue")
      ],
      answer: ~s({"id":5512,"state":"new","phone":"555-0199"})
    })

    view = mount_workbench(ctx.conn)
    html = compare(view, exchange)

    assert has_element?(view, "#p0-flow-compare-summary[data-result=different]")
    assert has_element?(view, "#p0-flow-compare-answer tr[data-outcome=different]", "$.state")
    assert has_element?(view, "#p0-flow-compare-call-0[data-outcome=missing]", "crm.example.com")
    assert has_element?(view, "#p0-flow-compare-call-1[data-outcome=extra]", "orders")
    assert has_element?(view, "#p0-flow-compare-failures", "the recording has no call to")

    assert has_element?(view, "#p0-flow-compare-answer tr[data-outcome=different]", "$.phone")
    refute html =~ "555-0100"
    refute html =~ "555-0199"

    refute has_element?(view, "#p0-flow-compare-call-1-details")

    view
    |> element("#p0-flow-compare-call-1 button")
    |> render_click()

    assert has_element?(
             view,
             "#p0-flow-compare-call-1-details",
             "Nothing was sent to erp.example.com"
           )
  end

  test "a value in a masked list is masked where the difference is named", ctx do
    tenant =
      Ash.update!(ctx.tenant, %{mask_body_patterns: [~S("tokens":\s*\[[^\]]*\])]},
        authorize?: false
      )

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    exchange = flow(tenant, %{response_text_body: ~s({"tokens":["old-1"],"n":1})})
    pipeline(ctx, "Customer", %{answer: ~s({"tokens":["new-1"],"n":2})})

    view = mount_workbench(ctx.conn)
    html = compare(view, exchange)
    assert has_element?(view, "#p0-flow-compare-answer tr[data-outcome=different]", "$.tokens")
    assert has_element?(view, "#p0-flow-compare-answer tr[data-outcome=different]", "$.n")
    refute html =~ "old-1"
    refute html =~ "new-1"
  end

  # Its backend call has a key in the address and one in a header, on both sides.
  defp keyed(ctx) do
    tenant =
      Ash.update!(
        ctx.tenant,
        %{mask_query_params: ["subscription"], mask_headers: ["x-subscription"]},
        authorize?: false
      )

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    address = "https://crm.example.com/customers/5512?subscription="

    exchange =
      flow(tenant, %{url: "https://old.example.com/customers/5512?subscription=client-key"}, %{
        url: address <> "old-key",
        request_headers: %{"x-subscription" => "old-header-key"}
      })

    step =
      ctx.client
      |> request_step("customer", address <> "new-key")
      |> put_in(["settings", "headers"], [
        %{"name" => "x-subscription", "value" => "new-header-key"}
      ])

    {exchange, pipeline(ctx, "Customer", %{steps: [step]})}
  end

  # An administrator may see the values, one at a time and on the exchange.
  defp as_admin(ctx),
    do: log_in_user(build_conn(), MaskingFixtures.member(ctx.tenant, "tenant_admin"))

  defp refute_keys(html) do
    for key <- ~w(client-key old-key new-key old-header-key new-header-key),
        do: refute(html =~ key)
  end

  test "a masked parameter and header of a call are masked for an administrator too", ctx do
    {exchange, _pipeline} = keyed(ctx)

    view = mount_workbench(as_admin(ctx))
    html = compare(view, exchange)

    assert has_element?(view, "#p0-flow-compare-call-0-details", "subscription")
    assert has_element?(view, "#p0-flow-compare-call-0-details", "x-subscription")
    assert has_element?(view, "#p0-flow-compare-call-0-details", "**********")
    refute_keys(html)
  end

  test "many requests: a masked parameter is masked for an administrator too", ctx do
    {exchange, pipeline} = keyed(ctx)

    view = mount_workbench(as_admin(ctx))
    html = compare_many(view, pipeline, exchange)

    assert has_element?(view, "#p0-flow-batch-finding-0", "**********")
    assert html =~ "subscription"
    refute_keys(html)
  end

  test "an answer the client never got whole is not blamed on the pipeline", ctx do
    exchange = flow(ctx.tenant, %{termination: :client_aborted})
    pipeline(ctx, "Customer")

    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    assert has_element?(view, "#p0-flow-compare-answer", "did not reach the client whole")
    assert has_element?(view, "#p0-flow-compare-answer", "200")
  end

  test "Run again lists the pipelines again", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer", %{method: "POST"})
    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    pick(view, pipeline)

    pipeline
    |> Ash.Changeset.for_update(:update, %{conditions: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    view |> element("#workbench-flow-compare-run") |> render_click()
    settled(view)
    refute has_element?(view, "#p0-flow-compare-no-match")
    assert offered(view, "Matches this request") == ["Customer"]
  end

  test "Run again reads the pipeline again", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer", %{answer: ~s({"id":1})})

    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    assert has_element?(view, "#p0-flow-compare-summary[data-result=different]")

    [customer, answer] = pipeline.implementation
    fixed = put_in(answer, ["settings", "body"], @answer)

    pipeline
    |> Ash.Changeset.for_update(:update, %{implementation: [customer, fixed]})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    view |> element("#workbench-flow-compare-run") |> render_click()
    settled(view)
    assert has_element?(view, "#p0-flow-compare-summary[data-result=same]")
  end

  # -- The tab --------------------------------------------------------------------

  test "a request has one tab, whichever pipeline it is compared with", ctx do
    exchange = flow(ctx.tenant)
    key = "flow-compare:#{exchange.id}"
    pipeline(ctx, "A")
    other = pipeline(ctx, "B", %{answer: ~s({"id":1})})

    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    pick(view, other)
    assert tab_keys(view) == [key]

    open(view, key)
    assert tab_keys(view) == [key]
    assert has_element?(view, "#p0-flow-compare-pipeline option[selected]", "B")
  end

  test "a key that names a pipeline moves the open tab to it, and a reload keeps it", ctx do
    exchange = flow(ctx.tenant)
    key = "flow-compare:#{exchange.id}"
    pipeline(ctx, "A")
    b = pipeline(ctx, "B")

    view = mount_workbench(ctx.conn)
    compare(view, exchange)
    open(view, "#{key}:#{b.id}")
    settled(view)
    assert tab_keys(view) == [key]
    assert has_element?(view, "#p0-flow-compare-pipeline option[selected]", "B")
    assert has_element?(view, "#p0-flow-compare-summary")

    stored = %{
      "items" => [%{"key" => "#{key}:#{b.id}", "tenant_id" => ctx.tenant.id, "pane" => 0}],
      "selected" => key
    }

    reloaded = mount_workbench(ctx.conn, stored)
    settled(reloaded)
    assert tab_keys(reloaded) == [key]
    assert has_element?(reloaded, "#p0-flow-compare-pipeline option[selected]", "B")
  end

  # -- Who, and which exchanges ----------------------------------------------------

  test "a backend call, and a user who may not write pipelines, open nothing", ctx do
    exchange = flow(ctx.tenant)
    call = create_http_exchange(ctx.tenant, %{direction: :forward})
    view = mount_workbench(ctx.conn)

    assert capture_log(fn -> open(view, "flow-compare:#{call.id}") end) =~
             "is not a request that came in"

    assert tab_keys(view) == []

    MaskingFixtures.set_role_unannounced(ctx.user, ctx.tenant, :log_viewer)

    assert capture_log(fn -> open(view, "flow-compare:#{exchange.id}") end) =~ "may not"
    assert tab_keys(view) == []
  end

  test "a run asks for the role again", ctx do
    exchange = flow(ctx.tenant)
    pipeline(ctx, "Customer")
    view = mount_workbench(ctx.conn)
    compare(view, exchange)

    MaskingFixtures.set_role_unannounced(ctx.user, ctx.tenant, :log_viewer)
    view |> element("#workbench-flow-compare-run") |> render_click()
    settled(view)
    assert has_element?(view, "#p0-flow-compare-refused", "You don't have permission")
  end

  test "a correlation id is masked with the header it came from", ctx do
    exchange =
      flow(ctx.tenant, %{
        request_headers: %{"x-correlation-id" => "secret-id"},
        correlation_id: "secret-id"
      })

    view = mount_workbench(ctx.conn)
    html = compare(view, exchange)
    assert has_element?(view, "#p0-flow-compare")
    refute html =~ "secret-id"
  end

  test "an exchange's Actions menu offers it for a request that came in", ctx do
    exchange = flow(ctx.tenant)
    call = create_http_exchange(ctx.tenant, %{direction: :forward})
    view = mount_workbench(ctx.conn)

    open(view, "exchange:#{exchange.id}")
    assert has_element?(view, "a[data-workbench-open='flow-compare:#{exchange.id}']")

    open(view, "exchange:#{call.id}")
    refute has_element?(view, "[data-workbench-open='flow-compare:#{call.id}']")
  end

  test "its keys are an exchange's id, with a pipeline's after it" do
    [a, b] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    assert {:ok, {_item, ^a}} = Workbench.parse_key("flow-compare:#{a}")
    assert {:ok, _} = Workbench.parse_key("flow-compare:#{a}:#{b}")
    assert :error = Workbench.parse_key("flow-compare:#{a}:#{b}:#{b}")
    assert :error = Workbench.parse_key("flow-compare:live")
  end

  # -- Many requests (`Workbench.FlowBatchItem`) -----------------------------------

  defp compare_many(view, pipeline, exchange) do
    open(view, "flow-compare-many:#{pipeline.id}:#{exchange.id}")
    counted(view)
  end

  # The run is a task that the component does not own.
  defp counted(view) do
    assert_eventually(fn ->
      assert has_element?(view, "#p0-flow-batch")
      refute has_element?(view, "#p0-flow-batch-running")
    end)

    render(view)
  end

  test "many requests: a difference they share is one row that opens to them", ctx do
    same = flow(ctx.tenant)

    other =
      flow(ctx.tenant, %{response_text_body: ~s({"id":5512,"state":"OPEN","phone":"555-0177"})})

    another =
      flow(ctx.tenant, %{response_text_body: ~s({"id":5512,"state":"OPEN","phone":"555-0100"})})

    pipeline = pipeline(ctx, "Customer")

    view = mount_workbench(ctx.conn)
    html = compare_many(view, pipeline, same)

    assert has_element?(view, "#p0-flow-batch-summary", "1 the same")
    assert has_element?(view, "#p0-flow-batch-summary", "2 different")
    assert has_element?(view, "#p0-flow-batch-finding-0", "$.state")
    assert has_element?(view, "#p0-flow-batch-finding-0", "2 of 3")
    assert has_element?(view, "#p0-flow-batch-finding-1", "$.phone")
    refute html =~ "555-0177"

    refute has_element?(view, "#p0-flow-batch-finding-0-requests")
    view |> element("#p0-flow-batch-finding-0 button") |> render_click()
    render(view)

    for exchange <- [other, another] do
      assert has_element?(
               view,
               "#p0-flow-batch-finding-0-requests " <>
                 "a[data-workbench-open='flow-compare:#{exchange.id}:#{pipeline.id}']"
             )
    end

    view |> element("#p0-flow-batch-show-same") |> render_click()
    render(view)
    assert has_element?(view, "#p0-flow-batch-request-#{same.id}[data-outcome=same]")
    refute has_element?(view, "#p0-flow-batch-request-#{other.id}")
  end

  test "many requests: missing, extra and failing steps are findings too", ctx do
    exchange = flow(ctx.tenant)

    pipeline =
      pipeline(ctx, "Customer", %{
        steps: [
          request_step(ctx.client, "orders", "https://erp.example.com/orders")
          |> Map.put("on_error", "continue")
        ]
      })

    view = mount_workbench(ctx.conn)
    compare_many(view, pipeline, exchange)

    for text <- [
          "Only the old platform makes this call",
          "Only the new pipeline makes this call",
          "the recording has no call to"
        ],
        do: assert(has_element?(view, "#p0-flow-batch-findings", text))

    assert has_element?(view, "#p0-flow-batch-findings tr[data-outcome=failed] a", "orders")
  end

  test "many requests: none that match is said, and Run again picks up a change", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Create order", %{method: "POST"})

    view = mount_workbench(ctx.conn)
    compare_many(view, pipeline, exchange)
    assert has_element?(view, "#p0-flow-batch-none")

    pipeline
    |> Ash.Changeset.for_update(:update, %{
      conditions: [%{"type" => "method", "operator" => "equals", "value" => "GET"}]
    })
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    view |> element("#workbench-flow-batch-run") |> render_click()
    counted(view)
    assert has_element?(view, "#p0-flow-batch-summary", "1 the same")
  end

  test "many requests: the run goes on while another tab is in front", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer")
    key = "flow-compare-many:#{pipeline.id}:#{exchange.id}"

    view = mount_workbench(ctx.conn)
    open(view, key)
    assert_eventually(fn -> assert has_element?(view, "#p0-flow-batch") end)
    open(view, "flow-compare:#{exchange.id}:#{pipeline.id}")
    settled(view)
    refute has_element?(view, "#p0-flow-batch")

    # The result reaches the tab's state, not a component that is not there.
    assert_eventually(fn ->
      %{socket: %{assigns: assigns}} = :sys.get_state(view.pid)
      assert {:ok, %{total: 1}} = Tabs.get(assigns.tabs, key).state.run
    end)

    open(view, key)
    assert has_element?(view, "#p0-flow-batch-summary", "1 the same")
  end

  test "the tab of one request leads to many, once a pipeline is picked", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer")

    view = mount_workbench(ctx.conn)
    compare(view, exchange)

    assert has_element?(
             view,
             "#workbench-flow-compare-many" <>
               "[data-workbench-open='flow-compare-many:#{pipeline.id}:#{exchange.id}']"
           )
  end

  test "many requests are not run for a viewer", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer")
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Viewer"})

    view = mount_workbench(log_in_user(build_conn(), viewer))
    log = capture_log(fn -> open(view, "flow-compare-many:#{pipeline.id}:#{exchange.id}") end)
    assert log =~ "may not"
    refute has_element?(view, "#p0-flow-batch")
  end

  # -- As a page (ItemLive) -----------------------------------------------------

  test "the page compares, and its address follows the pipeline picked", ctx do
    exchange = flow(ctx.tenant)
    pipeline(ctx, "A")
    chosen = pipeline(ctx, "B")

    {:ok, view, _html} = live(ctx.conn, Workbench.item_path("flow-compare:#{exchange.id}"))
    refute has_element?(view, "#page-flow-compare-summary")

    view
    |> element("#page-flow-compare-pick")
    |> render_change(%{"pipeline_id" => chosen.id})

    settled(view)
    assert has_element?(view, "#page-flow-compare-summary[data-result=same]", "Same answer")

    path = Workbench.item_path("flow-compare:#{exchange.id}:#{chosen.id}", ctx.tenant.id)
    assert_patch(view, path)

    {:ok, again, _html} = live(ctx.conn, path)
    settled(again)
    assert has_element?(again, "#page-flow-compare-summary[data-result=same]")
    # The pipeline compared with is the page's own: no link of the menu's has it.
    refute has_element?(again, "nav a[href*='pipeline=']")
  end

  test "the page of many requests runs them once it is connected", ctx do
    exchange = flow(ctx.tenant)
    pipeline = pipeline(ctx, "Customer")
    path = Workbench.item_path("flow-compare-many:#{pipeline.id}:#{exchange.id}")

    # The dead render starts no run: the button waits for the connected one.
    html = ctx.conn |> get(path) |> html_response(200)
    assert html =~ "workbench-flow-batch-run-page"

    {:ok, view, _html} = live(ctx.conn, path)

    assert_eventually(fn ->
      assert has_element?(view, "#workbench-flow-batch-run-page:not([disabled])")
    end)
  end
end
