defmodule Alternera.Mcp.VersionToolsPolicyTest do
  @moduledoc """
  `Mcp.VersionTools` used to carry `policy always() do authorize_if always()`
  — every one of its ten actions ran with no role check at all. Nothing is
  exposed today (none of the tools is in the router's MCP allowlist), so this
  pins the policy itself: reads for every tenant role, `import_apply` for
  tenant_admin only, super_admin everywhere, unauthenticated nowhere.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Mcp.VersionTools
  alias Alternera.TestHelpers

  @reads [
    {:list_test_versions, %{test_id: Ecto.UUID.generate()}},
    {:list_pipeline_versions, %{pipeline_id: Ecto.UUID.generate()}},
    {:list_schema_versions, %{schema_id: Ecto.UUID.generate()}},
    {:list_settings_versions, %{}},
    {:compare_versions,
     %{
       version_a_id: Ecto.UUID.generate(),
       version_b_id: Ecto.UUID.generate(),
       resource_type: "test"
     }},
    {:import_validate, %{data: Base.encode64("not-an-archive")}}
  ]

  @exports [
    {:export_test, %{test_id: Ecto.UUID.generate()}},
    {:export_pipeline, %{pipeline_id: Ecto.UUID.generate()}},
    {:export_record, %{kind: "systems", record: "erp"}},
    {:export_settings, %{}},
    {:export_all, %{}}
  ]

  @write {:import_apply, %{data: Base.encode64("not-an-archive"), mode: "skip"}}

  setup do
    # ApiKeyRole/ApiKeyInsufficientRole now judge the actor's EFFECTIVE role
    # in `tenant` (Alternera.Accounts.EffectiveRole) — `run/4` passes a
    # real `tenant`, so a `:super_admin` key needs the licensed bypass to
    # pass here, the same way it would against a real tenant.
    Alternera.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    %{tenant: TestHelpers.create_tenant()}
  end

  # A real member of `tenant` carrying a key of `role` — EffectiveRole reads
  # the lower of the two, so the key must be backed by a real membership of
  # the SAME role to test "this role qualifies" rather than "this role is
  # capped down to nothing". `:super_admin` has no membership (there is no
  # such membership role); `:nobody` is an unknown KEY role tested against a
  # real (tenant_admin) membership, to isolate "the key itself doesn't
  # qualify" from "there is no membership at all".
  defp actor(_tenant, :super_admin) do
    user = TestHelpers.create_user(%{is_super_admin: true})
    TestHelpers.with_api_key(user, :super_admin)
  end

  defp actor(tenant, :nobody) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    TestHelpers.with_api_key(user, :nobody)
  end

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, actor) do
    VersionTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  test "reads are open to every tenant role and super_admin", %{tenant: tenant} do
    for {action, args} <- @reads,
        role <- [:tenant_admin, :developer, :log_viewer, :super_admin] do
      result = run(action, args, tenant, actor(tenant, role))
      refute forbidden?(result), "#{action} forbidden for #{role}: #{inspect(result)}"
    end
  end

  test "exports are for a tenant_admin, a developer and super_admin", %{tenant: tenant} do
    for {action, args} <- @exports do
      for role <- [:tenant_admin, :developer, :super_admin] do
        result = run(action, args, tenant, actor(tenant, role))
        refute forbidden?(result), "#{action} forbidden for #{role}: #{inspect(result)}"
      end

      assert forbidden?(run(action, args, tenant, actor(tenant, :log_viewer))),
             "#{action} must be forbidden for log_viewer"
    end
  end

  test "import_apply is for a tenant_admin, a developer and super_admin", %{tenant: tenant} do
    {action, args} = @write

    for role <- [:tenant_admin, :developer, :super_admin] do
      result = run(action, args, tenant, actor(tenant, role))
      refute forbidden?(result), "#{action} forbidden for #{role}: #{inspect(result)}"
    end

    assert forbidden?(run(action, args, tenant, actor(tenant, :log_viewer))),
           "#{action} must be forbidden for log_viewer"
  end

  test "an unknown role and a missing actor are forbidden everywhere", %{tenant: tenant} do
    for {action, args} <- [@write | @reads ++ @exports] do
      assert forbidden?(run(action, args, tenant, actor(tenant, :nobody))),
             "#{action} must be forbidden for an unknown role"

      assert forbidden?(run(action, args, tenant, nil)),
             "#{action} must be forbidden without an actor"
    end
  end

  test "the system actor bypasses the role check", %{tenant: tenant} do
    for {action, args} <- [@write | @reads ++ @exports] do
      refute forbidden?(run(action, args, tenant, Alternera.SystemActor.new())),
             "#{action} must not be forbidden for the system actor"
    end
  end
end
