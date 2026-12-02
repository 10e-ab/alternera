defmodule AlterneraProxy.Proxy.CallerLimits.PlansTest do
  @moduledoc """
  `CallerLimits.Plans` loads plans and assignments into ETS and resolves a
  caller's plan in order: its own, its issuer's for unmapped callers, the
  site's default, the site's anonymous plan where sign-in is optional.
  `CallerLimits.check/5` counts against what it resolved.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.JwtTestHelpers, only: [create_issuer!: 2]

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Proxy.CallerLimits
  alias AlterneraProxy.Proxy.CallerLimits.Plans
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.Proxy.CallerLimits.Rate
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = RP.create_reverse_tenant!()

    site =
      RP.create_reverse_site!(tenant, hostname: RP.unique_hostname("plans"), upstream_port: 9)

    tables = [
      plans: :ets.new(:plans, [:public, :set]),
      rate: :ets.new(:rate, [:public, :set]),
      quota: :ets.new(:quota, [:public, :set])
    ]

    %{tenant: tenant, site: site, tables: tables}
  end

  defp plan!(tenant, attrs) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{tenant_id: tenant.id, name: "p#{System.unique_integer([:positive])}"}, attrs),
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp set!(record, tenant, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id)
    |> Ash.update!(authorize?: false)
  end

  defp scope(site, sign_in), do: %{site_id: site.id, sign_in: sign_in}

  test "resolution order, and a tenant with no plan has none", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx
    t = tables[:plans]
    own = plan!(tenant, %{rate_requests: 1, rate_per_seconds: 1})
    issuer_plan = plan!(tenant, %{rate_requests: 2, rate_per_seconds: 1})
    default = plan!(tenant, %{rate_requests: 3, rate_per_seconds: 1})
    anonymous = plan!(tenant, %{quota_requests: 4, quota_period: :day})

    user =
      TestHelpers.create_proxy_user(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: own.id})

    other_user = TestHelpers.create_proxy_user(tenant, %{auth_methods: []})

    issuer =
      create_issuer!(tenant, %{}) |> set!(tenant, %{unmapped_usage_plan_id: issuer_plan.id})

    set!(site, tenant, %{
      sign_in: :optional,
      sign_in_methods: [:api_key],
      default_usage_plan_id: default.id,
      anonymous_usage_plan_id: anonymous.id
    })

    assert Plans.plan_for(t, tenant.id, scope(site, :optional), %{proxy_user_id: user.id}) == nil
    assert :ok = Plans.load(t, tenant.id)

    pick = fn scope, auth -> (Plans.plan_for(t, tenant.id, scope, auth) || %{id: nil}).id end
    jwt = %{method: :jwt, trusted_issuer_id: issuer.id, subject: "s"}

    assert pick.(scope(site, :optional), %{proxy_user_id: user.id}) == own.id
    assert pick.(scope(site, :optional), jwt) == issuer_plan.id
    assert pick.(scope(site, :optional), %{proxy_user_id: other_user.id}) == default.id
    assert pick.(scope(site, :optional), nil) == anonymous.id
    assert pick.(scope(site, :required), nil) == nil
    assert pick.(scope(site, :open), %{proxy_user_id: user.id}) == nil
    assert pick.(:forward, %{proxy_user_id: user.id}) == own.id
    assert pick.(:forward, %{proxy_user_id: other_user.id}) == nil

    assert %{rate: nil, quota: %{requests: 4, period: :day}} =
             Plans.plan_for(t, tenant.id, scope(site, :optional), nil)

    # Unassigning reloads to fewer rows; the other tenant is untouched.
    other = RP.create_reverse_tenant!()
    :ets.insert(t, {{other.id, :tenant}, true})
    set!(user, tenant, %{usage_plan_id: nil})
    assert :ok = Plans.load(t, tenant.id)
    assert pick.(:forward, %{proxy_user_id: user.id}) == nil
    assert :ets.member(t, {other.id, :tenant})
    assert :ok = Plans.load(t, :all)
    refute :ets.member(t, {other.id, :tenant})
  end

  test "check counts the rate per site and refuses with the fields", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx

    plan =
      plan!(tenant, %{
        rate_requests: 1,
        rate_per_seconds: 60,
        quota_requests: 10,
        quota_period: :day
      })

    user =
      TestHelpers.create_proxy_user(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)

    auth = %{proxy_user_id: user.id}
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-04 12:00:00Z])
    at = scope(site, :required)

    assert {:ok, [{"ratelimit-policy", policy}, {"ratelimit", left}]} =
             CallerLimits.check(tenant.id, at, auth, "10.0.0.1", opts)

    assert policy == ~s("rate";q=1;w=60, "quota";q=10;w=86400)
    assert left == ~s("rate";r=0;t=60, "quota";r=9;t=43200)

    assert {:refuse, :rate_limited, 60_000, fields} =
             CallerLimits.check(tenant.id, at, auth, "10.0.0.1", opts)

    assert {"retry-after", "60"} in fields
    # The refusal took nothing of the quota.
    assert [{_, 1, 0}] = Quota.rows(tables[:quota])

    # The forward door is a bucket of its own.
    assert {:ok, _} = CallerLimits.check(tenant.id, :forward, auth, "10.0.0.1", opts)

    assert :unlimited = CallerLimits.check(tenant.id, at, %{method: "internal"}, nil, opts)

    assert :unlimited =
             CallerLimits.check(tenant.id, at, %{proxy_user_id: Ecto.UUID.generate()}, nil, opts)

    :ok =
      CallerLimits.forget(tenant.id, "user:" <> user.id, Keyword.take(tables, [:rate, :quota]))

    assert {:ok, _} = CallerLimits.check(tenant.id, at, auth, "10.0.0.1", opts)
  end

  test "check_with_plan names the plan counted against, a refusal's too", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx
    plan = plan!(tenant, %{rate_requests: 1, rate_per_seconds: 60})

    user =
      TestHelpers.create_proxy_user(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-04 12:00:00Z])
    at = scope(site, :required)
    auth = %{proxy_user_id: user.id}

    assert {{:ok, _fields}, plan_id} =
             CallerLimits.check_with_plan(tenant.id, at, auth, "10.0.0.1", opts)

    assert plan_id == plan.id

    assert {{:refuse, :rate_limited, _ms, _fields}, ^plan_id} =
             CallerLimits.check_with_plan(tenant.id, at, auth, "10.0.0.1", opts)

    # No plan, or an internal replay: not counted, no plan.
    other = %{proxy_user_id: Ecto.UUID.generate()}
    assert {:unlimited, nil} = CallerLimits.check_with_plan(tenant.id, at, other, nil, opts)

    assert {:unlimited, nil} =
             CallerLimits.check_with_plan(tenant.id, at, %{method: "internal"}, nil, opts)
  end

  test "a quota refusal takes nothing of the rate", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx

    plan =
      plan!(tenant, %{
        rate_requests: 100,
        rate_per_seconds: 1,
        quota_requests: 1,
        quota_period: :month
      })

    user =
      TestHelpers.create_proxy_user(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-30 23:00:00Z])
    auth = %{proxy_user_id: user.id}

    assert {:ok, _} = CallerLimits.check(tenant.id, scope(site, :required), auth, nil, opts)
    [{_, tat_after_one}] = Rate.rows(tables[:rate])

    assert {:refuse, :quota_exceeded, 3_600_000, fields} =
             CallerLimits.check(tenant.id, scope(site, :required), auth, nil, opts)

    assert {"retry-after", "3600"} in fields
    assert [{_, ^tat_after_one}] = Rate.rows(tables[:rate])
  end
end
