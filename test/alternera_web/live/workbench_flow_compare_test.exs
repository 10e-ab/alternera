defmodule AlterneraWeb.WorkbenchFlowCompareTest do
  @moduledoc """
  A recorded request compared with a pipeline as a Workbench tab
  (`Workbench.FlowCompareItem`): which pipelines it offers, what it says of a
  run (`Workbench.FlowComparison`), and one tab per request. How the request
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
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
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
  defp flow(tenant, attrs \\ %{}) do
    id = "flow-#{System.unique_integer([:positive])}"
    at = DateTime.add(DateTime.utc_now(), -300, :second)

    json = %{
      correlation_id: id,
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json"
    }

    record(
      tenant,
      DateTime.add(at, 1, :second),
      Map.merge(json, %{
        direction: :forward,
        url: "https://crm.example.com/customers/5512",
        response_text_body: ~s({"id":5512})
      })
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
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7.from_datetime(at))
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
    assert has_element?(view, "button[data-workbench-open='flow-compare:#{exchange.id}']")

    open(view, "exchange:#{call.id}")
    refute has_element?(view, "button[data-workbench-open='flow-compare:#{call.id}']")
  end

  test "its keys are an exchange's id, with a pipeline's after it" do
    [a, b] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    assert {:ok, {_item, ^a}} = Workbench.parse_key("flow-compare:#{a}")
    assert {:ok, _} = Workbench.parse_key("flow-compare:#{a}:#{b}")
    assert :error = Workbench.parse_key("flow-compare:#{a}:#{b}:#{b}")
    assert :error = Workbench.parse_key("flow-compare:live")
  end
end
