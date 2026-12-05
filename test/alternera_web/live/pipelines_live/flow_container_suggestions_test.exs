defmodule AlterneraWeb.PipelinesLive.FlowContainerSuggestionsTest do
  @moduledoc """
  What the flow's container panel (`FlowContainerPanel`, under
  `FlowContainerEditor`) suggests: a catch's Errors the error types, a
  cache's Key the `${…}` references and its Store the tenant's store names,
  a response cache's Statuses the common statuses, and a Throttle's Name
  the names the other pipelines share.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Plugin.Provisional.ResponseCache

  @rewrite %{"plugin" => "rewrite", "settings" => %{"rewrites" => []}}

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-suggest-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, _config} =
      StoreConfig.create(%{tenant_id: tenant.id, name: "orders-cache"},
        authorize?: false,
        tenant: tenant.id
      )

    create_pipeline(tenant, "Partner", [
      %{
        "type" => "around",
        "plugin" => "throttle",
        "settings" => %{"name" => "partner-erp", "max_concurrent" => 2},
        "id" => "t",
        "steps" => [Map.put(@rewrite, "id", "r0")]
      }
    ])

    pipeline =
      create_pipeline(
        tenant,
        "Main",
        [
          %{
            "type" => "try",
            "id" => "attempt",
            "steps" => [Map.put(@rewrite, "id", "r1")],
            "catches" => [%{"errors" => ["timeout"], "steps" => [], "then" => "continue"}]
          },
          %{
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{},
            "id" => "kept",
            "steps" => [Map.put(@rewrite, "id", "r2")]
          },
          %{
            "type" => "around",
            "plugin" => "throttle",
            "settings" => %{"max_concurrent" => 1},
            "id" => "turns",
            "steps" => [Map.put(@rewrite, "id", "r3")]
          }
        ],
        [
          %{
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{},
            "id" => "rc",
            "steps" => [%{"id" => "up", "type" => "upstream"}]
          }
        ]
      )

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  defp create_pipeline(tenant, name, before, implementation \\ nil) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "#{name} #{System.unique_integer([:positive])}",
        host_pattern:
          "#{String.downcase(name)}-#{System.unique_integer([:positive])}.example.com",
        priority: 50,
        before: before,
        implementation: implementation || [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp open(conn, pipeline, path) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})
    render_hook(view, "select_node", %{"path" => path})
    view
  end

  defp field(view, id) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-flow-container-#{id}")
  end

  defp suggested(view, id) do
    case LazyHTML.attribute(field(view, id), "data-suggestions") do
      [json] -> json |> Jason.decode!() |> Enum.map(&if(is_map(&1), do: &1["value"], else: &1))
      [] -> nil
    end
  end

  defp mode(view, id), do: LazyHTML.attribute(field(view, id), "data-suggest-mode")

  test "a catch's Errors suggest the error types, as a list", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline, "before/0")

    values = suggested(view, "catch-0-errors")
    assert "*" in values
    assert "timeout" in values
    assert mode(view, "catch-0-errors") == ["list"]
  end

  test "a cache's Key and Store", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline, "before/1")

    key = suggested(view, "cache-key")
    assert hd(key) == ResponseCache.default_key()
    assert ~w(method path scheme host port query) -- key == []
    assert "header.accept" in key
    refute "request_id" in key
    assert mode(view, "cache-key") == ["template"]

    assert has_element?(
             view,
             "#pipeline-flow-container-cache-key-hint",
             "Left empty, the key is the method and the full URL: ${method} ${scheme}"
           )

    assert has_element?(
             view,
             "#pipeline-flow-container-cache-key[placeholder='Empty: method and full URL']"
           )

    assert suggested(view, "cache-store") == ["orders-cache"]
  end

  test "a response cache's Statuses", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline, "implementation/0")

    assert "200" in suggested(view, "cache-statuses")
    assert mode(view, "cache-statuses") == ["list"]
  end

  test "a Throttle's Name is offered the names other pipelines use", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, "before/2")
    assert "partner-erp" in suggested(view, "guard-name")
  end
end
