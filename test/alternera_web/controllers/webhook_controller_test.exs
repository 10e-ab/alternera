defmodule AlterneraWeb.WebhookControllerTest do
  @moduledoc """
  `POST /api/webhooks/scenarios/:token` runs in the `:api` pipeline (an API
  key names the caller) and the token names the scenario. Pinned here: the
  caller must belong to the scenario's tenant (a foreign key + a known token
  used to run it), the returned execution id is the id of the row the run
  really creates (it used to be a throwaway UUID), and unknown tokens are
  rate limited per client IP so the token cannot be guessed.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers,
    only: [
      create_tenant: 0,
      create_user: 1,
      create_membership: 2,
      create_api_key: 2,
      assert_eventually: 2,
      set_feature_flag: 2
    ]

  require Ash.Query

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Settings.Defaults
  alias Alternera.Testing.{Scenario, ScenarioExecution}
  alias Alternera.TrustedProxies

  setup %{conn: conn} do
    AuthRateLimiter.clear_all()
    on_exit(fn -> AuthRateLimiter.clear_all() end)

    # Scenarios are off by default; these tests exercise the feature itself.
    set_feature_flag(:scenarios_enabled, true)

    tenant = create_tenant()
    %{tenant: tenant, scenario: create_scenario(tenant), conn: with_key(conn, tenant)}
  end

  describe "with the scenarios feature off" do
    test "a valid token is 404 and the scenario does not run", %{
      conn: conn,
      scenario: scenario,
      tenant: tenant
    } do
      set_feature_flag(:scenarios_enabled, false)

      conn = post(conn, "/api/webhooks/scenarios/#{scenario.webhook_token}")

      assert json_response(conn, 404) == %{"error" => "Not found"}

      assert [] ==
               ScenarioExecution
               |> Ash.Query.filter(scenario_id == ^scenario.id)
               |> Ash.read!(authorize?: false, tenant: tenant.id)
    end
  end

  test "with the tenant's Tests off the scenario does not run", ctx do
    actor = Alternera.SystemActor.new()
    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :tests, false, actor)

    conn = trigger(ctx.conn, ctx.scenario.webhook_token)
    assert json_response(conn, 404) == %{"error" => "Tests is turned off for this tenant"}

    assert [] ==
             ScenarioExecution
             |> Ash.Query.filter(scenario_id == ^ctx.scenario.id)
             |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
  end

  # A tenant-bound API key for a member of `tenant`.
  defp with_key(conn, tenant) do
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant)
    put_req_header(conn, "authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
  end

  defp create_scenario(tenant, attrs \\ %{}) do
    Scenario
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Webhook scenario #{System.unique_integer([:positive])}",
          steps: [],
          enabled: true,
          webhook_enabled: true
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A tenant-LESS super-admin key: it is pinned to no tenant, so the bypass
  # (not a membership) is what decides which tenants it reaches.
  defp super_admin_key(user) do
    Alternera.Accounts.ApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{
        user_id: user.id,
        name: "super admin key #{System.unique_integer([:positive])}",
        role: :super_admin,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      },
      authorize?: false
    )
    |> Ash.create!()
    |> then(& &1.__metadata__[:plaintext_api_key])
  end

  defp trigger(conn, token), do: post(conn, "/api/webhooks/scenarios/#{token}")

  test "202 carries the id of the execution row the run creates", %{
    conn: conn,
    tenant: tenant,
    scenario: scenario
  } do
    conn = trigger(conn, scenario.webhook_token)

    assert %{"status" => "accepted", "execution_id" => execution_id, "execution_ids" => [id]} =
             json_response(conn, 202)

    assert execution_id == id

    assert_eventually(
      fn ->
        assert {:ok, execution} =
                 Ash.get(ScenarioExecution, execution_id, authorize?: false, tenant: tenant.id)

        assert execution.scenario_id == scenario.id
        assert execution.triggered_by == :webhook
      end,
      timeout: 5_000
    )
  end

  test "a scenario naming the same environment twice runs it once", %{
    conn: conn,
    tenant: tenant
  } do
    # Nothing validates uniqueness on `environment_ids` — it is a plain
    # `{:array, :uuid}` writable over JSON:API and MCP — and a repeat used to
    # hand both entries the SAME pre-minted execution id: the second create
    # collided on the primary key and was swallowed by the executor's
    # partial-success aggregation, so the caller held an id that never existed.
    environment_id = Ecto.UUID.generate()
    scenario = create_scenario(tenant, %{environment_ids: [environment_id, environment_id]})

    assert %{"execution_id" => execution_id, "execution_ids" => ids} =
             json_response(trigger(conn, scenario.webhook_token), 202)

    assert ids == [execution_id],
           "a duplicated environment promised more execution ids than rows: #{inspect(ids)}"

    assert_eventually(
      fn ->
        assert {:ok, [execution]} =
                 ScenarioExecution
                 |> Ash.Query.filter(scenario_id == ^scenario.id)
                 |> Ash.read(authorize?: false, tenant: tenant.id)

        assert execution.id == execution_id
      end,
      timeout: 5_000
    )
  end

  test "a key from another tenant gets 404, and the scenario does not run", %{
    conn: conn,
    tenant: tenant,
    scenario: scenario
  } do
    foreign_conn = with_key(recycle(conn), create_tenant())

    assert json_response(trigger(foreign_conn, scenario.webhook_token), 404)

    # Nothing started: no execution row for this scenario appears.
    Process.sleep(200)

    assert {:ok, []} =
             ScenarioExecution
             |> Ash.Query.filter(scenario_id == ^scenario.id)
             |> Ash.read(authorize?: false, tenant: tenant.id)
  end

  test "a disabled tenant refuses its own key with 403, and the scenario does not run", %{
    conn: conn,
    tenant: tenant,
    scenario: scenario
  } do
    # Disable Tenant no longer disables the tenant's API keys, so the key
    # still authenticates; the webhook has to refuse the tenant itself.
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)

    assert %{"error" => "This tenant is disabled"} =
             json_response(trigger(conn, scenario.webhook_token), 403)

    Process.sleep(200)

    assert {:ok, []} =
             ScenarioExecution
             |> Ash.Query.filter(scenario_id == ^scenario.id)
             |> Ash.read(authorize?: false, tenant: tenant.id)
  end

  test "a super admin key runs a scenario in a tenant it has no membership in", %{
    conn: conn,
    tenant: tenant,
    scenario: scenario
  } do
    # The tenant-less super-admin key is the reason the lookup cannot simply
    # demand a membership: under the licensed bypass it reaches every tenant.
    # It used to get there by enumerating every tenant in the installation and
    # probing the token in each; now the token names its tenant and the key is
    # checked against that one.
    Alternera.Licensing.put_test_override(:pro, true)
    Alternera.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    set_feature_flag(:scenarios_enabled, true)

    super_admin = create_user(%{is_super_admin: true})

    admin_conn =
      conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{super_admin_key(super_admin)}")

    assert %{"execution_id" => execution_id} =
             json_response(trigger(admin_conn, scenario.webhook_token), 202)

    assert_eventually(
      fn ->
        assert {:ok, execution} =
                 Ash.get(ScenarioExecution, execution_id, authorize?: false, tenant: tenant.id)

        assert execution.scenario_id == scenario.id
      end,
      timeout: 5_000
    )
  end

  test "an unknown token is 404 and, repeated, blocks the client IP with 429", %{conn: conn} do
    max_attempts = Defaults.failed_auth_max_attempts()

    for _ <- 1..max_attempts do
      assert json_response(trigger(conn, "not-a-token"), 404)
    end

    assert %{"error" => "Too many requests"} = json_response(trigger(conn, "not-a-token"), 429)
  end

  test "behind a trusted proxy, callers are limited per forwarded client, not per hop", %{
    conn: conn
  } do
    # Without this the rate limiter keys on the balancer's address, so one
    # token guesser locks out every other webhook caller behind it.
    TrustedProxies.configure!("127.0.0.1")
    on_exit(fn -> TrustedProxies.configure!(nil) end)

    guesser = fn -> put_req_header(recycle(conn), "x-forwarded-for", "203.0.113.9") end
    bystander = put_req_header(recycle(conn), "x-forwarded-for", "203.0.113.10")

    for _ <- 1..Defaults.failed_auth_max_attempts() do
      assert json_response(trigger(guesser.(), "not-a-token"), 404)
    end

    assert json_response(trigger(guesser.(), "not-a-token"), 429)
    assert json_response(trigger(bystander, "not-a-token"), 404)
  end

  test "a blocked IP cannot use a valid token either", %{conn: conn, scenario: scenario} do
    for _ <- 1..Defaults.failed_auth_max_attempts() do
      trigger(conn, "not-a-token")
    end

    assert json_response(trigger(conn, scenario.webhook_token), 429)
  end

  test "webhook disabled is 403 and a disabled scenario is 409", %{conn: conn, tenant: tenant} do
    # Toggling the webhook off clears the token, so the old token is simply
    # unknown; a token must be looked up on a scenario that has one but has
    # the flag off — build that state directly.
    no_webhook =
      create_scenario(tenant)
      |> Ash.Changeset.for_update(:update, %{webhook_enabled: false})
      |> Ash.Changeset.force_change_attribute(:webhook_token, "kept-token-#{tenant.id}")
      |> Ash.update!(authorize?: false, tenant: tenant.id)

    assert no_webhook.webhook_token
    assert json_response(trigger(conn, no_webhook.webhook_token), 403)

    disabled =
      create_scenario(tenant)
      |> Ash.Changeset.for_update(:update, %{enabled: false})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

    assert json_response(trigger(conn, disabled.webhook_token), 409)
  end
end
