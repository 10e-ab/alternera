defmodule ReactiveProxy.RateLimiting.RateLimitEventLogger do
  @moduledoc """
  Handles logging of rate limit events to the database.

  All logging is async (fire-and-forget) to avoid blocking the proxy.
  """

  require Logger

  alias ReactiveProxy.RateLimiting.RateLimitEvent

  @doc """
  Log that a rate limit was exceeded and passthrough mode activated.
  """
  @spec log_limit_exceeded(
          Ecto.UUID.t(),
          atom(),
          atom(),
          non_neg_integer(),
          pos_integer()
        ) :: :ok
  def log_limit_exceeded(tenant_id, traffic_type, window_type, counter_value, threshold_value) do
    Task.start(fn ->
      case RateLimitEvent.create(
             %{
               tenant_id: tenant_id,
               traffic_type: to_string(traffic_type),
               event_type: "limit_exceeded",
               window_type: to_string(window_type),
               counter_value: counter_value,
               threshold_value: threshold_value,
               occurred_at: DateTime.utc_now()
             },
             actor: ReactiveProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, _event} ->
          :ok

        {:error, error} ->
          Logger.error(
            "[RateLimitEventLogger] Failed to log limit_exceeded event: #{inspect(error)}"
          )
      end
    end)

    :ok
  end

  @doc """
  Log that recording auto-resumed after rate limits dropped below threshold.
  """
  @spec log_auto_resumed(Ecto.UUID.t(), atom()) :: :ok
  def log_auto_resumed(tenant_id, traffic_type) do
    Task.start(fn ->
      case RateLimitEvent.create(
             %{
               tenant_id: tenant_id,
               traffic_type: to_string(traffic_type),
               event_type: "auto_resumed",
               occurred_at: DateTime.utc_now()
             },
             actor: ReactiveProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, _event} ->
          :ok

        {:error, error} ->
          Logger.error(
            "[RateLimitEventLogger] Failed to log auto_resumed event: #{inspect(error)}"
          )
      end
    end)

    :ok
  end

  @doc """
  Log manual override action by admin.
  """
  @spec log_manual_override(Ecto.UUID.t(), atom(), atom(), Ecto.UUID.t() | nil) :: :ok
  def log_manual_override(tenant_id, traffic_type, mode, admin_id \\ nil) do
    Task.start(fn ->
      event_type =
        case mode do
          :recording -> "manual_override"
          :passthrough -> "manual_passthrough"
          _ -> "manual_override"
        end

      attrs = %{
        tenant_id: tenant_id,
        traffic_type: to_string(traffic_type),
        event_type: event_type,
        occurred_at: DateTime.utc_now()
      }

      attrs = if admin_id, do: Map.put(attrs, :admin_id, admin_id), else: attrs

      case RateLimitEvent.create(attrs,
             actor: ReactiveProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, _event} ->
          :ok

        {:error, error} ->
          Logger.error(
            "[RateLimitEventLogger] Failed to log manual_override event: #{inspect(error)}"
          )
      end
    end)

    :ok
  end
end
