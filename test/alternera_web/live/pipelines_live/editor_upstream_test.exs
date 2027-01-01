defmodule AlterneraWeb.PipelinesLive.EditorUpstreamTest do
  @moduledoc """
  The upstream call as a fixed node in the pipeline editor, in
  Implementation's Upstream card between Before and After, and in the
  preview between the request side and the response: its state (recorded, stale, called, answered), a call through
  the sender seam, Forget, the confirmation for a method that is not safe,
  a reverse-door exchange that cannot be called, a failed call, and a
  read-only viewer.

  Where it follows the tenant's body-transformation gate (a Script step's
  starter from a called response, the sampling of a large JSON response)
  or holds a called response in a file (a large called response, a
  background preview in flight).

  The sender is stubbed for this test's process tree only
  (`Alternera.ScopedEnv`); the LiveView reads the gate from this test's own
  settings cache instance. A called response over 64 KB is kept under the
  configured body storage directory in a directory named for this test's
  tenant, which the test removes (`keep_files_in_scratch/1`).
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.ScopedEnv

  require Ash.Query

  defmodule StubSender do
    @moduledoc false

    # Tells the test, whose pid its override holds, what it sent; answers
    # what the override holds.
    def replay(attrs, _opts) do
      send(ScopedEnv.get(:editor_upstream_test_pid), {:sent, attrs})
      ScopedEnv.get(:editor_upstream_test_answer)
    end
  end

  @fresh {:ok, %{status: 201, headers: [{"x-fresh", "yes"}], body: ~s({"fresh":true})}}

  setup %{conn: conn} do
    ScopedEnv.put_test_override(:upstream_play, StubSender)
    ScopedEnv.put_test_override(:editor_upstream_test_pid, self())
    ScopedEnv.put_test_override(:editor_upstream_test_answer, @fresh)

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
      )
      |> PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp edit(conn, tenant, role, pipeline) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, role))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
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
    render_async(view, 10_000)
  end

  # A called response over 64 KB goes to `PreviewUpstream.body_file/2`,
  # under `{root}/{tenant_id}`; a spilled body under `{root}/tenants/{tenant_id}`.
  # Both are this test's tenant's alone, so the test removes them.
  defp keep_files_in_scratch(tenant) do
    root = Alternera.BodyStorage.storage_root()

    on_exit(fn ->
      File.rm_rf(Path.join(root, tenant.id))
      File.rm_rf(Path.join([root, "tenants", tenant.id]))
    end)
  end

  test "the node sits in the Upstream card, between Before and After, on the recorded response",
       %{
         conn: conn,
         tenant: tenant
       } do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    # The Rewrite step stands in Before, the Upstream pivot in
    # Implementation, whose card carries the node in place of a plugin
    # form; the card's title names Upstream, the node does not again.
    assert has_element?(view, "#pipeline-step-before-0[data-plugin='rewrite']")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")

    assert has_element?(
             view,
             "#pipeline-section-implementation #pipeline-step-implementation-0-card-body #pipeline-upstream-node"
           )

    refute has_element?(view, "#pipeline-implementation-pivot")
    refute has_element?(view, "#pipeline-step-implementation-0-pivot")
    refute has_element?(view, "#pipeline-upstream-node span.font-medium", "Upstream")
    assert has_element?(view, "#pipeline-upstream-outside")

    assert has_element?(
             view,
             "#pipeline-upstream-forwarded",
             "GET https://shop.example.test/orders/7"
           )

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='recorded']",
             "The steps below run on the recorded response"
           )

    # The recorded response in use: its status, when, and its exchange.
    for id <- ["pipeline-upstream-output", "pipeline-preview-upstream-output"] do
      assert has_element?(view, "##{id}[data-source='recorded']", "200 from the upstream on")
      assert has_element?(view, "##{id}-exchange[href='/exchanges/#{exchange.id}']")
    end

    assert has_element?(
             view,
             "#pipeline-upstream-hint",
             "Call upstream now sends this request to shop.example.test once"
           )

    refute has_element?(view, "#pipeline-preview-upstream-hint")

    # A dashed rail in the request side's colour.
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
             "The steps below run on the recorded response"
           )

    refute has_element?(view, "#pipeline-preview-upstream button")
  end

  test "a request-side edit makes the recorded response stale", %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    view |> element("#pipeline-step-before-0-enabled") |> render_click()

    assert has_element?(
             view,
             "#pipeline-upstream-summary[data-state='stale']",
             "The steps below run on the recorded response, but the request has changed"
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

  test "a Continue card shows what came back: the linked exchange's response, no call, never stale",
       %{conn: conn, tenant: tenant} do
    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange, %{continue: true})
    view = edit(conn, tenant, "tenant_admin", pipeline)

    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='continue']")

    # Inner pipelines, then the upstream, answer here: the editor cannot
    # call that chain, so there is no call and no forwarded request.
    assert has_element?(
             view,
             "#pipeline-upstream-node span.font-medium",
             "Inner pipelines, then the upstream"
           )

    assert has_element?(
             view,
             "#pipeline-upstream-chain",
             "After runs on what comes back."
           )

    refute has_element?(view, "#pipeline-upstream-forwarded")
    refute has_element?(view, "#pipeline-upstream-call")
    refute has_element?(view, "#pipeline-upstream-hint")

    # The linked exchange's response is what came back; After runs on it.
    for id <- ["pipeline-upstream-output", "pipeline-preview-upstream-output"] do
      assert has_element?(view, "##{id}[data-source='recorded']", "200 came back on")
    end

    # A Before step that changes the request does not make it stale: the
    # chain's request is not this pipeline's.
    view |> element("#pipeline-step-before-0-enabled") |> render_click()

    for id <- ["pipeline-upstream", "pipeline-preview-upstream"] do
      assert has_element?(view, "##{id}-summary[data-state='recorded']")
      refute has_element?(view, "##{id}-stale-reason")
    end

    assert has_element?(
             view,
             "#pipeline-preview-upstream span.font-medium",
             "Inner pipelines, then the upstream"
           )
  end

  test "Call upstream now sends the request once and the response side runs on its response; Forget drops it",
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
             "The steps below run on the response from your call"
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

  describe "a pipeline not saved yet" do
    setup %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))

      {:ok, view, _html} =
        live(
          conn,
          "/pipelines/new/flow?pipeline_layout=parallel&" <>
            URI.encode_query(from_exchange: exchange.id)
        )

      {:ok, view: view, exchange: exchange}
    end

    test "can call the upstream, and the preview runs on the answer", %{view: view} do
      assert has_element?(view, "#pipeline-upstream-call:not([disabled])", "Call upstream now")

      call(view)

      assert_received {:sent, attrs}
      assert attrs.url == "https://shop.example.test/orders/7"
      assert has_element?(view, "#pipeline-upstream-summary[data-state='called']")
      assert has_element?(view, "#pipeline-preview-response-status", "201")

      # Editing the form keeps the held call.
      view
      |> form("form[phx-submit='save']", %{"pipeline" => %{"name" => "Held call"}})
      |> render_change()

      assert has_element?(view, "#pipeline-preview-response-status", "201")

      view |> element("#pipeline-upstream-forget") |> render_click()
      assert has_element?(view, "#pipeline-upstream-summary[data-state='recorded']")
      refute has_element?(view, "#pipeline-upstream-forget")
    end

    test "Create keeps the call on the new pipeline", %{view: view, tenant: tenant} do
      call(view)
      assert_received {:sent, _attrs}

      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{"name" => "Created with a call", "host_pattern" => "shop.example.test"}
      })
      |> render_submit()

      created =
        Pipeline
        |> Ash.Query.filter(name == "Created with a call")
        |> Ash.read_one!(tenant: tenant.id, authorize?: false)

      assert %{"__upstream__" => %{"record" => %{"response" => %{"status" => 201}}}} =
               stored_outputs(created)
    end

    test "a member who may not create pipelines is refused before anything is sent", %{
      tenant: tenant,
      exchange: exchange
    } do
      viewer = MaskingFixtures.member(tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden.Policy{}} =
               ApiActions.call_upstream(
                 %{exchange_id: exchange.id, pipeline: %{id: nil, tenant_id: tenant.id}},
                 %{actor: viewer, tenant: tenant.id}
               )

      refute_received {:sent, _attrs}
    end
  end

  describe "a preview against a body over 256 KB" do
    setup %{conn: conn, tenant: tenant} do
      big = ~s({"items":") <> String.duplicate("x", 300_000) <> ~s("})
      exchange = exchange(tenant, %{response_text_body: big})
      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
      {:ok, conn: conn, exchange: exchange}
    end

    test "runs in the background with an indicator, and the last change wins", %{
      conn: conn,
      exchange: exchange
    } do
      {:ok, view, _html} =
        live(
          conn,
          "/pipelines/new/flow?pipeline_layout=parallel&" <>
            URI.encode_query(from_exchange: exchange.id)
        )

      assert_eventually(
        fn ->
          render_async(view, 10_000)
          refute has_element?(view, "#pipeline-preview-updating")
          assert has_element?(view, "#pipeline-preview-response-status", "200")
        end,
        timeout: 10_000
      )

      # Two changes in a row: the second comes while the first preview runs
      # (or right after); either way the preview ends on the second.
      view
      |> form("form[phx-submit='save']", %{"pipeline" => %{"host_pattern" => "nope.example.test"}})
      |> render_change()

      view
      |> form("form[phx-submit='save']", %{"pipeline" => %{"host_pattern" => "shop.example.test"}})
      |> render_change()

      assert_eventually(
        fn ->
          render_async(view, 10_000)
          refute has_element?(view, "#pipeline-preview-updating")
          assert has_element?(view, "#pipeline-preview-match[data-matched='true']")
        end,
        timeout: 10_000
      )
    end
  end

  test "the sampling control is shown only for a response over 64 KB", %{
    conn: conn,
    tenant: tenant
  } do
    view = edit(conn, tenant, "tenant_admin", create_pipeline(tenant, exchange(tenant)))
    refute has_element?(view, "#pipeline-preview-sampling")
  end

  test "Add step carries its progress indicator", %{conn: conn, tenant: tenant} do
    view = edit(conn, tenant, "tenant_admin", create_pipeline(tenant, exchange(tenant)))
    assert has_element?(view, "#pipeline-add-step-before-adding", "Adding step")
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

  describe "an exchange of an answer-only reverse site (no upstream)" do
    setup %{tenant: tenant} do
      site =
        Alternera.Proxy.ReverseSite
        |> Ash.Changeset.for_create(
          :create,
          %{name: "answer-only", hostnames: ["shop.example.test"]},
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      %{exchange: exchange(tenant, %{direction: :reverse, reverse_site_id: site.id})}
    end

    # On an answer-only site the request reaches the site's 404 through a
    # Continue (the old `continue: true`); a pipeline without one makes
    # its own response and has no upstream node.

    test "shows the proxy's 404 instead of an upstream call", %{
      conn: conn,
      tenant: tenant,
      exchange: exchange
    } do
      pipeline = create_pipeline(tenant, exchange, %{continue: true})
      view = edit(conn, tenant, "tenant_admin", pipeline)

      assert has_element?(
               view,
               "#pipeline-upstream-summary[data-state='no_upstream']",
               "This site has no upstream: live traffic gets the proxy's 404 Not Found"
             )

      # A Continue's card names no call (only an Upstream's does).
      refute has_element?(view, "#pipeline-upstream-forwarded")
      refute has_element?(view, "#pipeline-upstream-call")
      assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='no_upstream']")
      assert has_element?(view, "#pipeline-preview-response-status", "404")
    end

    test "a step that moves the request to another host keeps the upstream call", %{
      conn: conn,
      tenant: tenant,
      exchange: exchange
    } do
      pipeline =
        create_pipeline(tenant, exchange, %{
          continue: true,
          on_receive: [
            %{
              "id" => "move",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "rewrite_host", "target_host" => "other.example.test"}]
              }
            }
          ]
        })

      view = edit(conn, tenant, "tenant_admin", pipeline)

      refute has_element?(view, "#pipeline-upstream-summary[data-state='no_upstream']")
      assert has_element?(view, "#pipeline-preview-request-url", "other.example.test")
    end

    test "a step that answers keeps the answered state", %{
      conn: conn,
      tenant: tenant,
      exchange: exchange
    } do
      pipeline =
        create_pipeline(tenant, exchange, %{
          continue: true,
          on_receive: [
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 204}}
          ]
        })

      view = edit(conn, tenant, "tenant_admin", pipeline)

      assert has_element?(view, "#pipeline-upstream-summary[data-state='answered']")
    end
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
    ScopedEnv.put_test_override(:editor_upstream_test_answer, {:error, "connection refused"})

    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    call(view)

    assert_received {:sent, _attrs}
    assert has_element?(view, "#pipeline-upstream-call-error", "connection refused")
    assert has_element?(view, "#pipeline-upstream-summary[data-state='recorded']")
    assert stored_outputs(pipeline) == %{}
  end

  test "a Script step's starter builds from the called response when the recording is cut", %{
    conn: conn,
    tenant: tenant
  } do
    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

    exchange =
      exchange(tenant, %{response_text_body: ~s({"ok":tr), response_is_truncated: true})

    ScopedEnv.put_test_override(
      :editor_upstream_test_answer,
      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"customers":[{"id":1}],"total":1})
       }}
    )

    conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))

    {:ok, view, _html} =
      live(
        conn,
        "/pipelines/new/flow?pipeline_layout=parallel&" <>
          URI.encode_query(from_exchange: exchange.id)
      )

    call(view)
    assert_received {:sent, _attrs}

    view
    |> element("#pipeline-add-step-after")
    |> render_change(%{
      "_target" => ["add_step", "after"],
      "add_step" => %{"after" => "script"}
    })

    source =
      view
      |> element("#pipeline-step-after-0-source")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert source =~ "json.decode(res.body, { lazy = false })"
    assert source =~ ~s("total", input.total)
  end

  describe "a large called response" do
    @large ~s({"items":") <> String.duplicate("x", 300_000) <> ~s("})

    setup %{tenant: tenant} do
      keep_files_in_scratch(tenant)

      ScopedEnv.put_test_override(
        :editor_upstream_test_answer,
        {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: @large}}
      )

      :ok
    end

    defp copy_bytes(view) do
      view
      |> element("#pipeline-preview-upstream-copy")
      |> render()
      |> byte_size()
    end

    test "shows only its first 64 KB in the call as saved, before the pipeline is saved", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = exchange(tenant)
      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))

      {:ok, view, _html} =
        live(
          conn,
          "/pipelines/new/flow?pipeline_layout=parallel&" <>
            URI.encode_query(from_exchange: exchange.id)
        )

      call(view)
      assert_received {:sent, _attrs}
      # Over 256 KB the preview runs in the background after the call.
      render_async(view, 10_000)

      assert copy_bytes(view) < 100_000
      assert has_element?(view, "#pipeline-preview-upstream-copy", "The first 64 KB of")
    end

    test "names the file it is kept in once saved", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = create_pipeline(tenant, exchange)
      view = edit(conn, tenant, "tenant_admin", pipeline)

      call(view)
      assert_received {:sent, _attrs}
      render_async(view, 10_000)

      assert has_element?(
               view,
               "#pipeline-preview-upstream-copy",
               "Kept in a file, #{byte_size(@large)} bytes"
             )

      assert copy_bytes(view) < 100_000
    end
  end

  defp preview_text(view) do
    if has_element?(view, "#pipeline-preview"),
      do:
        view
        |> element("#pipeline-preview")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.slice(0, 600),
      else: "(no preview panel)"
  end

  describe "sampling a large JSON response" do
    setup %{conn: conn, tenant: tenant} do
      update_tenant_and_sync(tenant, %{body_transformations_enabled: true})
      items = for i <- 1..4000, do: %{"id" => i, "notes" => String.duplicate("n", 150)}
      body = Jason.encode!(%{"items" => items})

      exchange = exchange(tenant, %{response_text_body: body})
      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))

      {:ok, view, _html} =
        live(
          conn,
          "/pipelines/new/flow?pipeline_layout=parallel&" <>
            URI.encode_query(from_exchange: exchange.id)
        )

      # The large body's preview runs in the background and, under load, can
      # land after one `render_async`: wait until its sample shows.
      assert_eventually(
        fn ->
          render_async(view, 10_000)

          # On a failure, say what the preview showed instead.
          assert has_element?(view, "#pipeline-preview-body-response-sampled"),
                 "no sample; the preview shows: " <> preview_text(view)
        end,
        timeout: 10_000
      )

      {:ok, view: view}
    end

    @sampled "#pipeline-preview-body-response-sampled"

    defp add_script(view) do
      view
      |> element("#pipeline-add-step-after")
      |> render_change(%{
        "_target" => ["add_step", "after"],
        "add_step" => %{"after" => "script"}
      })

      render_async(view, 10_000)
      view
    end

    test "a body no step runs on is shown as its sample, said so", %{view: view} do
      assert has_element?(view, "#pipeline-preview-sampling", "over 64 KB")
      assert has_element?(view, @sampled, "first 10 items of each array")

      assert has_element?(
               view,
               "#pipeline-preview-body-response-passed-body-container",
               "Body (sample)"
             )

      assert has_element?(
               view,
               "#pipeline-preview-body-response-section-status",
               "no body step · on a sample"
             )
    end

    test "the step editors' field suggestions come from the sample", %{view: view} do
      add_script(view)

      [fields] =
        view
        |> element("[data-step-editor='script'] [data-fields]")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-fields")

      paths = Jason.decode!(fields)
      assert "$.items.9.notes" in paths
      refute "$.items.10" in paths
    end

    test "says so, and runs once on the full body on request", %{view: view} do
      add_script(view)
      assert has_element?(view, @sampled, "first 10 items of each array")
      assert has_element?(view, "#pipeline-preview-body-response-section-status", "on a sample")

      view |> element("#{@sampled}-full") |> render_click()

      assert_eventually(
        fn ->
          render_async(view, 10_000)
          refute has_element?(view, @sampled)
          assert has_element?(view, "#pipeline-preview-full-body")
        end,
        timeout: 10_000
      )
    end

    test "the controls turn it off and change what is kept", %{view: view} do
      add_script(view)

      view
      |> form("#pipeline-preview-sampling", %{
        "sampling" => %{"enabled" => "true", "max_items" => "3"}
      })
      |> render_change()

      assert_eventually(
        fn ->
          render_async(view, 10_000)
          assert has_element?(view, @sampled, "first 3 items of each array")
        end,
        timeout: 10_000
      )

      view
      |> form("#pipeline-preview-sampling", %{"sampling" => %{"enabled" => "false"}})
      |> render_change()

      assert_eventually(
        fn ->
          render_async(view, 10_000)
          refute has_element?(view, @sampled)
          refute has_element?(view, "#pipeline-preview-full-body")
        end,
        timeout: 10_000
      )
    end
  end

  test "a background preview in flight never overwrites a later one", %{
    conn: conn,
    tenant: tenant
  } do
    keep_files_in_scratch(tenant)
    big = ~s({"items":") <> String.duplicate("x", 300_000) <> ~s("})

    ScopedEnv.put_test_override(
      :editor_upstream_test_answer,
      {:ok, %{status: 201, headers: [{"content-type", "application/json"}], body: big}}
    )

    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, "tenant_admin", pipeline)

    # The call's 300 KB answer makes the preview run in the background...
    # Waited for until it shows: on a loaded runner the call's answer and
    # the background run it starts can each land after one `render_async`.
    view |> element("#pipeline-upstream-call") |> render_click()

    assert_eventually(
      fn ->
        render_async(view, 10_000)
        assert has_element?(view, "#pipeline-preview-response-status", "201")
      end,
      timeout: 10_000
    )

    # ...and forgetting it, while a run may be in flight, previews the
    # small recorded response synchronously: that result must stand.
    view |> element("#pipeline-upstream-forget") |> render_click()
    render_async(view, 10_000)
    render_async(view, 10_000)

    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='recorded']")
    assert has_element?(view, "#pipeline-preview-response-status", "200")
    refute has_element?(view, "#pipeline-preview-updating")
  end
end
