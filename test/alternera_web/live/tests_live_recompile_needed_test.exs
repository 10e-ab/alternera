defmodule AlterneraWeb.TestsLiveRecompileNeededTest do
  @moduledoc """
  The tests page's status line says "Recompile needed" when an active mock
  or spy version was compiled under other matching semantics
  (contracts/matching.md §5). `TestsRuntime` refuses such a module and
  matches interpreted, so without the notice compiled mode would look on
  while it is not.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Matching
  alias Alternera.Testing.TestsStorage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Recompile Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp compile_mock_version(tenant, version) do
    {:ok, _} =
      TestsStorage.record_successful_compilation_by_type(tenant.id, :mock, version, "h", 1_000)
  end

  test "an active version under other semantics shows the notice", %{
    conn: conn,
    tenant: tenant
  } do
    current = Matching.semantics_version()
    compile_mock_version(tenant, 1)
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

    {:ok, _} =
      TestsStorage.update_compilation_status(tenant.id, %{semantics_version: current - 1})

    {:ok, view, _html} = live(conn, "/tests")

    assert has_element?(view, "#tests-recompile-needed", "Recompile needed")
    # Said on the button too: the panel it opens is closed at first.
    assert has_element?(view, "#tests-compile", "Mocks version 1")
    assert has_element?(view, "#tests-compile", "Recompile needed")

    assert has_element?(
             view,
             ~s(#tests-recompile-needed[title="Compiled under matching semantics v#{current - 1}; the proxy now runs v#{current}. Interpreted until recompiled."])
           )
  end

  test "a status from before the stamp shows the notice", %{conn: conn, tenant: tenant} do
    compile_mock_version(tenant, 1)
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)
    {:ok, _} = TestsStorage.update_compilation_status(tenant.id, %{semantics_version: nil})

    {:ok, view, _html} = live(conn, "/tests")

    assert has_element?(view, "#tests-recompile-needed")
  end

  test "a current stamp, or no active version, shows none", %{conn: conn, tenant: tenant} do
    compile_mock_version(tenant, 1)

    # Compiled under other semantics but never activated: interpreted anyway.
    {:ok, _} =
      TestsStorage.update_compilation_status(tenant.id, %{
        semantics_version: Matching.semantics_version() - 1
      })

    {:ok, view, _html} = live(conn, "/tests")
    refute has_element?(view, "#tests-recompile-needed")

    compile_mock_version(tenant, 2)
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 2)

    {:ok, view, _html} = live(conn, "/tests")
    refute has_element?(view, "#tests-recompile-needed")
  end
end
