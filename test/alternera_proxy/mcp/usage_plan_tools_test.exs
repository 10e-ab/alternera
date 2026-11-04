defmodule AlterneraProxy.Mcp.UsagePlanToolsTest do
  @moduledoc """
  The MCP tools for usage plans and the plan fields on the proxy user,
  trusted issuer and reverse site tools. The tools run without
  authorization, so they check the `client_auth` licence themselves, the
  same way the resource's policies do: creating and loosening a plan and
  assigning one need it; tightening, deleting and clearing an assignment do
  not.

  async: false — the licence override is global.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.Mcp.ReverseProxyTools
  alias AlterneraProxy.Mcp.UsagePlanTools
  alias AlterneraProxy.Proxy.CallerLimits
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.TestHelpers

  setup do
    original = Licensing.configured_features()
    on_exit(fn -> Licensing.put_test_override(:features, Map.new(original)) end)
    set_licence(true)
    tenant = RP.create_reverse_tenant!()
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp set_licence(client_auth?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, client_auth?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp run(module, action, args, ctx) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp plan!(ctx, args \\ %{}) do
    {:ok, plan} =
      run(
        UsagePlanTools,
        :create_usage_plan,
        Map.merge(%{name: "gold", rate_requests: 10, rate_per_seconds: 1}, args),
        ctx
      )

    plan
  end

  test "a plan is created, listed, changed and deleted", ctx do
    assert %{id: id, rate_burst: 10, quota_requests: nil} = plan!(ctx)

    assert {:ok, %{count: 1, usage_plans: [%{id: ^id, name: "gold"}]}} =
             run(UsagePlanTools, :list_usage_plans, %{}, ctx)

    assert {:ok, %{quota_requests: 500, quota_period: :day, rate_requests: 10}} =
             run(
               UsagePlanTools,
               :update_usage_plan,
               %{usage_plan_id: id, quota_requests: 500, quota_period: :day},
               ctx
             )

    assert {:ok, %{rate_requests: nil, rate_burst: nil, quota_requests: 500}} =
             run(UsagePlanTools, :update_usage_plan, %{usage_plan_id: id, remove_rate: true}, ctx)

    assert {:error, _} =
             run(
               UsagePlanTools,
               :update_usage_plan,
               %{usage_plan_id: id, remove_quota: true},
               ctx
             )

    assert {:ok, %{deleted: true}} =
             run(UsagePlanTools, :delete_usage_plan, %{usage_plan_id: id}, ctx)
  end

  test "without the licence: no create, no loosening; tightening and deleting go", ctx do
    %{id: id} = plan!(ctx)
    set_licence(false)

    assert {:error, message} =
             run(
               UsagePlanTools,
               :create_usage_plan,
               %{name: "x", rate_requests: 1, rate_per_seconds: 1},
               ctx
             )

    assert inspect(message) =~ "client_auth"

    for loosen <- [
          %{rate_requests: 11},
          %{rate_burst: 20},
          %{remove_rate: true, quota_requests: 1, quota_period: :day}
        ] do
      assert {:error, _} =
               run(UsagePlanTools, :update_usage_plan, Map.put(loosen, :usage_plan_id, id), ctx),
             inspect(loosen)
    end

    assert {:ok, %{rate_requests: 5}} =
             run(UsagePlanTools, :update_usage_plan, %{usage_plan_id: id, rate_requests: 5}, ctx)

    assert {:ok, %{deleted: true}} =
             run(UsagePlanTools, :delete_usage_plan, %{usage_plan_id: id}, ctx)
  end

  test "a plan in use is not deleted, and the error says where", ctx do
    %{id: plan_id} = plan!(ctx)
    user = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})

    assert {:ok, %{usage_plan_id: ^plan_id}} =
             run(
               AdminTools,
               :update_proxy_user,
               %{proxy_user_id: user.id, usage_plan_id: plan_id},
               ctx
             )

    assert {:error, message} =
             run(UsagePlanTools, :delete_usage_plan, %{usage_plan_id: plan_id}, ctx)

    assert inspect(message) =~ "1 proxy user"
  end

  test "assigning a plan needs the licence; leaving it out keeps it, null clears it", ctx do
    %{id: plan_id} = plan!(ctx)
    user = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})

    site =
      RP.create_reverse_site!(ctx.tenant,
        hostname: RP.unique_hostname("mcp-plan"),
        upstream_port: 9
      )

    {:ok, issuer} =
      run(
        AdminTools,
        :create_trusted_issuer,
        %{
          name: "idp",
          issuer: "https://idp.example.com/",
          jwks_url: "https://idp.example.com/jwks",
          audiences: ["a"],
          unmapped_usage_plan_id: plan_id
        },
        ctx
      )

    assert issuer.unmapped_usage_plan_id == plan_id

    {:ok, _} =
      run(AdminTools, :update_proxy_user, %{proxy_user_id: user.id, usage_plan_id: plan_id}, ctx)

    assert {:ok, %{default_usage_plan_id: ^plan_id, rate_limit_fields: true}} =
             run(
               ReverseProxyTools,
               :update_reverse_site,
               %{
                 reverse_site_id: site.id,
                 default_usage_plan_id: plan_id,
                 rate_limit_fields: true
               },
               ctx
             )

    set_licence(false)
    other = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})

    assert {:error, _} =
             run(
               AdminTools,
               :update_proxy_user,
               %{proxy_user_id: other.id, usage_plan_id: plan_id},
               ctx
             )

    assert {:ok, %{usage_plan_id: ^plan_id}} =
             run(
               AdminTools,
               :update_proxy_user,
               %{proxy_user_id: user.id, display_name: "kept"},
               ctx
             )

    assert {:ok, %{usage_plan_id: nil}} =
             run(
               AdminTools,
               :update_proxy_user,
               %{proxy_user_id: user.id, usage_plan_id: nil},
               ctx
             )

    assert {:ok, %{unmapped_usage_plan_id: nil}} =
             run(
               AdminTools,
               :update_trusted_issuer,
               %{trusted_issuer_id: issuer.id, unmapped_usage_plan_id: nil},
               ctx
             )

    assert {:ok, %{default_usage_plan_id: nil}} =
             run(
               ReverseProxyTools,
               :update_reverse_site,
               %{reverse_site_id: site.id, default_usage_plan_id: nil},
               ctx
             )
  end

  test "another tenant's plan is refused", ctx do
    other_tenant = RP.create_reverse_tenant!()

    other_ctx = %{
      ctx
      | tenant: other_tenant,
        actor: TestHelpers.member_with_key(other_tenant, :tenant_admin)
    }

    %{id: foreign} = plan!(other_ctx)
    user = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})

    assert {:error, _} =
             run(
               AdminTools,
               :update_proxy_user,
               %{proxy_user_id: user.id, usage_plan_id: foreign},
               ctx
             )
  end

  test "a caller's usage is shown and reset; reset needs no licence", ctx do
    user = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})
    key = {ctx.tenant.id, "forward", "user:" <> user.id}
    limit = %{requests: 10, period: :day}
    on_exit(fn -> CallerLimits.forget(ctx.tenant.id, "user:" <> user.id) end)

    for _ <- 1..3, do: {:ok, _} = Quota.count(Quota.table(), key, limit, DateTime.utc_now())

    assert {:ok, %{usage: [%{bucket: "forward", period: :day, used: 3}]}} =
             run(UsagePlanTools, :get_caller_usage, %{proxy_user_id: user.id}, ctx)

    set_licence(false)

    assert {:ok, %{reset: true}} =
             run(UsagePlanTools, :reset_caller_usage, %{caller_key: "user:" <> user.id}, ctx)

    assert {:ok, %{usage: []}} =
             run(UsagePlanTools, :get_caller_usage, %{proxy_user_id: user.id}, ctx)

    assert {:error, message} = run(UsagePlanTools, :get_caller_usage, %{caller_key: "x"}, ctx)
    assert inspect(message) =~ "caller_key must start"
  end
end
