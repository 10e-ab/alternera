defmodule ReactiveProxyWeb.WebhookController do
  @moduledoc """
  Handles webhook triggers for scenarios.

  `POST /api/webhooks/scenarios/:token` starts a scenario. The route runs
  through the `:api` pipeline, so the caller is an authenticated API key (or
  session user); the token — 32 random bytes minted by the `Scenario`
  resource — then names the scenario. Three guards:

    * the token is looked up ONLY inside the tenants the caller may act in
      (a tenant-bound key: its tenant; a personal key / session user: the
      tenants of its enabled memberships; a super admin with the licensed
      bypass: every tenant). Any other caller gets the same `404` an unknown
      token gets, so a token cannot be probed across tenants. `Scenario` is
      attribute-multitenant, so this is also what makes the lookup possible
      at all — the old tenant-less `Ash.read_one` failed with `TenantRequired`
      on every call and was logged as "not found";
    * token guessing is rate limited per client IP through
      `ReactiveProxy.Proxy.AuthRateLimiter` — an unknown or foreign token
      counts as a failed authentication, and a blocked IP is answered `429`
      before any lookup;
    * the scenario's tenant comes from the SCENARIO row, never from the
      caller.

  The response carries the id(s) of the `ScenarioExecution` row(s) the run
  will create (one per environment the scenario runs for), minted here and
  handed to the executor, so a caller can poll them.
  """

  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Testing.{Scenario, ScenarioExecutor}

  @doc """
  Triggers a scenario execution via webhook token.

  Returns:
  - 202 Accepted with `execution_id` (first environment) and `execution_ids`
    (every environment, in run order) on success
  - 403 Forbidden if webhook is disabled
  - 404 Not Found if token is invalid, scenario not found, or the caller
    does not belong to the scenario's tenant
  - 409 Conflict if scenario is disabled
  - 429 Too Many Requests when the client IP has exhausted its unknown-token
    attempts
  """
  def trigger_scenario(conn, %{"token" => token}) do
    client_ip = conn.remote_ip

    Logger.info(
      "[WebhookController] Received webhook trigger with token #{String.slice(token, 0, 8)}..."
    )

    if AuthRateLimiter.blocked?(client_ip) do
      Logger.warning(
        "[WebhookController] webhook trigger from #{:inet.ntoa(client_ip)} refused: " <>
          "too many unknown tokens"
      )

      conn
      |> put_status(:too_many_requests)
      |> json(%{error: "Too many requests"})
    else
      case find_scenario_by_token(token, conn) do
        {:ok, scenario} ->
          execution_ids =
            scenario
            |> ScenarioExecutor.environment_ids()
            |> Map.new(fn environment_id -> {environment_id, Ash.UUID.generate()} end)

          # Execute in background task
          Task.start(fn ->
            case ScenarioExecutor.execute(scenario, scenario.tenant_id,
                   triggered_by: :webhook,
                   execution_ids: execution_ids
                 ) do
              {:ok, _executions} ->
                Logger.info("[WebhookController] Webhook scenario #{scenario.id} completed")

              {:error, error} ->
                Logger.error(
                  "[WebhookController] Webhook scenario #{scenario.id} failed: #{inspect(error)}"
                )
            end
          end)

          ordered_ids =
            scenario
            |> ScenarioExecutor.environment_ids()
            |> Enum.map(&Map.fetch!(execution_ids, &1))

          conn
          |> put_status(:accepted)
          |> json(%{
            status: "accepted",
            scenario_id: scenario.id,
            execution_id: List.first(ordered_ids),
            execution_ids: ordered_ids,
            message: "Scenario execution started"
          })

        {:error, :not_found} ->
          # An unknown (or foreign-tenant) token is a failed authentication
          # attempt against this IP; enough of them block it
          # (AuthRateLimiter's threshold).
          AuthRateLimiter.record_failure(client_ip)

          conn
          |> put_status(:not_found)
          |> json(%{error: "Scenario not found"})

        {:error, :webhook_disabled} ->
          conn
          |> put_status(:forbidden)
          |> json(%{error: "Webhook disabled for this scenario"})

        {:error, :scenario_disabled} ->
          conn
          |> put_status(:conflict)
          |> json(%{error: "Scenario is disabled"})
      end
    end
  end

  defp find_scenario_by_token(token, conn) do
    import Ash.Query

    query = filter(Scenario, webhook_token == ^token)
    system = ReactiveProxy.SystemActor.new()

    found =
      conn
      |> caller_tenant_ids()
      |> Enum.find_value(fn tenant_id ->
        case Ash.read_one(query, actor: system, tenant: tenant_id) do
          {:ok, nil} ->
            nil

          {:ok, scenario} ->
            scenario

          {:error, error} ->
            Logger.error(
              "[WebhookController] Database error finding scenario by token in tenant " <>
                "#{tenant_id}: #{inspect(error)}"
            )

            nil
        end
      end)

    case found do
      nil ->
        {:error, :not_found}

      scenario ->
        cond do
          not scenario.enabled -> {:error, :scenario_disabled}
          not scenario.webhook_enabled -> {:error, :webhook_disabled}
          true -> {:ok, scenario}
        end
    end
  end

  # The tenants a token may resolve in — same rule as
  # `AshJsonApiRouter.validate_tenant_access/2`: a tenant-bound API key is
  # confined to its tenant whatever the user could otherwise do; a personal
  # key / session user gets its enabled memberships; a super admin gets every
  # tenant only under the licensed bypass.
  defp caller_tenant_ids(conn) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil ->
        []

      actor ->
        case Map.get(actor.__metadata__ || %{}, :api_key) do
          %{tenant_id: key_tenant_id} when is_binary(key_tenant_id) -> [key_tenant_id]
          _ -> user_tenant_ids(actor)
        end
    end
  end

  defp user_tenant_ids(%{is_super_admin: true} = actor) do
    if ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass) do
      all_tenant_ids()
    else
      membership_tenant_ids(actor)
    end
  end

  defp user_tenant_ids(actor), do: membership_tenant_ids(actor)

  defp membership_tenant_ids(actor) do
    import Ash.Query

    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> filter(user_id == ^actor.id and disabled == false)
      |> select([:tenant_id])

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, memberships} ->
        Enum.map(memberships, & &1.tenant_id)

      {:error, error} ->
        Logger.error(
          "[WebhookController] could not load memberships of #{actor.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp all_tenant_ids do
    import Ash.Query

    query = select(ReactiveProxy.Accounts.Tenant, [:id])

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenants} ->
        Enum.map(tenants, & &1.id)

      {:error, error} ->
        Logger.error("[WebhookController] could not list tenants: #{inspect(error)}")
        []
    end
  end
end
