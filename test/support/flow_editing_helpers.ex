defmodule AlterneraWeb.FlowEditingHelpers do
  @moduledoc """
  The setup and helpers of the flow-as-an-editor tests
  (`AlterneraWeb.PipelinesLive.FlowEditingTest`,
  `AlterneraWeb.PipelinesLive.FlowEditingStepsTest` and
  `AlterneraWeb.PipelinesLive.FlowEditingSettingsTest`). The tests live in
  three files so that ExUnit runs them side by side: each test mounts the
  whole flow page, and one module's tests run one after another.
  """

  use AlterneraWeb, :verified_routes

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  @endpoint AlterneraWeb.Endpoint

  def setup_flow_editing(%{conn: conn}) do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-edit-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow edit #{System.unique_integer([:positive])}",
          host_pattern: "flow-edit-#{tenant.id}.example.com",
          priority: 50,
          labels: %{"team" => "core"},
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

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, key: key}
  end

  def stored(tenant, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

  def draft_document(key),
    do: key |> Sessions.lookup() |> Session.snapshot() |> Map.fetch!(:document)

  def open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view
  end

  def edit(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  def set_name(view, name) do
    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => name}})
  end
end
