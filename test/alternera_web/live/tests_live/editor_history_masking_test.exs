defmodule AlterneraWeb.TestsLive.EditorHistoryMaskingTest do
  @moduledoc """
  The test editor's History tab (`AlterneraWeb.TestsLive.EditorTextTest`
  has the rest): a masked value stays masked in an old version.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to come from the global one.
  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Test

  test "a masked value stays masked in an old version" do
    tenant = create_tenant(%{name: "Test history #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "History mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "history.example.com",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, mock.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    mock
    |> Ash.Changeset.for_update(:update, %{request_headers: %{"authorization" => "Bearer secret"}})
    |> Ash.update!(actor: ada, tenant: tenant.id)

    viewer = MaskingFixtures.member(tenant, "log_viewer", %{name: "Lee"})
    {:ok, view, _html} = live(log_in_user(build_conn(), viewer), "/tests/#{mock.id}/edit")

    view |> element("#test-tab-history") |> render_click()
    refute render(view) =~ "Bearer secret"
  end
end
