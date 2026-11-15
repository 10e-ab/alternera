defmodule AlterneraProxyWeb.PipelinesLive.EditorGuardsTest do
  @moduledoc """
  The Throttle and Circuit breaker containers in the pipeline editor
  (`Editor.StepBodies.guard_body/1`): added from the Add step... picker
  beside Cache, their settings edited one field at a time (each a
  `set_guard` in the editing session), a breaker's outcome checkboxes, the card's summary, and a save and reload
  that keep them.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Guards Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "guards_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Guards #{System.unique_integer([:positive])}",
          host_pattern: "guards.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp request_steps(pipeline), do: Flow.split(pipeline).request

  defp add_step(view, plugin, list_dom, list_key) do
    view
    |> element("#pipeline-add-step-#{list_dom}")
    |> render_change(%{"_target" => ["add_step", list_key], "add_step" => %{list_key => plugin}})
  end

  defp attribute(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp list_key(view, list_dom),
    do: attribute(view, "#pipeline-list-#{list_dom}", "data-node-list")

  defp node_key(view), do: attribute(view, "##{@card}", "data-node-key")

  defp set_field(view, field, value) do
    key = node_key(view)

    view
    |> element("##{@card}-guard-#{field}")
    |> render_change(%{
      "_target" => ["guard_field", key, field],
      "guard_field" => %{key => %{field => value}}
    })
  end

  defp set_outcome(view, outcome, on?) do
    key = node_key(view)

    view
    |> element("##{@card}-guard-on-#{outcome}")
    |> render_change(%{
      "_target" => ["guard_on", key, outcome],
      "guard_on" => %{key => %{outcome => to_string(on?)}}
    })
  end

  defp document(tenant, pipeline) do
    session = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id))
    Session.snapshot(session)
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

  test "the picker offers Throttle and Circuit breaker among the containers", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(
             view,
             "#pipeline-add-step-before optgroup[label='Containers'] option[value='container:throttle']",
             "Throttle"
           )

    assert has_element?(
             view,
             "#pipeline-add-step-before optgroup[label='Containers'] option[value='container:circuit_breaker']",
             "Circuit breaker"
           )
  end

  describe "a throttle" do
    test "is added with its settings blank at their defaults and a list of steps", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "container:throttle", "before", "before")

      assert has_element?(view, "##{@card}[data-node-kind='throttle']")
      assert has_element?(view, "##{@card}-title", "Throttle")
      assert has_element?(view, "##{@card}-guard-help", "waits its turn")

      for field <- ~w(name calls per_ms max_concurrent max_wait_ms) do
        assert has_element?(view, "##{@card}-guard-#{field}[value='']")
      end

      assert has_element?(view, "##{@card}-guard-max_wait_ms[placeholder='10000']")
      refute has_element?(view, "##{@card}-guard-retry_after")
      assert has_element?(view, "##{@card}-throttle", "Steps")
      assert has_element?(view, "#pipeline-add-step-before-0-throttle")
      refute has_element?(view, "#pipeline-add-step-before-0-throttle option[value='upstream']")
    end

    test "its settings go to the session as set_guard, the card sums them up, and a save keeps them",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "container:throttle", "before", "before")

      set_field(view, "name", "partner")
      set_field(view, "calls", "25")
      set_field(view, "per_ms", "5000")
      set_field(view, "max_concurrent", "5")

      %{document: document, activity: activity} = document(tenant, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "throttle",
                 "settings" => %{
                   "name" => "partner",
                   "calls" => 25,
                   "per_ms" => 5000,
                   "max_concurrent" => 5
                 }
               }
             ] = document["before"]

      assert Enum.any?(activity, &(&1["type"] == "set_guard"))
      assert has_element?(view, "##{@card}-guard-summary", "partner · 25 per 5 s · 5 at a time")

      add_step(view, "rewrite", "before-0-throttle", list_key(view, "before-0-throttle"))
      assert has_element?(view, "#pipeline-step-before-0-throttle-0[data-plugin='rewrite']")

      save(view, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "throttle",
                 "settings" => %{
                   "name" => "partner",
                   "calls" => 25,
                   "per_ms" => 5000,
                   "max_concurrent" => 5
                 },
                 "steps" => [%{"plugin" => "rewrite"}]
               } = throttle
             ] = request_steps(stored(pipeline, tenant))

      refute Map.has_key?(throttle, "max_wait_ms")

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{@card}[data-node-kind='throttle']")
      assert has_element?(view, "##{@card}-guard-calls[value='25']")
      assert has_element?(view, "##{@card}-guard-name[value='partner']")

      # Cleared, a field goes back to its default.
      set_field(view, "max_concurrent", "")
      save(view, pipeline)

      assert [%{"settings" => throttle}] = request_steps(stored(pipeline, tenant))
      refute Map.has_key?(throttle, "max_concurrent")
      assert throttle["calls"] == 25
    end
  end

  describe "a circuit breaker" do
    test "is added with its defaults shown and its outcomes checked as the default counts", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "container:circuit_breaker", "before", "before")

      assert has_element?(view, "##{@card}[data-node-kind='circuit_breaker']")
      assert has_element?(view, "##{@card}-title", "Circuit breaker")
      assert has_element?(view, "##{@card}-guard-summary", "opens after 5 failures for 30 s")
      assert has_element?(view, "##{@card}-guard-failures[placeholder='5']")
      assert has_element?(view, "##{@card}-guard-open_ms[placeholder='30000']")
      assert has_element?(view, "##{@card}-guard-trial_calls[placeholder='1']")

      for outcome <- ~w(5xx connection timeout) do
        assert has_element?(view, "##{@card}-guard-on-#{outcome}[checked]")
      end

      for outcome <- ~w(4xx unavailable tls) do
        refute has_element?(view, "##{@card}-guard-on-#{outcome}[checked]")
      end

      assert has_element?(view, "##{@card}-circuit_breaker", "Steps")
    end

    test "its numbers and outcomes are saved, and the last outcome cannot be unchecked", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      add_step(view, "container:circuit_breaker", "before", "before")

      set_field(view, "failures", "3")
      set_field(view, "open_ms", "60000")
      set_outcome(view, "4xx", true)
      set_outcome(view, "connection", false)
      set_outcome(view, "timeout", false)

      %{document: document} = document(tenant, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "circuit_breaker",
                 "settings" => %{"failures" => 3, "on" => ["5xx", "4xx"]}
               }
             ] = document["before"]

      assert has_element?(view, "##{@card}-guard-summary", "opens after 3 failures for 1 min")

      set_outcome(view, "5xx", false)
      assert has_element?(view, "##{@card}-guard-on-4xx[checked][disabled]")
      assert [%{"settings" => %{"on" => ["4xx"]}}] = document(tenant, pipeline).document["before"]

      add_step(
        view,
        "rewrite",
        "before-0-circuit_breaker",
        list_key(view, "before-0-circuit_breaker")
      )

      save(view, pipeline)

      assert [
               %{
                 "type" => "around",
                 "plugin" => "circuit_breaker",
                 "settings" => %{"failures" => 3, "open_ms" => 60_000, "on" => ["4xx"]},
                 "steps" => [%{"plugin" => "rewrite"}]
               }
             ] = request_steps(stored(pipeline, tenant))
    end
  end
end
