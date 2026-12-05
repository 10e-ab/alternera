defmodule AlterneraWeb.PipelinesLive.FlowNewReleaseControlTest do
  @moduledoc """
  Create in the flow view (`FlowParallel`) on a tenant under release
  control: the flash says the new pipeline is not live until it is
  released. The rest of the new-pipeline flow is in `FlowNewTest`.

  async: false — release control is read from SettingsCache by the LiveView
  process, which only the shared cache reaches.
  """

  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  test "Create says a pipeline under release control is not live yet",
       %{conn: conn, tenant: tenant, admin: admin} do
    {:ok, _tenant} = Releases.turn_on(tenant, admin)

    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{
      "_target" => ["pipeline", "name"],
      "pipeline" => %{"name" => "Not live yet"}
    })

    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-host")
    |> render_change(%{"host_pattern" => "not-live.example.com"})

    view
    |> element("#pipeline-flow")
    |> render_hook("flow_add_at", %{"list" => "implementation", "index" => "0"})

    view |> element("#pipeline-flow-add-upstream") |> render_click()
    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert {_path, %{"info" => "Pipeline created. It is not live until it is released."}} =
             assert_redirect(view)
  end
end
