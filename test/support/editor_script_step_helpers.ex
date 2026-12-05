defmodule AlterneraWeb.EditorScriptStepHelpers do
  @moduledoc """
  The setup and helpers of the Script step editor tests
  (`AlterneraWeb.PipelinesLive.EditorScriptStepTest` and
  `AlterneraWeb.PipelinesLive.EditorScriptStepStarterTest`). The tests
  live in two files so that ExUnit runs them side by side: each test mounts
  the flow page, and one module's tests run one after another.
  """

  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline

  @endpoint AlterneraWeb.Endpoint

  def setup_editor_script_step(%{conn: conn}) do
    tenant = create_tenant(%{name: "Script Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_step_#{System.unique_integer([:positive])}@example.com",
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
          name: "Script Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "script.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  # The stored steps of one side: `:request` Before, `:response` After.
  def stored_steps(pipeline, tenant, side \\ :request) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(side)
  end

  def eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  def open(conn, pipeline, side \\ :request) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_script(view, side)
    view
  end

  # `:request` appends the step to Before, `:response` to After.
  def add_script(view, side) do
    list =
      case side do
        :request -> "before"
        :response -> "after"
      end

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "script"}})
  end

  def type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  # The card of the step the tests add first, in Before.
  @card "pipeline-step-before-0"

  def source(view, card \\ @card) do
    view
    |> element("##{card}-source")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  def textarea(view, card \\ @card) do
    view
    |> element("##{card}-source")
    |> render()
    |> LazyHTML.from_fragment()
  end

  def attr(node, name) do
    case LazyHTML.attribute(node, name) do
      [value] -> value
      [] -> nil
    end
  end

  def save(view, pipeline) do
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
end
