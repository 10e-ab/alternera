defmodule Alternera.Proxy.ClientLimits.PlansTest do
  @moduledoc """
  `ClientLimits.Plans` loads plans and assignments into ETS and resolves a
  client's plan in order: its own, its issuer's for unmapped clients, the
  site's default, the site's anonymous plan where sign-in is optional.
  `ClientLimits.check/5` counts against what it resolved.
  """
  use Alternera.DataCase, async: true

  import Alternera.JwtTestHelpers, only: [create_issuer!: 2]

  alias Alternera.Accounts.UsagePlan
  alias Alternera.Proxy.ClientLimits
  alias Alternera.Proxy.ClientLimits.Plans
  alias Alternera.Proxy.ClientLimits.Quota
  alias Alternera.Proxy.ClientLimits.Rate
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.TestHelpers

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
      TestHelpers.create_client(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: own.id})

    other_user = TestHelpers.create_client(tenant, %{auth_methods: []})

    issuer =
      create_issuer!(tenant, %{}) |> set!(tenant, %{unmapped_usage_plan_id: issuer_plan.id})

    set!(site, tenant, %{
      sign_in: :optional,
      sign_in_methods: [:api_key],
      default_usage_plan_id: default.id,
      anonymous_usage_plan_id: anonymous.id
    })

    assert Plans.plan_for(t, tenant.id, scope(site, :optional), %{client_id: user.id}) == nil
    assert :ok = Plans.load(t, tenant.id)

    pick = fn scope, auth -> (Plans.plan_for(t, tenant.id, scope, auth) || %{id: nil}).id end
    jwt = %{method: :jwt, trusted_issuer_id: issuer.id, subject: "s"}

    assert pick.(scope(site, :optional), %{client_id: user.id}) == own.id
    assert pick.(scope(site, :optional), jwt) == issuer_plan.id
    assert pick.(scope(site, :optional), %{client_id: other_user.id}) == default.id
    assert pick.(scope(site, :optional), nil) == anonymous.id
    assert pick.(scope(site, :required), nil) == nil
    assert pick.(scope(site, :open), %{client_id: user.id}) == nil
    assert pick.(:forward, %{client_id: user.id}) == own.id
    assert pick.(:forward, %{client_id: other_user.id}) == nil

    assert %{rate: nil, quota: %{requests: 4, period: :day}} =
             Plans.plan_for(t, tenant.id, scope(site, :optional), nil)

    # Unassigning reloads to fewer rows; the other tenant is untouched.
    other = RP.create_reverse_tenant!()
    :ets.insert(t, {{other.id, :tenant}, true})
    set!(user, tenant, %{usage_plan_id: nil})
    assert :ok = Plans.load(t, tenant.id)
    assert pick.(:forward, %{client_id: user.id}) == nil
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
      TestHelpers.create_client(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)

    auth = %{client_id: user.id}
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-04 12:00:00Z])
    at = scope(site, :required)

    assert {:ok, [{"ratelimit-policy", policy}, {"ratelimit", left}]} =
             ClientLimits.check(tenant.id, at, auth, "10.0.0.1", opts)

    assert policy == ~s("rate";q=1;w=60, "quota";q=10;w=86400)
    assert left == ~s("rate";r=0;t=60, "quota";r=9;t=43200)

    assert {:refuse, :rate_limited, 60_000, fields} =
             ClientLimits.check(tenant.id, at, auth, "10.0.0.1", opts)

    assert {"retry-after", "60"} in fields
    # The refusal took nothing of the quota.
    assert [{_, 1, 0}] = Quota.rows(tables[:quota])

    # The forward door is a bucket of its own.
    assert {:ok, _} = ClientLimits.check(tenant.id, :forward, auth, "10.0.0.1", opts)

    assert :unlimited = ClientLimits.check(tenant.id, at, %{method: "internal"}, nil, opts)

    assert :unlimited =
             ClientLimits.check(tenant.id, at, %{client_id: Ecto.UUID.generate()}, nil, opts)

    :ok =
      ClientLimits.forget(tenant.id, "client:" <> user.id, Keyword.take(tables, [:rate, :quota]))

    assert {:ok, _} = ClientLimits.check(tenant.id, at, auth, "10.0.0.1", opts)
  end

  # F49: an IPv6 subscriber is routed a whole /64; counting each address
  # would hand an anonymous client a fresh bucket per address.
  test "an anonymous client is counted by its IPv6 /64", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx
    anonymous = plan!(tenant, %{rate_requests: 1, rate_per_seconds: 60})
    set!(site, tenant, %{sign_in: :optional, anonymous_usage_plan_id: anonymous.id})
    :ok = Plans.load(tables[:plans], tenant.id)

    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-04 12:00:00Z])
    at = scope(site, :optional)

    assert {:ok, _} = ClientLimits.check(tenant.id, at, nil, "2001:db8:1:2::1", opts)

    assert {:refuse, :rate_limited, _ms, _fields} =
             ClientLimits.check(tenant.id, at, nil, {0x2001, 0xDB8, 1, 2, 9, 9, 9, 9}, opts)

    assert {:ok, _} = ClientLimits.check(tenant.id, at, nil, "2001:db8:1:3::1", opts)
    assert {:ok, _} = ClientLimits.check(tenant.id, at, nil, "10.0.0.1", opts)

    assert {:refuse, :rate_limited, _, _} =
             ClientLimits.check(tenant.id, at, nil, "10.0.0.1", opts)
  end

  test "check_with_plan names the plan counted against, a refusal's too", ctx do
    %{tenant: tenant, site: site, tables: tables} = ctx
    plan = plan!(tenant, %{rate_requests: 1, rate_per_seconds: 60})

    user =
      TestHelpers.create_client(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-04 12:00:00Z])
    at = scope(site, :required)
    auth = %{client_id: user.id}

    assert {{:ok, _fields}, plan_id} =
             ClientLimits.check_with_plan(tenant.id, at, auth, "10.0.0.1", opts)

    assert plan_id == plan.id

    assert {{:refuse, :rate_limited, _ms, _fields}, ^plan_id} =
             ClientLimits.check_with_plan(tenant.id, at, auth, "10.0.0.1", opts)

    # No plan, or an internal replay: not counted, no plan.
    other = %{client_id: Ecto.UUID.generate()}
    assert {:unlimited, nil} = ClientLimits.check_with_plan(tenant.id, at, other, nil, opts)

    assert {:unlimited, nil} =
             ClientLimits.check_with_plan(tenant.id, at, %{method: "internal"}, nil, opts)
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
      TestHelpers.create_client(tenant, %{auth_methods: []})
      |> set!(tenant, %{usage_plan_id: plan.id})

    :ok = Plans.load(tables[:plans], tenant.id)
    opts = Keyword.merge(tables, now_us: 0, now: ~U[2026-11-30 23:00:00Z])
    auth = %{client_id: user.id}

    assert {:ok, _} = ClientLimits.check(tenant.id, scope(site, :required), auth, nil, opts)
    [{_, tat_after_one}] = Rate.rows(tables[:rate])

    assert {:refuse, :quota_exceeded, 3_600_000, fields} =
             ClientLimits.check(tenant.id, scope(site, :required), auth, nil, opts)

    assert {"retry-after", "3600"} in fields
    assert [{_, ^tat_after_one}] = Rate.rows(tables[:rate])
  end
end
