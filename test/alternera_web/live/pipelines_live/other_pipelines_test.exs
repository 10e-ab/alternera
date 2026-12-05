defmodule AlterneraWeb.PipelinesLive.OtherPipelinesTest do
  @moduledoc """
  An open editor reads what it lists of the tenant's other pipelines again
  when one is saved or deleted elsewhere (`PipelinesLive.OtherPipelines`):
  the card editor on the Pipelines page and in a Workbench tab, and the
  flow view's step editor. That a burst of saves is read a few times, not
  once per save, is in `OtherPipelinesBurstTest`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.OtherPipelines

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "other-pipelines-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    callee = create_pipeline(tenant, "Callee", [])

    pipeline =
      create_pipeline(tenant, "Edited", [
        %{"id" => "deny", "plugin" => "fail", "settings" => %{"type" => "failed"}},
        %{"id" => "call-it", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
      ])

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp create_pipeline(tenant, name, before, priority \\ 50) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern: "#{System.unique_integer([:positive])}-#{tenant.id}.example.com",
        priority: priority,
        before: before,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # Ahead of the edited pipeline in the cascade: a step on the request head
  # lists no pipeline after its own (`ConfiguredBy.cut/2`).
  defp fail_defaults(tenant) do
    create_pipeline(
      tenant,
      "Fail defaults",
      [
        %{
          "id" => "set-fail",
          "plugin" => "configuration",
          "settings" => %{"plugins" => %{"fail" => %{"message" => "go away"}}}
        }
      ],
      40
    )
  end

  defp configured_by(id), do: "[data-configured-key='message'] a[href='/pipelines/#{id}/flow']"
  defp call_target(id), do: "select[id$='-pipeline'] option[value='#{id}']"

  # Soon after the save, as the editor reads again `refresh_ms` after it.
  defp eventually(view, selector, present? \\ true) do
    assert_eventually(fn ->
      assert has_element?(view, selector) == present?,
             "#{selector} #{if present?, do: "never appeared", else: "never went"}"
    end)
  end

  test "the Pipelines page's editor lists a pipeline saved after it opened, and drops it deleted",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "[data-configured-by]")

    other = fail_defaults(tenant)

    eventually(view, configured_by(other.id))
    eventually(view, call_target(other.id))

    Ash.destroy!(other, tenant: tenant.id, authorize?: false)

    eventually(view, configured_by(other.id), false)
    eventually(view, call_target(other.id), false)
  end

  test "a Workbench flow tab's editor lists a pipeline saved after it opened", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    set_feature_flag(:workbench_enabled, true)
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/pipelines?pipeline_layout=parallel",
      "stored" => nil
    })

    render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

    assert has_element?(view, "select[id$='-pipeline']")

    other = fail_defaults(tenant)

    eventually(view, configured_by(other.id))
    eventually(view, call_target(other.id))
  end

  test "the flow's step editor lists a pipeline saved after it opened", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})
    refute has_element?(view, "#pipeline-flow-step-editor [data-configured-by]")

    other = fail_defaults(tenant)

    eventually(view, "#pipeline-flow-step-editor " <> configured_by(other.id))
  end

  test "a save of the editor's own pipeline alone reads nothing" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}}
    assert OtherPipelines.note(socket, ["own"], "own") == socket
    assert OtherPipelines.note(socket, [], "own") == socket
  end

  test "only changes and deletions of the tenant's own pipelines are handed on" do
    assert OtherPipelines.changed_ids({:pipeline_changed, "t", "p", %{}}, "t") == ["p"]

    assert OtherPipelines.changed_ids({:pipelines_deleted, "t", ["a", "b"], %{}}, "t") == [
             "a",
             "b"
           ]

    assert OtherPipelines.changed_ids({:pipeline_changed, "other", "p", %{}}, "t") == nil
    assert OtherPipelines.changed_ids({:pipelines_released, "t"}, "t") == nil
  end
end
