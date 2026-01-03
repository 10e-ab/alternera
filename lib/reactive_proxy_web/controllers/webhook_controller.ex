defmodule ReactiveProxyWeb.WebhookController do
  @moduledoc """
  Handles webhook triggers for scenarios.

  Provides an endpoint to trigger scenario execution via HTTP POST with a unique token.
  """

  use ReactiveProxyWeb, :controller

  require Logger

  alias ReactiveProxy.Testing.{Scenario, ScenarioExecutor}

  @doc """
  Triggers a scenario execution via webhook token.

  Returns:
  - 202 Accepted with execution_id on success
  - 403 Forbidden if webhook is disabled
  - 404 Not Found if token is invalid or scenario not found
  - 409 Conflict if scenario is disabled
  """
  def trigger_scenario(conn, %{"token" => token}) do
    Logger.info(
      "[WebhookController] Received webhook trigger with token #{String.slice(token, 0, 8)}..."
    )

    case find_scenario_by_token(token) do
      {:ok, scenario} ->
        # Execute in background task
        execution_id = Ash.UUID.generate()

        Task.start(fn ->
          case ScenarioExecutor.execute(scenario, scenario.tenant_id, triggered_by: :webhook) do
            {:ok, execution} ->
              Logger.info(
                "[WebhookController] Webhook scenario #{scenario.id} completed: #{execution.execution_result}"
              )

            {:error, error} ->
              Logger.error(
                "[WebhookController] Webhook scenario #{scenario.id} failed: #{inspect(error)}"
              )
          end
        end)

        conn
        |> put_status(:accepted)
        |> json(%{
          status: "accepted",
          scenario_id: scenario.id,
          execution_id: execution_id,
          message: "Scenario execution started"
        })

      {:error, :not_found} ->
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

  defp find_scenario_by_token(token) do
    import Ash.Query

    query =
      Scenario
      |> filter(webhook_token == ^token)

    case Ash.read_one(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, scenario} ->
        cond do
          not scenario.enabled -> {:error, :scenario_disabled}
          not scenario.webhook_enabled -> {:error, :webhook_disabled}
          true -> {:ok, scenario}
        end

      {:error, error} ->
        Logger.error(
          "[WebhookController] Database error finding scenario by token: #{inspect(error)}"
        )

        {:error, :not_found}
    end
  end
end
