defmodule ReactiveProxyWeb.PipelinesLive.EditorUpstreamTest do
  @moduledoc """
  The upstream call as a fixed node in the pipeline editor, between On
  receive and On send, and in the preview between the request side and the
  response: its state (recorded, stale, called, answered), a call through
  the sender seam, Forget, the confirmation for a method that is not safe,
  a reverse-door exchange that cannot be called, a failed call, and a
  read-only viewer.

  async: false: the sender is stubbed through the application env.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.MaskingFixtures
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.HttpExchange

  require Ash.Query

  defmodule StubSender do
    @moduledoc false

    # Tells the test, whose pid the env holds, what it sent; answers what
    # the env holds.
    def replay(attrs, _opts) do
      send(Application.fetch_env!(:reactive_proxy, :editor_upstream_test_pid), {:sent, attrs})
      Application.fetch_env!(:reactive_proxy, :editor_upstream_test_answer)
    end
  end

  @fresh {:ok, %{status: 201, headers: [{"x-fresh", "yes"}], body: ~s({"fresh":true})}}

  setup %{conn: conn} do
    previous = Application.get_env(:reactive_proxy, :upstream_play)
    Application.put_env(:reactive_proxy, :upstream_play, StubSender)
    Application.put_env(:reactive_proxy, :editor_upstream_test_pid, self())
    Application.put_env(:reactive_proxy, :editor_upstream_test_answer, @fresh)

    on_exit(fn ->
      Application.delete_env(:reactive_proxy, :editor_upstream_test_pid)
      Application.delete_env(:reactive_proxy, :editor_upstream_test_answer)

      if previous,
        do: Application.put_env(:reactive_proxy, :upstream_play, previous),
        else: Application.delete_env(:reactive_proxy, :upstream_play)
    end)

    tenant = create_tenant(%{name: "Upstream Tenant #{System.unique_integer([:positive])}"})
    {:ok, conn: conn, tenant: tenant}
  end

  defp exchange(tenant, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://shop.example.test/orders/7",
          status_code: 200,
          request_headers: %{"accept" => "application/json"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"ok":true}),
          response_content_type: "application/json",
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A disabled Rewrite step that, switched on, changes the forwarded request.
  @rewrite %{
    "id" => "add-header",
    "plugin" => "rewrite",
    "enabled" => false,
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Added" => "1"}}]}
  }

  defp create_pipeline(tenant, exchange, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Upstream #{System.unique_integer([:positive])}",
          host_pattern: "shop.example.test",
          priority: 50,
          source_exchange_id: exchange.id,
          on_receive: [@rewrite]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp edit(conn, tenant, role, pipeline) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, role))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    view
  end

  defp stored_outputs(pipeline) do
    id = pipeline.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.read_one!(tenant: pipeline.tenant_id, authorize?: false)
    |> Map.fetch!(:step_outputs)
  end

  defp call(view) do
    view |> element("#pipeline-upstream-call") |> render_click()
    render_async(view)
  end

  test "the node sits between On receive and On send, on the recorded response", %{
    conn: conn,
    tenant: tenant
  } do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(view, "#pipeline-section-on_receive + #pipeline-upstream-node")
    assert has_element?(view, "#pipeline-upstream-node + #pipeline-section-on_send")
    assert has_element?(view, "#pipeline-upstream-outside")

    assert has_element?(
             view,
             "#pipeline-upstream-forwarded",
             "GET https://shop.example.test/orders/7"
           )

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='recorded']",
             "On send runs on the recorded response"
           )

    # The recorded response in use: its status, when, and its exchange.
    for id <- ["pipeline-upstream-output", "pipeline-preview-upstream-output"] do
      assert has_element?(view, "##{id}[data-source='recorded']", "200 from the upstream on")
      assert has_element?(view, "##{id}-exchange[href='/search?exchange_id=#{exchange.id}']")
    end

    assert has_element?(
             view,
             "#pipeline-upstream-hint",
             "Call upstream now sends this request to shop.example.test once"
           )

    refute has_element?(view, "#pipeline-preview-upstream-hint")

    # A dashed rail in On receive's colour.
    for id <- ["pipeline-upstream-node", "pipeline-preview-upstream"] do
      assert has_element?(view, "##{id}.border-dashed.border-sky-400")
    end

    assert has_element?(view, "#pipeline-upstream-call:not([disabled])", "Call upstream now")
    refute has_element?(view, "#pipeline-upstream-call[data-confirm]")
    refute has_element?(view, "#pipeline-upstream-forget")
    refute has_element?(view, "#pipeline-upstream-stale-reason")
    # Fixed: no drag handle, no remove.
    refute has_element?(view, "#pipeline-upstream-node [phx-click='remove_node']")
    refute has_element?(view, "#pipeline-upstream-node .node-drag-handle")

    assert has_element?(view, "#pipeline-preview-upstream[data-state='recorded']")

    assert has_element?(
             view,
             "#pipeline-preview-upstream-summary[data-state='recorded']",
             "On send runs on the recorded response"
           )

    refute has_element?(view, "#pipeline-preview-upstream button")
  end

  test "a request-side edit makes the recorded response stale", %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    view |> element("#pipeline-step-on_receive-0-enabled") |> render_click()

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='stale']",
             "On send runs on the recorded response, but the request has changed"
           )

    assert has_element?(
             view,
             "#pipeline-upstream-stale-reason",
             "The headers differ from the request that got it. " <>
               "Call upstream now to get a fresh response."
           )

    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='stale']")

    assert has_element?(
             view,
             "#pipeline-preview-upstream-stale-reason",
             "The headers differ from the request that got it."
           )

    refute has_element?(view, "#pipeline-preview-upstream-stale-reason", "Call upstream now")
    # The rail keeps its colour.
    assert has_element?(view, "#pipeline-upstream-node.border-dashed.border-sky-400")
    refute has_element?(view, "#pipeline-upstream-node[class*='amber']")
  end

  test "Call upstream now sends the request once and On send runs on its response; Forget drops it",
       %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)
    refute_received {:sent, _attrs}

    call(view)

    assert_received {:sent, attrs}
    assert attrs.url == "https://shop.example.test/orders/7"
    refute_received {:sent, _again}

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='called']",
             "On send runs on the response from your call"
           )

    assert has_element?(view, "#pipeline-upstream-call", "Call again")
    assert has_element?(view, "#pipeline-upstream-forget", "Use the recording again")
    assert has_element?(view, "#pipeline-upstream-forget")

    assert has_element?(
             view,
             "#pipeline-upstream-output[data-source='called']",
             "201 when you called the upstream at"
           )

    refute has_element?(view, "#pipeline-upstream-call-error")

    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='called']")

    assert has_element?(
             view,
             "#pipeline-preview-upstream-output",
             "201 when you called the upstream at"
           )

    assert has_element?(view, "details#pipeline-preview-upstream-copy:not([open])")
    assert has_element?(view, "#pipeline-preview-response-status", "201")
    assert %{"__upstream__" => _entry} = stored_outputs(pipeline)

    view |> element("#pipeline-upstream-forget") |> render_click()

    assert has_element?(view, "#pipeline-upstream-summary[data-state='recorded']")
    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='recorded']")
    assert has_element?(view, "#pipeline-upstream-call", "Call upstream now")

    assert has_element?(
             view,
             "#pipeline-upstream-output[data-source='recorded']",
             "200 from the upstream on"
           )

    refute has_element?(view, "#pipeline-upstream-forget")
    assert stored_outputs(pipeline) == %{}
  end

  test "Calling asks for a confirmation for a method that is not safe", %{
    conn: conn,
    tenant: tenant
  } do
    exchange = exchange(tenant, %{method: "POST"})
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(
             view,
             "#pipeline-upstream-call[data-confirm='This sends POST https://shop.example.test/orders/7 to the upstream again. Continue?']"
           )
  end

  test "a reverse-door exchange cannot be called", %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant, %{direction: :reverse})
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(
             view,
             "#pipeline-upstream-call[disabled][title*='reverse-proxy exchange']"
           )
  end

  test "a step that answers locally leaves the upstream out", %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)

    pipeline =
      create_pipeline(tenant, exchange, %{
        on_receive: [%{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 204}}]
      })

    view = edit(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='answered']",
             "No upstream call: a step answered locally"
           )

    refute has_element?(view, "#pipeline-upstream-call")
    refute has_element?(view, "#pipeline-upstream-output")
    refute has_element?(view, "#pipeline-upstream-forget")
    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='answered']")
  end

  test "a read-only viewer sees the node's state but no buttons", %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "log_viewer", pipeline)

    assert has_element?(view, "#pipeline-upstream-summary[data-state='recorded']")
    assert has_element?(view, "#pipeline-upstream-forwarded")
    refute has_element?(view, "#pipeline-upstream-call")
    refute has_element?(view, "#pipeline-upstream-forget")
    refute has_element?(view, "#pipeline-upstream-hint")
  end

  test "a failed call shows the sender's error and keeps the recorded response", %{
    conn: conn,
    tenant: tenant
  } do
    Application.put_env(
      :reactive_proxy,
      :editor_upstream_test_answer,
      {:error, "connection refused"}
    )

    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    call(view)

    assert_received {:sent, _attrs}
    assert has_element?(view, "#pipeline-upstream-call-error", "connection refused")
    assert has_element?(view, "#pipeline-upstream-summary[data-state='recorded']")
    assert stored_outputs(pipeline) == %{}
  end
end
