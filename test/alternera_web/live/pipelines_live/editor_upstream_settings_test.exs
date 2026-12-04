defmodule AlterneraWeb.PipelinesLive.EditorUpstreamSettingsTest do
  @moduledoc """
  The pipeline editor's upstream node where it follows the tenant's
  body-transformation gate (a Script step's starter from a called
  response, the sampling of a large JSON response) or holds a called
  response in a file (a large called response, a background preview in
  flight). The rest of the upstream node is in
  `AlterneraWeb.PipelinesLive.EditorUpstreamTest`.
  """

  # async: false — the body-transformation gate reaches the LiveView only
  # through the application-wide `SettingsCache` (it does not inherit an
  # async test's isolated instance), and `BodySpoolHelpers.spool_storage/0`
  # points the global `:storage_paths` config at a scratch directory.
  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.ScopedEnv

  defmodule StubSender do
    @moduledoc false

    # Tells the test, whose pid its override holds, what it sent; answers
    # what the override holds.
    def replay(attrs, _opts) do
      send(ScopedEnv.get(:editor_upstream_settings_test_pid), {:sent, attrs})
      ScopedEnv.get(:editor_upstream_test_answer)
    end
  end

  setup %{conn: conn} do
    ScopedEnv.put_test_override(:upstream_play, StubSender)
    ScopedEnv.put_test_override(:editor_upstream_settings_test_pid, self())

    ScopedEnv.put_test_override(
      :editor_upstream_test_answer,
      {:ok, %{status: 201, headers: [{"x-fresh", "yes"}], body: ~s({"fresh":true})}}
    )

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

  # A disabled Rewrite step, as in `EditorUpstreamTest`.
  @rewrite %{
    "id" => "add-header",
    "plugin" => "rewrite",
    "enabled" => false,
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Added" => "1"}}]}
  }

  defp create_pipeline(tenant, exchange) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Upstream #{System.unique_integer([:positive])}",
        host_pattern: "shop.example.test",
        priority: 50,
        source_exchange_id: exchange.id,
        on_receive: [@rewrite]
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp edit(conn, tenant, pipeline) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp call(view) do
    view |> element("#pipeline-upstream-call") |> render_click()
    render_async(view)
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

    assert source =~ "json.decode(res.body)"
    assert source =~ ~s("total", input.total)
  end

  describe "a large called response" do
    @large ~s({"items":") <> String.duplicate("x", 300_000) <> ~s("})

    setup do
      Alternera.BodySpoolHelpers.spool_storage()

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
      render_async(view)

      assert copy_bytes(view) < 100_000
      assert has_element?(view, "#pipeline-preview-upstream-copy", "The first 64 KB of")
    end

    test "names the file it is kept in once saved", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = create_pipeline(tenant, exchange)
      view = edit(conn, tenant, pipeline)

      call(view)
      assert_received {:sent, _attrs}
      render_async(view)

      assert has_element?(
               view,
               "#pipeline-preview-upstream-copy",
               "Kept in a file, #{byte_size(@large)} bytes"
             )

      assert copy_bytes(view) < 100_000
    end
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

      render_async(view)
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

      render_async(view)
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
      render_async(view)

      refute has_element?(view, @sampled)
      assert has_element?(view, "#pipeline-preview-full-body")
    end

    test "the controls turn it off and change what is kept", %{view: view} do
      add_script(view)

      view
      |> form("#pipeline-preview-sampling", %{
        "sampling" => %{"enabled" => "true", "max_items" => "3"}
      })
      |> render_change()

      render_async(view)
      assert has_element?(view, @sampled, "first 3 items of each array")

      view
      |> form("#pipeline-preview-sampling", %{"sampling" => %{"enabled" => "false"}})
      |> render_change()

      render_async(view)
      refute has_element?(view, @sampled)
      refute has_element?(view, "#pipeline-preview-full-body")
    end
  end

  test "a background preview in flight never overwrites a later one", %{
    conn: conn,
    tenant: tenant
  } do
    Alternera.BodySpoolHelpers.spool_storage()
    big = ~s({"items":") <> String.duplicate("x", 300_000) <> ~s("})

    ScopedEnv.put_test_override(
      :editor_upstream_test_answer,
      {:ok, %{status: 201, headers: [{"content-type", "application/json"}], body: big}}
    )

    exchange = exchange(tenant)
    pipeline = create_pipeline(tenant, exchange)
    view = edit(conn, tenant, pipeline)

    # The call's 300 KB answer makes the preview run in the background...
    # Waited for up to 5 s, not the default 100 ms: on a loaded runner the
    # background run of a 300 KB body takes longer, and the assertion then
    # read the page before the result landed.
    view |> element("#pipeline-upstream-call") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#pipeline-preview-response-status", "201")

    # ...and forgetting it, while a run may be in flight, previews the
    # small recorded response synchronously: that result must stand.
    view |> element("#pipeline-upstream-forget") |> render_click()
    render_async(view, 5_000)
    render_async(view, 5_000)

    assert has_element?(view, "#pipeline-preview-upstream-summary[data-state='recorded']")
    assert has_element?(view, "#pipeline-preview-response-status", "200")
    refute has_element?(view, "#pipeline-preview-updating")
  end
end
