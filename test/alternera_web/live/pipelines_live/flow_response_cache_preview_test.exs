defmodule AlterneraWeb.PipelinesLive.FlowResponseCachePreviewTest do
  @moduledoc """
  A pipeline with a response cache in the flow's Preview
  (`FlowState.toggle_ignore_cache/1`, `FlowState.clear_response_caches/1`):
  the dry run reads a stored entry, and its Response cache step shows the
  hit as a cache does (`CacheOutcome`); Ignore cached entries runs it as a
  miss; Clear cached responses empties the saved pipeline's store on this
  instance, says how many entries went and runs it again. A pipeline
  without a response cache shows neither.
  """

  # Each test's editing session and response cache stores are keyed by its
  # own tenant and pipeline, and its sessions are stopped when it exits, so
  # nothing it clears or reads is another test's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store.ResponseFill

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-cache-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, before, after_nodes) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Flow cache #{System.unique_integer([:positive])}",
        host_pattern: "flow-cache-#{tenant.id}.example.com",
        priority: 50,
        before: before,
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
        after: after_nodes
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp cached_pipeline(tenant) do
    create_pipeline(
      tenant,
      [%{"id" => "rc", "plugin" => "response_cache", "settings" => %{"key" => "fixed"}}],
      [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}]
    )
  end

  # One entry in the saved pipeline's store, as traffic would leave it: a
  # miss on the request side, its Close keeping the response, the door
  # storing the upstream's body.
  defp seed_entry(pipeline, stored \\ nil) do
    prepared =
      %{id: pipeline.id, name: pipeline.name, tenant_id: pipeline.tenant_id}
      |> Map.merge(
        Runner.prepare(Flow.sections(pipeline), %{
          tenant_id: pipeline.tenant_id,
          pipeline_id: pipeline.id
        })
      )

    request = %{
      id: "seed",
      method: "GET",
      host: "h",
      url: "http://h/rates",
      path: "/rates",
      headers: %{},
      pipeline_owner: self()
    }

    {request, applied} =
      Task.async(fn ->
        result = Runner.run_request(prepared, request)
        Runner.finish_cascade(result.message, [Runner.applied(prepared, result)])
      end)
      |> Task.await(5_000)

    result =
      Runner.run_response(
        applied,
        %{status: 200, headers: %{"content-type" => "text/plain"}},
        Runner.exchange(request)
      )

    fills = Runner.response_fills(result.exchange)
    assert fills != []

    for fill <- fills do
      ResponseFill.store(
        fill,
        stored ||
          %{
            status: 200,
            headers: [{"Content-Type", "text/plain"}],
            body: "cached",
            trailers: []
          }
      )
    end
  end

  defp open(conn, tenant, pipeline) do
    exchange =
      create_http_exchange(tenant, %{
        method: "GET",
        url: "https://flow-cache-#{tenant.id}.example.com/rates",
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
    render_hook(view, "select_node", %{"path" => "before/0"})
    view
  end

  defp lookup(view) do
    render_async(view)

    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-flow-preview-steps [data-step-outcome]")
    |> LazyHTML.attribute("data-step-outcome")
    |> List.first()
  end

  test "the dry run reads a stored entry; Ignore cached entries misses",
       %{conn: conn, tenant: tenant} do
    pipeline = cached_pipeline(tenant)
    seed_entry(pipeline)
    view = open(conn, tenant, pipeline)

    assert lookup(view) == "hit"
    assert has_element?(view, "#pipeline-flow-preview-steps", "key fixed")
    assert has_element?(view, "#pipeline-flow-ignore-cache[aria-checked='false']")

    view |> element("#pipeline-flow-ignore-cache") |> render_click()
    assert lookup(view) == "miss"
    assert has_element?(view, "#pipeline-flow-ignore-cache[aria-checked='true']")
    assert has_element?(view, "#pipeline-flow-preview-steps", "cached entries ignored")

    view |> element("#pipeline-flow-ignore-cache") |> render_click()
    assert lookup(view) == "hit"
  end

  test "Clear cached responses empties the saved pipeline's store and runs again",
       %{conn: conn, tenant: tenant} do
    pipeline = cached_pipeline(tenant)
    seed_entry(pipeline)
    view = open(conn, tenant, pipeline)
    assert lookup(view) == "hit"

    assert view |> element("#pipeline-flow-clear-caches") |> render() =~ "data-confirm"

    view |> element("#pipeline-flow-clear-caches") |> render_click()
    assert lookup(view) == "miss"

    assert has_element?(
             view,
             "#pipeline-flow-edit-inline-notice",
             "Cleared 1 cached response on this instance."
           )

    view |> element("#pipeline-flow-clear-caches") |> render_click()
    assert has_element?(view, "#pipeline-flow-edit-inline-notice", "No cached responses to clear")
  end

  test "a hit stored deflate-coded is decoded before After's body steps, as traffic does",
       %{conn: conn, tenant: tenant} do
    script = %{
      "id" => "script-1",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" =>
          "local input = json.decode(res.body)\nreturn json.encode(obj(\"rate\", input.rate))"
      }
    }

    pipeline =
      create_pipeline(
        tenant,
        [%{"id" => "rc", "plugin" => "response_cache", "settings" => %{"key" => "fixed"}}],
        [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}, script]
      )

    # As the upstream sent it: deflate-coded JSON, kept as it came.
    seed_entry(pipeline, %{
      status: 200,
      headers: [{"Content-Type", "application/json"}, {"Content-Encoding", "deflate"}],
      body: :zlib.compress(~s({"rate":1.5})),
      trailers: []
    })

    view = open(conn, tenant, pipeline)
    assert lookup(view) == "hit"

    render_hook(view, "select_node", %{"path" => "after/1"})
    render_async(view)

    refute render(view) =~ "unexpected byte"
    refute has_element?(view, ~s|#pipeline-flow-preview-steps [data-step-outcome="failed"]|)
    assert has_element?(view, ~s|#pipeline-flow-preview-steps [data-step-outcome="applied"]|)
  end

  test "a pipeline without a response cache shows neither", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [], [])
    view = open(conn, tenant, pipeline)
    render_async(view)

    assert has_element?(view, "#pipeline-flow-inputs-button")
    refute has_element?(view, "#pipeline-flow-ignore-cache")
    refute has_element?(view, "#pipeline-flow-clear-caches")
  end
end
