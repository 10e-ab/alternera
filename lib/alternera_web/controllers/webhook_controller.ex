defmodule AlterneraWeb.WebhookController do
  @moduledoc """
  Handles webhook triggers for scenarios.

  `POST /api/webhooks/scenarios/:token` starts a scenario. The route runs
  through the `:api` pipeline, so the caller is an authenticated API key (or
  session user); the token — 32 random bytes minted by the `Scenario`
  resource — then names the scenario. Four guards:

    * the token resolves its scenario's tenant, and the caller must be allowed
      to act in THAT tenant — `AlterneraWeb.TenantAccess`, the same rule
      the JSON:API router enforces (a tenant-bound key: its own tenant only;
      a personal key / session user: an enabled membership; a super admin:
      every tenant, under the licensed bypass). Any other caller gets the
      same `404` an unknown token gets, so a token cannot be probed across
      tenants. `Scenario` is attribute-multitenant, which is why the tenant
      has to be resolved first at all — the old tenant-less `Ash.read_one`
      failed with `TenantRequired` on every call and was logged as
      "not found";
    * a **disabled** tenant runs no scenario, whoever calls: `403`. That used
      to follow from Disable Tenant disabling the tenant's API keys; the
      cascade is gone, so the webhook asks `TenantAccess.tenant_enabled/2`
      like the other API surfaces. It is asked only after the caller has
      passed `allows?/2`, so the answer tells nobody outside the tenant
      that the token exists;
    * token guessing is rate limited per client IP through
      `Alternera.Proxy.AuthRateLimiter` — an unknown or foreign token
      counts as a failed authentication, and a blocked IP is answered `429`
      before any lookup;
    * the scenario's tenant comes from the SCENARIO row, never from the
      caller.

  The response carries the id(s) of the `ScenarioExecution` row(s) the run
  will create (one per environment the scenario runs for), minted here and
  handed to the executor, so a caller can poll them.
  """

  use AlterneraWeb, :controller

  require Logger

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.TenantFeatures
  alias Alternera.Testing.{Scenario, ScenarioExecutor}
  alias AlterneraWeb.TenantAccess

  @doc """
  Triggers a scenario execution via webhook token.

  Returns:
  - 202 Accepted with `execution_id` (first environment) and `execution_ids`
    (every environment, in run order) on success
  - 403 Forbidden if webhook is disabled, or the scenario's tenant is
    disabled or cannot be read
  - 404 Not Found if token is invalid, scenario not found, or the caller
    does not belong to the scenario's tenant
  - 404 Not Found, saying so, while the tenant has Tests turned off
    (`Alternera.TenantFeatures`)
  - 409 Conflict if scenario is disabled
  - 429 Too Many Requests when the client IP has exhausted its unknown-token
    attempts
  - 404 Not Found, before any lookup, while `Features.scenarios_enabled?/0`
    is off (Scenarios is unfinished and hidden everywhere else too)
  """
  def trigger_scenario(conn, %{"token" => token}) do
    if Alternera.Features.scenarios_enabled?() do
      do_trigger_scenario(conn, token)
    else
      Logger.warning("[WebhookController] Refused webhook trigger: scenarios feature is disabled")

      conn
      |> put_status(:not_found)
      |> json(%{error: "Not found"})
    end
  end

  defp do_trigger_scenario(conn, token) do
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
          # Bound once and used for both the id map and the ordered response
          # list, so the ids handed to the caller cannot disagree with the ids
          # the executor runs with.
          environment_ids = ScenarioExecutor.environment_ids(scenario)

          execution_ids =
            Map.new(environment_ids, fn environment_id ->
              {environment_id, Ash.UUID.generate()}
            end)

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

          ordered_ids = Enum.map(environment_ids, &Map.fetch!(execution_ids, &1))

          conn
          |> put_status(:accepted)
          |> json(%{
            status: "accepted",
            scenario_id: scenario.id,
            execution_id: List.first(ordered_ids),
            execution_ids: ordered_ids,
            message: "Scenario execution started"
          })

        {:error, reason} ->
          refuse(conn, reason, client_ip)
      end
    end
  end

  defp refuse(conn, :not_found, client_ip) do
    # An unknown (or foreign-tenant) token is a failed authentication
    # attempt against this IP; enough of them block it
    # (AuthRateLimiter's threshold).
    AuthRateLimiter.record_failure(client_ip)

    conn
    |> put_status(:not_found)
    |> json(%{error: "Scenario not found"})
  end

  defp refuse(conn, :webhook_disabled, _client_ip) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "Webhook disabled for this scenario"})
  end

  defp refuse(conn, :tenant_disabled, _client_ip) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "This tenant is disabled"})
  end

  defp refuse(conn, :tenant_unreadable, _client_ip) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "Tenant could not be verified"})
  end

  defp refuse(conn, :turned_off, _client_ip) do
    Logger.warning("[WebhookController] webhook trigger refused: the tenant turned Tests off")

    conn
    |> put_status(:not_found)
    |> json(%{error: "Tests is turned off for this tenant"})
  end

  defp refuse(conn, :scenario_disabled, _client_ip) do
    conn
    |> put_status(:conflict)
    |> json(%{error: "Scenario is disabled"})
  end

  # The token names the scenario, and the scenario row names its tenant — so
  # the tenant is resolved from the token in ONE query and the caller is then
  # checked against that single tenant, rather than probing the token in every
  # tenant the caller might be allowed to use. That loop cost one sequential
  # query per candidate tenant, and for a super admin under the licensed
  # bypass that was every tenant in the installation before answering 404 —
  # paid by exactly the unknown-token probes `AuthRateLimiter` exists to
  # bound.
  defp find_scenario_by_token(token, conn) do
    with {:ok, tenant_id} <- scenario_tenant_id(token),
         {:ok, actor} <- caller(conn),
         :ok <- TenantAccess.allows?(actor, tenant_id),
         :ok <- TenantAccess.tenant_enabled(tenant_id, webhook_request(token)),
         {:ok, scenario} <- read_scenario(token, tenant_id) do
      cond do
        # Scenarios are part of the tenant's Tests.
        TenantFeatures.off?(tenant_id, :tests) -> {:error, :turned_off}
        not scenario.enabled -> {:error, :scenario_disabled}
        not scenario.webhook_enabled -> {:error, :webhook_disabled}
        true -> {:ok, scenario}
      end
    else
      # A caller who may not act in the scenario's tenant gets the same 404 an
      # unknown token gets, so a token cannot be probed across tenants.
      {:error, :forbidden} -> {:error, :not_found}
      # The row that named the tenant was read a moment ago; a tenant that is
      # gone now was deleted in between, and its scenario with it.
      {:error, :tenant_not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # For TenantAccess's log line. The request path carries the whole token,
  # which is the scenario's secret, so it is shortened like the log above.
  defp webhook_request(token),
    do: "webhook trigger for token #{String.slice(token, 0, 8)}..."

  defp caller(conn) do
    case Ash.PlugHelpers.get_actor(conn) do
      nil -> {:error, :not_found}
      actor -> {:ok, actor}
    end
  end

  # `Scenario` is attribute-multitenant, so an Ash read needs the tenant up
  # front — and the token is the only thing that names it. This one lookup is
  # therefore deliberately outside Ash: it reads a tenant id and nothing else,
  # and everything the caller actually receives comes from the tenant-scoped
  # read below, under the resource's policies.
  defp scenario_tenant_id(token) do
    query =
      from(s in "scenarios",
        where: s.webhook_token == ^token,
        select: type(s.tenant_id, Ecto.UUID),
        limit: 1
      )

    case Alternera.Repo.one(query) do
      nil -> {:error, :not_found}
      tenant_id -> {:ok, tenant_id}
    end
  rescue
    error ->
      Logger.error(
        "[WebhookController] could not resolve tenant for webhook token: #{inspect(error)}"
      )

      {:error, :not_found}
  end

  defp read_scenario(token, tenant_id) do
    query = Ash.Query.filter(Scenario, webhook_token == ^token)

    case Ash.read_one(query, actor: Alternera.SystemActor.new(), tenant: tenant_id) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, scenario} ->
        {:ok, scenario}

      {:error, error} ->
        Logger.error(
          "[WebhookController] Database error finding scenario by token in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, :not_found}
    end
  end
end
