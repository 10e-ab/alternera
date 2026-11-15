defmodule AlterneraProxyWeb.PipelinesLive.EditorSkippedEntriesTest do
  @moduledoc """
  A stored step with an entry its plugin cannot use (stored before a check
  existed) is loaded leniently for traffic: the entry is skipped and the
  rest applies. The editor says so under the step, and saving the pipeline
  with that step left as it was is accepted.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog
  import Ecto.Query

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo

  @header %{
    "plugin" => "rewrite",
    "settings" => %{
      "rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]
    }
  }

  @legacy %{
    "plugin" => "rewrite",
    "settings" => %{
      "rewrites" => [
        %{"type" => "headers", "set" => %{"X-Kept" => "yes"}},
        %{"type" => "prefix", "value" => "/v2"}
      ]
    }
  }

  @upstream %{"id" => "upstream", "type" => "upstream"}

  setup %{conn: conn} do
    tenant =
      create_tenant(%{name: "Skipped Entries Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "skipped_entries_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: tenant.id,
          name: "Skipped Entries Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "skipped.example.com",
          priority: 50,
          on_receive: [@header]
        }),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # Stored before the check existed: written past the resource.
    {1, _} =
      from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
      |> Repo.update_all(set: [before: [@legacy, @header], implementation: [@upstream]])

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  test "the skipped entry is named under its step and the pipeline still saves",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    note = view |> element("#pipeline-step-before-0-skipped") |> render()
    assert note =~ "1 entry is not applied"
    assert note =~ "request rewrite 2"
    assert note =~ "prefix"
    refute has_element?(view, "#pipeline-step-before-1-skipped")

    capture_log(fn ->
      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{
          "name" => pipeline.name <> " edited",
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()
    end)

    saved = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
    assert saved.name == pipeline.name <> " edited"
    # Stored before steps had ids: the save gives them ids.
    assert [legacy, header] = saved.before
    assert legacy == Map.put(@legacy, "id", "rewrite-1")
    assert header == Map.put(@header, "id", "rewrite-2")
    assert [%{"id" => "upstream", "type" => "upstream"}] = saved.implementation
  end
end
