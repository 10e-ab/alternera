defmodule ReactiveProxy.Mcp.VersionToolsPolicyTest do
  @moduledoc """
  `Mcp.VersionTools` used to carry `policy always() do authorize_if always()`
  — every one of its ten actions ran with no role check at all. Nothing is
  exposed today (none of the tools is in the router's MCP allowlist), so this
  pins the policy itself: reads for every tenant role, `import_apply` for
  tenant_admin only, super_admin everywhere, unauthenticated nowhere.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.VersionTools
  alias ReactiveProxy.TestHelpers

  @reads [
    {:list_test_versions, %{test_id: Ecto.UUID.generate()}},
    {:list_rule_versions, %{rule_id: Ecto.UUID.generate()}},
    {:list_settings_versions, %{}},
    {:compare_versions,
     %{
       version_a_id: Ecto.UUID.generate(),
       version_b_id: Ecto.UUID.generate(),
       resource_type: "test"
     }},
    {:export_test, %{test_id: Ecto.UUID.generate()}},
    {:export_rule, %{rule_id: Ecto.UUID.generate()}},
    {:export_settings, %{}},
    {:export_all, %{}},
    {:import_validate, %{data: Base.encode64("not-an-archive")}}
  ]

  @write {:import_apply, %{data: Base.encode64("not-an-archive"), mode: "skip"}}

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run(action, args, tenant, actor) do
    VersionTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  test "reads are open to every tenant role and super_admin", %{tenant: tenant} do
    for {action, args} <- @reads,
        role <- [:tenant_admin, :test_admin, :log_viewer, :super_admin] do
      result = run(action, args, tenant, actor(role))
      refute forbidden?(result), "#{action} forbidden for #{role}: #{inspect(result)}"
    end
  end

  test "import_apply is tenant_admin (and super_admin) only", %{tenant: tenant} do
    {action, args} = @write

    for role <- [:tenant_admin, :super_admin] do
      result = run(action, args, tenant, actor(role))
      refute forbidden?(result), "#{action} forbidden for #{role}: #{inspect(result)}"
    end

    for role <- [:test_admin, :log_viewer] do
      assert forbidden?(run(action, args, tenant, actor(role))),
             "#{action} must be forbidden for #{role}"
    end
  end

  test "an unknown role and a missing actor are forbidden everywhere", %{tenant: tenant} do
    for {action, args} <- [@write | @reads] do
      assert forbidden?(run(action, args, tenant, actor(:nobody))),
             "#{action} must be forbidden for an unknown role"

      assert forbidden?(run(action, args, tenant, nil)),
             "#{action} must be forbidden without an actor"
    end
  end

  test "the system actor bypasses the role check", %{tenant: tenant} do
    for {action, args} <- [@write | @reads] do
      refute forbidden?(run(action, args, tenant, ReactiveProxy.SystemActor.new())),
             "#{action} must not be forbidden for the system actor"
    end
  end
end
