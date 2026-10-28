defmodule AlterneraProxyWeb.PipelinesLive.CompileStatusBadgesTest do
  @moduledoc """
  "Pipelines changed" and "Last compile failed" warn that the version serving
  traffic is stale or that the last compile did not produce one. Both used
  to render only while the picker stood on "None (Use Interpreted)", and
  the picker opens on the active version — so with a version active, when
  the warning matters, neither could appear. "Pipelines changed" also compared
  against the latest compile of ANY version, and a failed compile erased
  the last-compiled time.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines.Pipeline

  alias AlterneraProxy.Pipelines.Storage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Badges Tenant #{System.unique_integer([:positive])}"})

    admin_user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, admin_user), tenant: tenant}
  end

  defp compile_version(tenant, version) do
    :ok = Storage.store_bytecode(tenant.id, version, :"Badges.V#{version}", <<1, 2, 3>>, nil, %{})
    {:ok, _status} = Storage.record_successful_compilation(tenant.id, version, 1_000)
  end

  defp create_pipeline(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: name, host_pattern: "api.example.com"},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "a failed compile is flagged while the active version is selected", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, 1)
    {:ok, _} = Storage.set_active_version(tenant.id, 1)
    {:ok, status} = Storage.record_failed_compilation(tenant.id, "boom")

    # The failure does not erase when the last successful compile happened.
    assert status.status == "failed"
    assert status.compiled_at

    {:ok, view, html} = live(conn, "/pipelines")

    assert has_element?(view, "#version-select option[selected]", "Version 1")
    assert html =~ "Last compile failed"
    assert html =~ "Last compiled:"
  end

  test "a pipeline saved after the active version was compiled is flagged", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, 1)
    {:ok, _} = Storage.set_active_version(tenant.id, 1)
    create_pipeline(tenant, "after v1")

    {:ok, view, html} = live(conn, "/pipelines")

    assert has_element?(view, "#version-select option[selected]", "Version 1")
    assert html =~ "Pipelines changed"
  end

  test "the reference is the active version, not the latest compile", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, 1)
    create_pipeline(tenant, "between v1 and v2")
    compile_version(tenant, 2)
    {:ok, _} = Storage.set_active_version(tenant.id, 1)

    # Version 2 is the latest compile and includes the pipeline; version 1 serves
    # traffic and does not.
    {:ok, _view, html} = live(conn, "/pipelines")
    assert html =~ "Pipelines changed"

    {:ok, _} = Storage.set_active_version(tenant.id, 2)
    {:ok, _view, html} = live(conn, "/pipelines")
    refute html =~ "Pipelines changed"
  end

  test "an interpreted tenant is never flagged, compiled versions or not", %{
    conn: conn,
    tenant: tenant
  } do
    # With no version active every pipeline is served as saved, so nothing is
    # stale; comparing against the latest compile raised a warning that
    # recompiling could not clear.
    compile_version(tenant, 1)
    create_pipeline(tenant, "after v1, never activated")

    {:ok, view, html} = live(conn, "/pipelines")
    refute html =~ "Pipelines changed"

    create_pipeline(tenant, "written while the page is open")
    refute render(view) =~ "Pipelines changed"
  end

  test "activating a version through the page re-derives the flag", %{
    conn: conn,
    tenant: tenant
  } do
    compile_version(tenant, 1)
    create_pipeline(tenant, "between v1 and v2")
    compile_version(tenant, 2)
    {:ok, _} = Storage.set_active_version(tenant.id, 1)

    {:ok, view, _html} = live(conn, "/pipelines")
    assert render(view) =~ "Pipelines changed"

    view |> form("#version-selector-form", %{"version" => "2"}) |> render_change()
    html = view |> element("button[phx-click='set_active_version']") |> render_click()
    refute html =~ "Pipelines changed"
  end

  # The badge used to be re-derived by every list reload — two queries per
  # filter, sort and page change — and still could not see a deletion, which
  # leaves no updated_at behind. It is now set by the write itself: the page's
  # own writes directly, everyone else's through the post-commit broadcast.
  describe "pipeline writes set the badge without a list reload" do
    setup %{tenant: tenant} do
      pipeline = create_pipeline(tenant, "before v1")
      compile_version(tenant, 1)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)
      %{pipeline: pipeline}
    end

    test "a pipeline written elsewhere while the page is open", %{conn: conn, tenant: tenant} do
      {:ok, view, html} = live(conn, "/pipelines")
      refute html =~ "Pipelines changed"

      create_pipeline(tenant, "written by another client")

      assert render(view) =~ "Pipelines changed"
    end

    test "another tenant's write leaves the badge alone, and never reaches the page", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/pipelines")

      other = create_tenant(%{name: "Other #{System.unique_integer([:positive])}"})
      :erlang.trace(view.pid, true, [:receive])
      create_pipeline(other, "not ours")

      refute render(view) =~ "Pipelines changed"
      # The page listens on its own tenant's topic, so a write elsewhere costs
      # it nothing; the global topic delivered every tenant's writes.
      refute_received {:trace, _, :receive, {:pipeline_changed, _, _, _}}
    end

    test "a deletion, which updated_at cannot show", %{conn: conn, pipeline: pipeline} do
      {:ok, view, html} = live(conn, "/pipelines")
      refute html =~ "Pipelines changed"

      assert render_click(view, "delete", %{"id" => pipeline.id}) =~ "Pipelines changed"
    end
  end

  # contracts/matching.md §5: an active version compiled under other matching
  # semantics is refused by the evaluator and runs interpreted; the status
  # bar says so beside "Pipelines changed".
  describe "Recompile needed" do
    test "an active version under other semantics is flagged", %{conn: conn, tenant: tenant} do
      current = Matching.semantics_version()
      compile_version(tenant, 1)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)
      {:ok, _} = Storage.update_compilation_status(tenant.id, %{semantics_version: current - 1})

      {:ok, view, _html} = live(conn, "/pipelines")

      assert has_element?(view, "#pipelines-recompile-needed", "Recompile needed")

      assert has_element?(
               view,
               ~s(#pipelines-recompile-needed[title="Compiled under matching semantics v#{current - 1}; the proxy now runs v#{current}. Interpreted until recompiled."])
             )
    end

    test "a status from before the stamp is flagged", %{conn: conn, tenant: tenant} do
      compile_version(tenant, 1)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)
      {:ok, _} = Storage.update_compilation_status(tenant.id, %{semantics_version: nil})

      {:ok, view, _html} = live(conn, "/pipelines")
      assert has_element?(view, "#pipelines-recompile-needed")
    end

    test "a current stamp, or an interpreted tenant, is not", %{conn: conn, tenant: tenant} do
      compile_version(tenant, 1)

      {:ok, _} =
        Storage.update_compilation_status(tenant.id, %{
          semantics_version: Matching.semantics_version() - 1
        })

      {:ok, view, _html} = live(conn, "/pipelines")
      refute has_element?(view, "#pipelines-recompile-needed")

      # A compile records the current stamp.
      compile_version(tenant, 2)
      {:ok, _} = Storage.set_active_version(tenant.id, 2)

      {:ok, view, _html} = live(conn, "/pipelines")
      refute has_element?(view, "#pipelines-recompile-needed")
    end
  end
end
