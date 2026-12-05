defmodule AlterneraWeb.PipelinesLive.FlowGuardsTest do
  @moduledoc """
  The Throttle and Circuit breaker containers in the flow: drawn on the
  canvas with their name, summary and lane; added from the step picker
  beside Cache; their settings edited in the details
  (`FlowContainerPanel`, each a `set_guard` on the draft); and kept
  through the Text layout's YAML.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-guards-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow guards #{System.unique_integer([:positive])}",
          host_pattern: "flow-guards-#{tenant.id}.example.com",
          priority: 50,
          before: [
            %{
              "id" => "turns",
              "type" => "around",
              "plugin" => "throttle",
              "settings" => %{
                "name" => "partner",
                "calls" => 25,
                "per_ms" => 5000,
                "max_concurrent" => 5
              },
              "steps" => [
                %{"id" => "inner", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
              ]
            },
            %{
              "id" => "breaker",
              "type" => "around",
              "plugin" => "circuit_breaker",
              "settings" => %{},
              "steps" => [
                %{"id" => "inner-2", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
              ]
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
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

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp stored(tenant, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

  defp draft_document(key),
    do: key |> Sessions.lookup() |> Session.snapshot() |> Map.fetch!(:document)

  defp doc_node(key, id), do: Enum.find(draft_document(key)["before"], &(&1["id"] == id))

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view
  end

  defp edit(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  @form "form[id^='pipeline-flow-container-guard-fields-']"

  test "the canvas draws each as a container with its summary and its lane",
       %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(
             view,
             "#pipeline-flow-node-before\\/0.alternera-flow-container",
             "Throttle"
           )

    assert has_element?(
             view,
             "#pipeline-flow-node-before\\/0 .alternera-flow-node-summary",
             "partner · 25 per 5 s · 5 at a time"
           )

    assert has_element?(view, "[data-flow-node='before/0/throttle/0']")

    assert has_element?(
             view,
             "#pipeline-flow-node-before\\/1.alternera-flow-container",
             "Circuit breaker"
           )

    assert has_element?(
             view,
             "#pipeline-flow-node-before\\/1 .alternera-flow-node-summary",
             "opens after 5 failures for 30 s"
           )

    assert has_element?(view, "[data-flow-node='before/1/circuit_breaker/0']")
  end

  test "the picker offers both, and a pick adds an empty one to the draft",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()

    render_hook(view, "flow_add_at", %{"list" => "after", "index" => "0"})
    assert has_element?(view, "#pipeline-flow-add-container-throttle", "Throttle")
    assert has_element?(view, "#pipeline-flow-add-container-circuit_breaker", "Circuit breaker")

    view |> element("#pipeline-flow-add-container-throttle") |> render_click()

    assert [%{"type" => "around", "plugin" => "throttle", "settings" => %{}, "steps" => []}] =
             draft_document(key)["after"]

    render_hook(view, "flow_add_at", %{"list" => "after", "index" => "1"})
    view |> element("#pipeline-flow-add-container-circuit_breaker") |> render_click()

    assert [
             %{"type" => "around", "plugin" => "throttle"},
             %{
               "type" => "around",
               "plugin" => "circuit_breaker",
               "settings" => %{},
               "steps" => []
             }
           ] = draft_document(key)["after"]

    # A step goes into its lane.
    render_hook(view, "flow_add_at", %{"list" => "after/1/circuit_breaker", "index" => "0"})
    view |> element("#pipeline-flow-add-rewrite") |> render_click()

    assert [_, %{"steps" => [%{"plugin" => "rewrite"}]}] = draft_document(key)["after"]
  end

  test "a throttle's settings, and Save",
       %{conn: conn, pipeline: pipeline, tenant: tenant, key: key} do
    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/0"})

    assert has_element?(view, "#pipeline-flow-container-guard-calls[value='25']")
    assert has_element?(view, "#pipeline-flow-container-guard-max_wait_ms[placeholder='10000']")
    refute has_element?(view, "#pipeline-flow-container-guard-retry_after")

    view
    |> element(@form)
    |> render_change(%{
      "_target" => ["max_wait_ms"],
      "path" => "before/0",
      "max_wait_ms" => "2000"
    })

    view
    |> element(@form)
    |> render_change(%{
      "_target" => ["max_concurrent"],
      "path" => "before/0",
      "max_concurrent" => ""
    })

    throttle = doc_node(key, "turns")["settings"]
    assert throttle["max_wait_ms"] == 2000
    refute Map.has_key?(throttle, "max_concurrent")

    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert [
             %{
               "type" => "around",
               "plugin" => "throttle",
               "settings" => %{"max_wait_ms" => 2000, "calls" => 25} = saved
             },
             _breaker
           ] = stored(tenant, pipeline).before

    refute Map.has_key?(saved, "max_concurrent")
  end

  test "a circuit breaker's numbers and outcomes",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/1"})

    assert has_element?(view, "#pipeline-flow-container-guard-failures[placeholder='5']")
    assert has_element?(view, "#pipeline-flow-container-guard-on-5xx[checked]")
    refute has_element?(view, "#pipeline-flow-container-guard-on-tls[checked]")

    view
    |> element(@form)
    |> render_change(%{"_target" => ["failures"], "path" => "before/1", "failures" => "3"})

    view
    |> element(@form)
    |> render_change(%{
      "_target" => ["on", "tls"],
      "path" => "before/1",
      "on" => %{"tls" => "true"}
    })

    view
    |> element(@form)
    |> render_change(%{
      "_target" => ["on", "timeout"],
      "path" => "before/1",
      "on" => %{"timeout" => "false"}
    })

    breaker = doc_node(key, "breaker")["settings"]
    assert breaker["failures"] == 3
    assert breaker["on"] == ["5xx", "connection", "tls"]
  end

  test "the Text layout writes them as YAML, and reads them back into the draft",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = open(conn, pipeline)
    view |> element("#pipeline-flow-layout-text") |> render_click()

    text =
      view
      |> element("#pipeline-text-source")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert text =~ "plugin: throttle"
    assert text =~ "plugin: circuit_breaker"
    assert text =~ "max_concurrent: 5"

    changed =
      text
      |> String.replace("max_concurrent: 5", "max_concurrent: 7")
      |> String.replace(
        ~r/plugin: circuit_breaker\n(\s+)configuration: \{\}\n/,
        "plugin: circuit_breaker\n\\1configuration:\n\\1  failures: 4\n"
      )

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => changed})

    assert_push_event(view, "pipeline_text:diagnostics", %{diagnostics: []})

    assert doc_node(key, "turns")["settings"]["max_concurrent"] == 7
    assert doc_node(key, "breaker")["settings"]["failures"] == 4
    assert [%{"plugin" => "rewrite"}] = doc_node(key, "breaker")["steps"]
  end
end
