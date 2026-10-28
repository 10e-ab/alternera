defmodule AlterneraProxyWeb.PipelinesLive.VersionDropdownTest do
  @moduledoc """
  The compiled-version dropdown is populated from the tenant's pipeline
  compilation status. CompilationStatus uses attribute-strategy multitenancy,
  so its reads REQUIRE a `tenant:` option — a read without one raises, which
  the LiveView's error branch turns into an empty version list (the dropdown
  silently shows only "None (Use Interpreted)" even though versions exist).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.CompilationStatus
  alias AlterneraProxy.Pipelines.Storage

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    admin_user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, admin_user), tenant: tenant, admin_user: admin_user}
  end

  test "compiled versions appear in the version dropdown", %{conn: conn, tenant: tenant} do
    {:ok, _status} = Storage.record_successful_compilation(tenant.id, 1, 1_000)
    {:ok, status} = Storage.record_successful_compilation(tenant.id, 2, 1_000)

    # Precondition: the versions really are recorded
    assert status.available_versions == [2, 1]

    {:ok, view, _html} = live(conn, "/pipelines")

    assert has_element?(view, "#version-select option", "Version 1")
    assert has_element?(view, "#version-select option", "Version 2")
  end

  test "a named version shows its name beside the number", %{conn: conn, tenant: tenant} do
    # Names come from one query over (version, metadata) — never from a
    # per-option row fetch, which would drag each version's BEAM bytecode
    # out of the database just to print a label.
    :ok =
      Storage.store_bytecode(tenant.id, 1, :SomeModule, <<1, 2, 3>>, nil, %{
        "compiler_options" => %{"version_name" => "golden-baseline"}
      })

    {:ok, _status} = Storage.record_successful_compilation(tenant.id, 1, 1_000)

    {:ok, view, _html} = live(conn, "/pipelines")

    assert has_element?(view, "#version-select option", "Version 1 - golden-baseline")
  end

  test "an unnamed version renders without a dangling separator", %{conn: conn, tenant: tenant} do
    :ok = Storage.store_bytecode(tenant.id, 1, :SomeModule, <<1, 2, 3>>, nil, %{})
    {:ok, _status} = Storage.record_successful_compilation(tenant.id, 1, 1_000)

    {:ok, view, _html} = live(conn, "/pipelines")

    assert has_element?(view, "#version-select option", "Version 1")
    refute has_element?(view, "#version-select option", "Version 1 -")
  end

  describe "the dropdown follows compiled-version retention" do
    # The dropdown used to carry its own hard cap of 100 because nothing pruned
    # compiled versions. Pruning keeps `compiled_versions_to_keep` per kind, so
    # a cap below that would hide versions the tenant deliberately keeps.

    defp set_keep(tenant, keep) do
      tenant
      |> Ash.Changeset.for_update(:update, %{compiled_versions_to_keep: keep})
      |> Ash.update!(authorize?: false)
    end

    defp record_versions(tenant, range) do
      for version <- range do
        {:ok, _status} = Storage.record_successful_compilation(tenant.id, version, 1_000)
      end
    end

    test "offers exactly as many versions as the tenant keeps", %{conn: conn, tenant: tenant} do
      set_keep(tenant, 10)
      record_versions(tenant, 1..120)

      {:ok, view, _html} = live(conn, "/pipelines")

      assert has_element?(view, "#version-select option", "Version 120")
      assert has_element?(view, "#version-select option", "Version 111")
      refute has_element?(view, "#version-select option", "Version 110")

      # 10 versions + the static "None (Use Interpreted)" entry
      assert view |> element("#version-select") |> render() |> count_options() == 11
    end

    test "keeps every version when retention is 0", %{conn: conn, tenant: tenant} do
      # 0 disables pruning, so every version is kept — and offered.
      set_keep(tenant, 0)
      record_versions(tenant, 1..120)

      {:ok, view, _html} = live(conn, "/pipelines")

      # A mid-range number no other version label contains as a substring.
      assert has_element?(view, "#version-select option", "Version 55")
      assert view |> element("#version-select") |> render() |> count_options() == 121
    end

    test "an active version older than the window is kept in the list", %{
      conn: conn,
      tenant: tenant
    } do
      set_keep(tenant, 10)
      record_versions(tenant, 1..120)

      {:ok, _status} = Storage.set_active_version(tenant.id, 5)

      {:ok, view, _html} = live(conn, "/pipelines")

      assert has_element?(view, "#version-select option", "Version 5 ✓")
      refute has_element?(view, "#version-select option", "Version 110")
    end

    defp count_options(html) do
      html |> String.split("<option") |> length() |> Kernel.-(1)
    end
  end

  test "selecting and activating a version works", %{conn: conn, tenant: tenant} do
    {:ok, _status} = Storage.record_successful_compilation(tenant.id, 1, 1_000)

    {:ok, view, _html} = live(conn, "/pipelines")

    view |> form("#version-selector-form", %{"version" => "1"}) |> render_change()
    view |> element("button[phx-click='set_active_version']") |> render_click()

    assert {:ok, %{active_version: 1}} = Storage.get_compilation_status(tenant.id)
  end

  describe "activation takes effect immediately" do
    # Pipelines.Evaluator caches the tenant's evaluation mode in ETS for 5 minutes.
    # Activating a version must invalidate that entry, or the proxy keeps
    # evaluating against the previously active version until the TTL expires.
    # The Activate button writes through the PRIMARY :update action, so the
    # invalidation must hang off that action — not only :set_active_version.

    defp cached_eval_mode(tenant_id) do
      case :ets.lookup(:pipelines_cache, {tenant_id, :eval_mode}) do
        [{_key, {mode, _cached_at}}] -> mode
        [] -> :absent
      end
    end

    # Records version N AND compiles a real module for it. Compiling loads the
    # module into the VM, so `get_evaluation_mode/2` resolves to
    # {:compiled, module, N} rather than falling back to :interpreted — which
    # is what lets these tests tell a refreshed cache from a stale one.
    defp compile_and_record_version(tenant_id, version) do
      pipelines = [
        %{
          "id" => Ecto.UUID.generate(),
          "name" => "parity pipeline",
          "enabled" => true,
          "priority" => 100,
          "continue" => false,
          "host_pattern" => "example.com",
          "conditions" => [],
          "on_receive" => [],
          "on_send" => [],
          "on_error" => []
        }
      ]

      {:ok, _result} =
        Pipelines.Compiler.compile_pipelines(tenant_id, pipelines, version: version)

      {:ok, status} = Storage.record_successful_compilation(tenant_id, version, 1_000)
      status
    end

    test "activating a version through the UI refreshes the cached mode", %{
      conn: conn,
      tenant: tenant
    } do
      compile_and_record_version(tenant.id, 1)

      # Prime the cache the way proxy traffic would
      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id) == :interpreted
      assert cached_eval_mode(tenant.id) == :interpreted

      {:ok, view, _html} = live(conn, "/pipelines")
      view |> form("#version-selector-form", %{"version" => "1"}) |> render_change()
      view |> element("button[phx-click='set_active_version']") |> render_click()

      assert {:compiled, _module, 1} = cached_eval_mode(tenant.id),
             "activating left the previous evaluation mode cached — the proxy " <>
               "would keep using it until the TTL expires"
    end

    test "the refreshed mode is primed, not just cleared", %{conn: conn, tenant: tenant} do
      compile_and_record_version(tenant.id, 1)
      Pipelines.Evaluator.get_evaluation_mode(tenant.id)

      {:ok, view, _html} = live(conn, "/pipelines")
      view |> form("#version-selector-form", %{"version" => "1"}) |> render_change()
      view |> element("button[phx-click='set_active_version']") |> render_click()

      # Priming moves the compilation-status read off the request path, so a
      # cache entry must be present immediately after activation.
      refute cached_eval_mode(tenant.id) == :absent,
             "activation left the cache empty — the next request pays the " <>
               "compilation-status read instead"
    end

    test "switching back to interpreted refreshes the cached mode too", %{
      conn: conn,
      tenant: tenant
    } do
      compile_and_record_version(tenant.id, 1)

      {:ok, view, _html} = live(conn, "/pipelines")
      view |> form("#version-selector-form", %{"version" => "1"}) |> render_change()
      view |> element("button[phx-click='set_active_version']") |> render_click()

      # "None (Use Interpreted)" — the empty option
      view |> form("#version-selector-form", %{"version" => ""}) |> render_change()
      view |> element("button[phx-click='set_active_version']") |> render_click()

      assert cached_eval_mode(tenant.id) == :interpreted
      assert {:ok, %{active_version: nil}} = Storage.get_compilation_status(tenant.id)
    end

    test "any write of active_version refreshes, whichever caller does it", %{tenant: tenant} do
      status = compile_and_record_version(tenant.id, 1)

      Pipelines.Evaluator.get_evaluation_mode(tenant.id)
      assert cached_eval_mode(tenant.id) == :interpreted

      # The domain code interface (primary :update) — what the LiveView uses
      {:ok, _} =
        CompilationStatus.update_compilation_status(
          status,
          %{active_version: 1},
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )

      assert {:compiled, _module, 1} = cached_eval_mode(tenant.id)
    end

    test "a failed update leaves the cache untouched", %{tenant: tenant} do
      status = compile_and_record_version(tenant.id, 1)
      Pipelines.Evaluator.get_evaluation_mode(tenant.id)

      # A status outside the allowed set is rejected
      assert {:error, _} =
               CompilationStatus.update_compilation_status(
                 status,
                 %{status: "bogus", active_version: 1},
                 actor: AlterneraProxy.SystemActor.new(),
                 tenant: tenant.id
               )

      assert cached_eval_mode(tenant.id) == :interpreted
      assert {:ok, %{active_version: nil}} = Storage.get_compilation_status(tenant.id)
    end
  end
end
