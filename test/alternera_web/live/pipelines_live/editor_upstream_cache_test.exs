defmodule AlterneraWeb.PipelinesLive.EditorUpstreamCacheTest do
  @moduledoc """
  The Upstream card's "Cache its response" (`#pipeline-upstream-add-cache`):
  the pivot Upstream, bare in Implementation or alone in its Try, wrapped
  in a new cache in one click, the response cache; and the response
  cache's "Remove the cache" (`#pipeline-cache-unwrap-<path>`), which puts
  the bare Upstream back. Both are ordinary draft changes.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.Editor

  @upstream %{"id" => "origin", "type" => "upstream", "description" => "The origin"}
  @add "#pipeline-upstream-add-cache"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Upstream Cache #{System.unique_integer([:positive])}"})
    user = create_user(%{current_tenant_id: tenant.id})

    Alternera.LogLevelHelpers.raise_module_level(Editor, :error)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp pipeline!(tenant, implementation) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Upstream Cache #{System.unique_integer([:positive])}",
          host_pattern: "upstream-cache.example.com",
          priority: 50,
          implementation: implementation
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    pipeline
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp settle(tenant, pipeline) do
    _ = :sys.get_state(Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)))
    :ok
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  test "a bare Upstream is wrapped in a response cache, kept as it was, and saved", ctx do
    pipeline = pipeline!(ctx.tenant, [@upstream])
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-implementation-0 #{@add}")
    upstream_key = view |> element("#pipeline-step-implementation-0") |> render()
    [_, upstream_key] = Regex.run(~r/data-node-key="([^"]+)"/, upstream_key)

    view |> element(@add) |> render_click()

    # The cache stands where the Upstream stood, with its response rules;
    # the Upstream inside keeps its key and id.
    assert has_element?(view, "#pipeline-step-implementation-0-cache-response")

    assert has_element?(
             view,
             "#pipeline-step-implementation-0-cache-0[data-plugin='upstream'][data-node-key='#{upstream_key}']"
           )

    assert has_element?(view, "#pipeline-section-implementation[data-state='upstream']")
    refute has_element?(view, @add)
    assert has_element?(view, "#pipeline-cache-unwrap-implementation-0")

    # An ordinary draft change.
    settle(ctx.tenant, pipeline)
    _ = render(view)
    assert has_element?(view, "#editing-draft-changes")

    save(view, pipeline)

    stored = stored(pipeline, ctx.tenant)

    assert [
             %{
               "type" => "around",
               "plugin" => "response_cache",
               "settings" => %{},
               "id" => "cache-" <> _,
               "steps" => [%{"type" => "upstream", "id" => "origin"} = upstream]
             }
           ] = Flow.get(stored, :implementation)

    assert upstream["description"] == "The origin"
    assert Flow.pivot_kind(stored) == :upstream
    assert Flow.pivot_cache?(hd(Flow.get(stored, :implementation)))
  end

  test "Remove the cache puts the bare Upstream back", ctx do
    pipeline =
      pipeline!(ctx.tenant, [
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "id" => "rc",
          "steps" => [@upstream]
        }
      ])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, @add)
    view |> element("#pipeline-cache-unwrap-implementation-0") |> render_click()

    refute has_element?(view, "#pipeline-step-implementation-0-cache-response")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
    assert has_element?(view, @add)

    save(view, pipeline)

    assert [%{"type" => "upstream", "id" => "origin"}] =
             Flow.get(stored(pipeline, ctx.tenant), :implementation)
  end

  test "Discard draft undoes the wrap", ctx do
    pipeline = pipeline!(ctx.tenant, [@upstream])
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element(@add) |> render_click()
    settle(ctx.tenant, pipeline)
    assert has_element?(view, "#pipeline-step-implementation-0-cache-response")

    view |> element("#editing-discard") |> render_click()
    view |> element("#editing-discard-confirm") |> render_click()
    settle(ctx.tenant, pipeline)
    _ = render(view)

    refute has_element?(view, "#pipeline-step-implementation-0-cache-response")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
  end

  test "the Upstream alone in a Try is wrapped inside the Try", ctx do
    pipeline =
      pipeline!(ctx.tenant, [
        %{
          "type" => "try",
          "id" => "guard",
          "steps" => [@upstream],
          "catches" => [%{"errors" => ["upstream_error"], "steps" => [], "then" => "propagate"}]
        }
      ])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-implementation-0-try-0 #{@add}")
    view |> element(@add) |> render_click()

    assert has_element?(view, "#pipeline-step-implementation-0-try-0-cache-response")

    assert has_element?(
             view,
             "#pipeline-step-implementation-0-try-0-cache-0[data-plugin='upstream']"
           )

    assert has_element?(view, "#pipeline-cache-unwrap-implementation-0-try-0")

    save(view, pipeline)

    assert [
             %{
               "type" => "try",
               "steps" => [
                 %{
                   "type" => "around",
                   "plugin" => "response_cache",
                   "settings" => %{},
                   "steps" => [%{"id" => "origin"}]
                 }
               ]
             }
           ] = Flow.get(stored(pipeline, ctx.tenant), :implementation)

    view |> element("#pipeline-cache-unwrap-implementation-0-try-0") |> render_click()
    assert has_element?(view, "#pipeline-step-implementation-0-try-0[data-plugin='upstream']")
  end

  test "no button on a Continue", ctx do
    pipeline = pipeline!(ctx.tenant, [%{"id" => "continue", "type" => "continue"}])
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-section-implementation[data-state='continue']")
    refute has_element?(view, @add)
  end

  test "an event pushed by hand when the Upstream is already cached changes nothing", ctx do
    pipeline =
      pipeline!(ctx.tenant, [
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "id" => "rc",
          "steps" => [@upstream]
        }
      ])

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_click("cache_upstream", %{})

    assert has_element?(view, "#pipeline-step-implementation-0-cache-0[data-plugin='upstream']")
    refute has_element?(view, "#pipeline-step-implementation-0-cache-0-cache-response")
  end
end
