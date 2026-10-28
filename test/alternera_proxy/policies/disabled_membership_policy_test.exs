defmodule AlterneraProxy.Policies.DisabledMembershipPolicyTest do
  @moduledoc """
  A disabled membership revokes the user's access to that tenant without
  deleting the row. The entry points refuse it (the JSON:API router, the MCP
  session plug, the LiveView mount), but the resource policies behind them
  asked only whether a membership row exists. A page opened before the
  membership was disabled, which no entry point sees again, kept every write
  its role allowed: tenant settings, CA certificates, reads of recorded
  traffic. `AlterneraProxy.Checks.ActorTenantMembership` already skips a
  disabled row for creates; the read, update and destroy expressions now do
  too.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Proxy.HttpExchange

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    membership = create_membership(admin, tenant, "tenant_admin")

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/",
        status_code: 200,
        request_headers: %{},
        response_headers: %{},
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, admin: admin, membership: membership, exchange: exchange}
  end

  # `HttpExchange` reads require a time range.
  defp read_traffic(actor, tenant) do
    HttpExchange
    |> Ash.Query.filter(requested_at > ago(1, :hour))
    |> Ash.read(actor: actor, tenant: tenant.id)
  end

  defp disable!(membership) do
    Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: membership.tenant_id)
  end

  test "an enabled tenant_admin may change the tenant and read its traffic", ctx do
    assert {:ok, _} =
             Ash.update(ctx.tenant, %{name: "renamed"}, action: :update, actor: ctx.admin)

    assert {:ok, [_]} = read_traffic(ctx.admin, ctx.tenant)
  end

  test "a disabled tenant_admin may not", ctx do
    disable!(ctx.membership)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(ctx.tenant, %{name: "renamed"}, action: :update, actor: ctx.admin)

    assert {:ok, []} = read_traffic(ctx.admin, ctx.tenant)

    assert {:error, %Ash.Error.Forbidden{}} =
             ctx.membership
             |> Ash.Changeset.for_update(:update, %{role: :tenant_admin})
             |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)
  end

  test "a disabled admin cannot re-enable their own membership", ctx do
    membership = disable!(ctx.membership)

    assert {:error, %Ash.Error.Forbidden{}} =
             membership
             |> Ash.Changeset.for_update(:update, %{disabled: false})
             |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)

    {:ok, [row]} =
      UserTenantMembership.by_user_and_tenant(ctx.admin.id, ctx.tenant.id,
        authorize?: false,
        tenant: ctx.tenant.id
      )

    assert row.disabled
  end

  # Every policy expression that asks for the actor's membership through a
  # relationship has to skip a disabled row; a new one that forgets fails here.
  test "every membership expression in a policy excludes disabled memberships" do
    offenders =
      Path.wildcard("lib/**/*.ex")
      |> Enum.flat_map(fn path ->
        source = File.read!(path)

        ~r/exists\(\s*(?:tenant\.)?memberships\s*,(?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)/s
        |> Regex.scan(source)
        |> Enum.map(&hd/1)
        # Prose that names the pattern ("exists(tenant.memberships, ...)")
        # is not a policy.
        |> Enum.filter(&(&1 =~ "^actor("))
        |> Enum.reject(&(&1 =~ "disabled == false"))
        |> Enum.map(&{path, String.replace(&1, ~r/\s+/, " ")})
      end)

    assert offenders == []
  end

  # `relates_to_actor_via/1` through `memberships` cannot filter the row, so
  # it admits a disabled membership.
  test "no policy reaches the actor through memberships without the filter" do
    offenders =
      for path <- Path.wildcard("lib/**/*.ex"),
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          line =~
            ~r/^\s*(authorize_if|forbid_unless|authorize_unless)\s+relates_to_actor_via\(.*memberships/,
          do: "#{path}:#{n}"

    assert offenders == []
  end
end
