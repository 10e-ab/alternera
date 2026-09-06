defmodule ReactiveProxyWeb.WebhookControllerTest do
  @moduledoc """
  `POST /api/webhooks/scenarios/:token` runs in the `:api` pipeline (an API
  key names the caller) and the token names the scenario. Pinned here: the
  caller must belong to the scenario's tenant (a foreign key + a known token
  used to run it), the returned execution id is the id of the row the run
  really creates (it used to be a throwaway UUID), and unknown tokens are
  rate limited per client IP so the token cannot be guessed.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers,
    only: [
      create_tenant: 0,
      create_user: 1,
      create_membership: 2,
      create_api_key: 2,
      assert_eventually: 2
    ]

  require Ash.Query

  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Testing.{Scenario, ScenarioExecution}

  setup %{conn: conn} do
    AuthRateLimiter.clear_all()
    on_exit(fn -> AuthRateLimiter.clear_all() end)

    tenant = create_tenant()
    %{tenant: tenant, scenario: create_scenario(tenant), conn: with_key(conn, tenant)}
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

  test "an unknown token is 404 and, repeated, blocks the client IP with 429", %{conn: conn} do
    max_attempts = Defaults.failed_auth_max_attempts()

    for _ <- 1..max_attempts do
      assert json_response(trigger(conn, "not-a-token"), 404)
    end

    assert %{"error" => "Too many requests"} = json_response(trigger(conn, "not-a-token"), 429)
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
