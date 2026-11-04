defmodule AlterneraProxy.Accounts.UsagePlanTest do
  @moduledoc """
  `Accounts.UsagePlan`: a rate, a quota or both, the burst's default, the
  `client_auth` gate (create and loosen need it; tighten, rename and delete
  do not), deleting a plan in use refused, and the plan fields on a proxy
  user, a trusted issuer and a reverse site: the licence to set one, none to
  clear it, the same tenant's plans only, an anonymous plan only where
  sign-in is optional, and a broadcast on each change.

  async: false — the licence override is global.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.JwtTestHelpers, only: [create_issuer!: 2]

  alias AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged
  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.TestHelpers
  alias Ash.Resource.Info

  setup do
    original = Licensing.configured_features()
    on_exit(fn -> Licensing.put_test_override(:features, Map.new(original)) end)
    set_licence(true)

    tenant = RP.create_reverse_tenant!()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    %{tenant: tenant, admin: admin}
  end

  defp set_licence(client_auth?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, client_auth?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp new_plan(ctx, attrs) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{tenant_id: ctx.tenant.id, name: "plan-#{System.unique_integer()}"}, attrs),
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.create(actor: ctx.admin, tenant: ctx.tenant.id)
  end

  defp new_plan!(ctx, attrs) do
    {:ok, plan} = new_plan(ctx, attrs)
    plan
  end

  defp write(ctx, record, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, actor: ctx.admin, tenant: ctx.tenant.id)
    |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)
  end

  defp remove(ctx, plan) do
    plan
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: ctx.admin, tenant: ctx.tenant.id)
    |> Ash.destroy(actor: ctx.admin, tenant: ctx.tenant.id)
  end

  @rate %{rate_requests: 10, rate_per_seconds: 1}
  @quota %{quota_requests: 1000, quota_period: :day}

  describe "a plan" do
    test "has a rate, a quota or both", ctx do
      assert {:ok, %{rate_requests: 10, rate_burst: 10, quota_requests: nil}} =
               new_plan(ctx, @rate)

      assert {:ok, %{quota_period: :day, rate_burst: nil}} = new_plan(ctx, @quota)

      assert {:ok, %{rate_burst: 25}} =
               new_plan(ctx, Map.merge(@quota, %{@rate | rate_requests: 25}))

      assert {:ok, %{rate_burst: 3}} = new_plan(ctx, Map.put(@rate, :rate_burst, 3))
    end

    test "is refused with neither, half a pair, numbers out of range or a taken name", ctx do
      for attrs <- [
            %{},
            %{rate_requests: 10},
            %{rate_per_seconds: 1},
            %{quota_requests: 5},
            %{quota_period: :month},
            %{rate_burst: 5, quota_requests: 5, quota_period: :day},
            %{@rate | rate_per_seconds: 3601},
            %{@rate | rate_requests: 0},
            %{@quota | quota_requests: 10_000_000_001},
            %{@quota | quota_period: :week}
          ] do
        assert {:error, %Ash.Error.Invalid{}} = new_plan(ctx, attrs), inspect(attrs)
      end

      new_plan!(ctx, Map.put(@rate, :name, "gold"))
      assert {:error, %Ash.Error.Invalid{}} = new_plan(ctx, Map.put(@rate, :name, "gold"))
    end

    test "loses its burst with its rate", ctx do
      plan = new_plan!(ctx, Map.merge(@rate, @quota))

      assert {:ok, %{rate_requests: nil, rate_burst: nil}} =
               write(ctx, plan, %{rate_requests: nil, rate_per_seconds: nil})
    end

    test "every write is broadcast", ctx do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, BroadcastCallerLimitsChanged.topic())
      tenant_id = ctx.tenant.id

      plan = new_plan!(ctx, @rate)
      assert_receive {:caller_limits_changed, ^tenant_id}

      {:ok, plan} = write(ctx, plan, %{name: "renamed"})
      assert_receive {:caller_limits_changed, ^tenant_id}

      assert :ok = remove(ctx, plan)
      assert_receive {:caller_limits_changed, ^tenant_id}
    end
  end

  describe "without the client_auth licence" do
    test "a plan cannot be created or loosened, but can be tightened, renamed and deleted",
         ctx do
      plan =
        new_plan!(ctx, Map.merge(%{@rate | rate_requests: 100}, %{@quota | quota_period: :day}))

      set_licence(false)

      assert {:error, %Ash.Error.Forbidden{}} = new_plan(ctx, @rate)

      for loosen <- [
            %{rate_requests: 101},
            %{rate_burst: 200},
            %{rate_per_seconds: 1, rate_requests: 200},
            %{rate_requests: nil, rate_per_seconds: nil},
            %{quota_requests: 1001},
            %{quota_period: :month, quota_requests: 1001},
            %{quota_requests: nil, quota_period: nil}
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = write(ctx, plan, loosen), inspect(loosen)
      end

      assert {:ok, plan} = write(ctx, plan, %{rate_requests: 50, rate_burst: 50})
      assert {:ok, plan} = write(ctx, plan, %{rate_per_seconds: 2})
      assert {:ok, plan} = write(ctx, plan, %{quota_requests: 500})
      assert {:ok, plan} = write(ctx, plan, %{quota_period: :month, quota_requests: 500})
      assert {:ok, plan} = write(ctx, plan, %{name: "lapsed", description: "kept"})
      assert :ok = remove(ctx, plan)
    end

    test "adding a limit tightens", ctx do
      plan = new_plan!(ctx, @rate)
      set_licence(false)
      assert {:ok, %{quota_requests: 1000}} = write(ctx, plan, @quota)
    end
  end

  describe "assigned" do
    setup ctx do
      plan = new_plan!(ctx, @rate)
      user = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})
      issuer = create_issuer!(ctx.tenant, %{accept_unmapped_subjects: true})

      site =
        RP.create_reverse_site!(ctx.tenant,
          hostname: RP.unique_hostname("plans"),
          upstream_port: 9
        )

      %{plan: plan, user: user, issuer: issuer, site: site}
    end

    test "to a proxy user, an issuer and a site; deleting the plan is then refused", ctx do
      assert {:ok, user} = write(ctx, ctx.user, %{usage_plan_id: ctx.plan.id})
      assert user.usage_plan_id == ctx.plan.id

      assert {:ok, issuer} = write(ctx, ctx.issuer, %{unmapped_usage_plan_id: ctx.plan.id})

      assert {:ok, site} =
               write(ctx, ctx.site, %{
                 sign_in: :optional,
                 default_usage_plan_id: ctx.plan.id,
                 anonymous_usage_plan_id: ctx.plan.id,
                 rate_limit_fields: true
               })

      assert site.rate_limit_fields

      assert {:error, %Ash.Error.Invalid{} = error} = remove(ctx, ctx.plan)
      assert Exception.message(error) =~ "1 proxy user, 1 trusted issuer, 1 reverse site"

      {:ok, _} = write(ctx, user, %{usage_plan_id: nil})
      {:ok, _} = write(ctx, issuer, %{unmapped_usage_plan_id: nil})

      {:ok, _} =
        write(ctx, site, %{default_usage_plan_id: nil, anonymous_usage_plan_id: nil})

      assert :ok = remove(ctx, ctx.plan)
    end

    test "needs the licence; clearing one does not", ctx do
      {:ok, user} = write(ctx, ctx.user, %{usage_plan_id: ctx.plan.id})
      {:ok, site} = write(ctx, ctx.site, %{default_usage_plan_id: ctx.plan.id})
      set_licence(false)

      other = TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []})
      assert {:error, %Ash.Error.Forbidden{}} = write(ctx, other, %{usage_plan_id: ctx.plan.id})

      assert {:error, %Ash.Error.Forbidden{}} =
               write(ctx, ctx.issuer, %{unmapped_usage_plan_id: ctx.plan.id})

      assert {:error, %Ash.Error.Forbidden{}} = write(ctx, site, %{rate_limit_fields: true})

      assert {:ok, %{usage_plan_id: nil}} = write(ctx, user, %{usage_plan_id: nil})

      assert {:ok, %{default_usage_plan_id: nil}} =
               write(ctx, site, %{default_usage_plan_id: nil})
    end

    test "only the same tenant's plans", ctx do
      other_tenant = RP.create_reverse_tenant!()

      {:ok, foreign} =
        UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(@rate, %{tenant_id: other_tenant.id, name: "x"})
        )
        |> Ash.create(authorize?: false, tenant: other_tenant.id)

      assert {:error, %Ash.Error.Invalid{}} = write(ctx, ctx.user, %{usage_plan_id: foreign.id})

      assert {:error, %Ash.Error.Invalid{}} =
               write(ctx, ctx.issuer, %{unmapped_usage_plan_id: foreign.id})

      assert {:error, %Ash.Error.Invalid{}} =
               write(ctx, ctx.site, %{default_usage_plan_id: foreign.id})

      assert {:error, %Ash.Error.Invalid{}} =
               write(ctx, ctx.user, %{usage_plan_id: Ecto.UUID.generate()})
    end

    test "an anonymous plan only where sign-in is optional", ctx do
      for sign_in <- [:open, :required] do
        assert {:error, %Ash.Error.Invalid{}} =
                 write(ctx, ctx.site, %{sign_in: sign_in, anonymous_usage_plan_id: ctx.plan.id})
      end

      {:ok, site} =
        write(ctx, ctx.site, %{sign_in: :optional, anonymous_usage_plan_id: ctx.plan.id})

      assert {:error, %Ash.Error.Invalid{}} = write(ctx, site, %{sign_in: :required})

      assert {:ok, %{sign_in: :required}} =
               write(ctx, site, %{sign_in: :required, anonymous_usage_plan_id: nil})
    end

    test "a change to an assignment is broadcast, another change is not", ctx do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, BroadcastCallerLimitsChanged.topic())
      tenant_id = ctx.tenant.id

      {:ok, user} = write(ctx, ctx.user, %{usage_plan_id: ctx.plan.id})
      assert_receive {:caller_limits_changed, ^tenant_id}

      {:ok, _} = write(ctx, user, %{display_name: "renamed"})
      refute_receive {:caller_limits_changed, _}, 100

      {:ok, _} = write(ctx, ctx.site, %{default_usage_plan_id: ctx.plan.id})
      assert_receive {:caller_limits_changed, ^tenant_id}

      {:ok, _} = write(ctx, ctx.issuer, %{unmapped_usage_plan_id: ctx.plan.id})
      assert_receive {:caller_limits_changed, ^tenant_id}
    end
  end

  test "deleting the tenant takes its plans and their assignments with it", ctx do
    plan = new_plan!(ctx, @rate)

    {:ok, _} =
      write(ctx, TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: []}), %{
        usage_plan_id: plan.id
      })

    tenant_id = ctx.tenant.id
    AlterneraProxy.Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant_id)])

    assert {:ok, nil} = Ash.get(UsagePlan, plan.id, authorize?: false, not_found_error?: false)
  end

  test "ReverseSite reads its plan fields", ctx do
    assert %{default_usage_plan_id: nil, anonymous_usage_plan_id: nil, rate_limit_fields: false} =
             RP.create_reverse_site!(ctx.tenant,
               hostname: RP.unique_hostname("fields"),
               upstream_port: 9
             )

    assert Info.attribute(ReverseSite, :rate_limit_fields)
  end
end
