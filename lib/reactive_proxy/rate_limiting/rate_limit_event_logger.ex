defmodule ReactiveProxy.RateLimiting.RateLimitEventLogger do
  @moduledoc """
  Handles logging of rate limit events to the database.

  All logging is async to avoid blocking the proxy, but NOT fire-and-forget:
  each writer retries with backoff before giving up, and giving up is loud
  (L1.6, docs/WS_RECORDER_DROP_RETHINK.md) — rate-limit events explain
  recording gaps, so losing one silently would hide a gap's cause.
  """

  require Logger

  alias ReactiveProxy.RateLimiting.RateLimitEvent

  @writer_backoffs_ms [50, 150, 400, 1000]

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
    log_event_async("limit_exceeded", %{
      tenant_id: tenant_id,
      traffic_type: to_string(traffic_type),
      event_type: "limit_exceeded",
      window_type: to_string(window_type),
      counter_value: counter_value,
      threshold_value: threshold_value,
      occurred_at: DateTime.utc_now()
    })
  end

  @doc """
  Log that recording auto-resumed after rate limits dropped below threshold.
  """
  @spec log_auto_resumed(Ecto.UUID.t(), atom()) :: :ok
  def log_auto_resumed(tenant_id, traffic_type) do
    log_event_async("auto_resumed", %{
      tenant_id: tenant_id,
      traffic_type: to_string(traffic_type),
      event_type: "auto_resumed",
      occurred_at: DateTime.utc_now()
    })
  end

  @doc """
  Log manual override action by admin.
  """
  @spec log_manual_override(Ecto.UUID.t(), atom(), atom(), Ecto.UUID.t() | nil) :: :ok
  def log_manual_override(tenant_id, traffic_type, mode, admin_id \\ nil) do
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

    log_event_async(event_type, attrs)
  end

  # ── retried async writer ──────────────────────────────────────────────────

  defp log_event_async(event_type, attrs) do
    Task.start(fn -> create_with_retry(event_type, attrs, @writer_backoffs_ms) end)
    :ok
  end

  defp create_with_retry(event_type, attrs, backoffs) do
    # RateLimitEvent is attribute-multitenant — Ash requires the tenant
    # context alongside the actor (every attrs map carries :tenant_id).
    case RateLimitEvent.create(attrs,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: attrs.tenant_id
         ) do
      {:ok, _event} ->
        :ok

      {:error, error} ->
        retry_or_give_up(event_type, attrs, backoffs, error)
    end
  rescue
    error -> retry_or_give_up(event_type, attrs, backoffs, error)
  end

  defp retry_or_give_up(event_type, attrs, [delay | rest], _error) do
    Process.sleep(delay)
    create_with_retry(event_type, attrs, rest)
  end

  defp retry_or_give_up(event_type, _attrs, [], error) do
    Logger.error(
      "[RateLimitEventLogger] Failed to log #{event_type} event after retries — " <>
        "event lost: #{inspect(error)}"
    )
  end
end
