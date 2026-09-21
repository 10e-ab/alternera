defmodule ReactiveProxy.RateLimiting.RateLimitEventLogger do
  @moduledoc """
  Handles logging of rate limit events to the database.

  All logging is async to avoid blocking the proxy, but NOT fire-and-forget:
  each writer retries with backoff before giving up, and giving up is loud
  (L1.6, docs/WS_RECORDER_DROP_RETHINK.md) — rate-limit events explain
  recording gaps, so losing one silently would hide a gap's cause.
  """

  alias ReactiveProxy.Proxy.RecordingRetry
  alias ReactiveProxy.Proxy.RecordingTasks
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
    RecordingTasks.start(fn -> create_with_retry(event_type, attrs) end)
    :ok
  end

  # Runs inside the Task above, so the ladder blocks nothing. It is
  # RecordingRetry's shared one: same bound, same classification, and the same
  # `config :reactive_proxy, :recording_retry, direct_backoffs_ms:` lever as
  # every other direct writer.
  #
  # Classification is what this writer previously lacked entirely: it retried
  # ANY failure four times, so an event the database will never accept — a
  # validation error, a bad tenant_id — cost four attempts and ~1.6s of sleeps
  # before being logged. Poison now returns on the first attempt.
  defp create_with_retry(event_type, attrs) do
    create = fn ->
      # RateLimitEvent is attribute-multitenant — Ash requires the tenant
      # context alongside the actor (every attrs map carries :tenant_id).
      RateLimitEvent.create(attrs,
        actor: ReactiveProxy.SystemActor.new(),
        tenant: attrs.tenant_id
      )
    end

    case RecordingRetry.run_with_retry(create) do
      {:ok, _event} ->
        :ok

      {:error, class, error} ->
        RecordingRetry.log_lost_row(
          "[RateLimitEventLogger]",
          "#{event_type} event",
          class,
          error
        )
    end
  end
end
