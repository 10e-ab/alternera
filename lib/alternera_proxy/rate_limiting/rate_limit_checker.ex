defmodule AlterneraProxy.RateLimiting.RateLimitChecker do
  @moduledoc """
  Public API for rate limit checking.

  This module provides the interface for checking if requests should be recorded
  or switched to passthrough mode based on rate limits.
  """

  alias AlterneraProxy.RateLimiting.RateLimitManager
  alias AlterneraProxy.Settings

  @threshold_fields %{
    {:http, :second} => :rate_limit_http_per_second,
    {:http, :minute} => :rate_limit_http_per_minute,
    {:http, :hour} => :rate_limit_http_per_hour,
    {:http, :day} => :rate_limit_http_per_day,
    {:http, :week} => :rate_limit_http_per_week,
    {:http, :month} => :rate_limit_http_per_month,
    {:websocket, :second} => :rate_limit_websocket_per_second,
    {:websocket, :minute} => :rate_limit_websocket_per_minute,
    {:websocket, :hour} => :rate_limit_websocket_per_hour,
    {:websocket, :day} => :rate_limit_websocket_per_day,
    {:websocket, :week} => :rate_limit_websocket_per_week,
    {:websocket, :month} => :rate_limit_websocket_per_month
  }

  @doc """
  Returns true if recording for `mode` (`:http` | `:websocket`) is currently
  under an admin's MANUAL pause for this tenant.

  Distinct from threshold rate limiting: a manual pause must skip recording even
  when the tenant has rate limiting disabled, but `check_http_limit/1` /
  `check_websocket_limit/1` short-circuit to `{:ok, :record}` for such tenants
  without ever consulting the mode table. Call sites that must honor the manual
  override check this FIRST (see `Streaming.Recording` and `WebSocketRecorder`).
  """
  @spec manually_paused?(String.t() | nil, :http | :websocket) :: boolean()
  def manually_paused?(tenant_id, mode) when mode in [:http, :websocket] do
    RateLimitManager.get_mode_with_reason(tenant_id, mode) ==
      {:passthrough, RateLimitManager.manual_override_reason()}
  end

  @doc """
  Non-incrementing sibling of `check_http_limit/1`: would an HTTP exchange be
  recorded for this tenant right now?

  Exists for call sites that fire BEFORE the exchange is complete — the
  streaming path's pending-row broadcast (`Streaming.Recording.emit_pending/2`)
  — and must not consume a slot of the tenant's budget. `check_http_limit/1`
  still owns the increment when the finished exchange is recorded.

  Unlike `check_http_limit/1` this also honors a manual pause for tenants that
  have rate limiting disabled, so callers don't need the separate
  `manually_paused?/2` guard.
  """
  @spec http_recording_admitted?(String.t() | nil) :: boolean()
  def http_recording_admitted?(tenant_id) do
    cond do
      manually_paused?(tenant_id, :http) -> false
      not rate_limiting_enabled?(tenant_id) -> true
      true -> not at_limit?(tenant_id, :http)
    end
  end

  @doc """
  Check if an HTTP exchange should be recorded for a given tenant.

  Returns:
  - `{:ok, :record}` if recording is allowed
  - `{:error, :rate_limited, reason}` if rate limit exceeded
  """
  @spec check_http_limit(Ecto.UUID.t()) ::
          {:ok, :record} | {:error, :rate_limited, String.t()}
  def check_http_limit(tenant_id) do
    # Check if rate limiting is enabled for tenant
    if rate_limiting_enabled?(tenant_id) do
      manual_override_reason = RateLimitManager.manual_override_reason()

      # Check current mode and reason
      case RateLimitManager.get_mode_with_reason(tenant_id, :http) do
        {:recording, _reason} ->
          # Check if any window is already at limit before incrementing
          if at_limit?(tenant_id, :http) do
            # Already at limit, switch to passthrough
            reason = get_passthrough_reason(tenant_id, :http)
            {:error, :rate_limited, reason}
          else
            # Increment counters for all configured windows
            increment_all_windows(tenant_id, :http)
            {:ok, :record}
          end

        {:passthrough, ^manual_override_reason} ->
          # Manual pause - never auto-resume, respect the admin's decision
          {:error, :rate_limited, "manual_pause"}

        {:passthrough, _reason} ->
          # Rate-limited passthrough - check if windows have reset
          if at_limit?(tenant_id, :http) do
            # Still at limit
            reason = get_passthrough_reason(tenant_id, :http)
            {:error, :rate_limited, reason}
          else
            # Windows have reset, auto-resume to recording
            RateLimitManager.manual_override(tenant_id, :http, :recording)
            # Increment counters for all configured windows
            increment_all_windows(tenant_id, :http)
            {:ok, :record}
          end
      end
    else
      {:ok, :record}
    end
  end

  @doc """
  Check if a WebSocket message should be recorded for a given tenant.

  Returns:
  - `{:ok, :record}` if recording is allowed
  - `{:error, :rate_limited, reason}` if rate limit exceeded
  """
  @spec check_websocket_limit(Ecto.UUID.t()) ::
          {:ok, :record} | {:error, :rate_limited, String.t()}
  def check_websocket_limit(tenant_id) do
    if rate_limiting_enabled?(tenant_id) do
      manual_override_reason = RateLimitManager.manual_override_reason()

      case RateLimitManager.get_mode_with_reason(tenant_id, :websocket) do
        {:recording, _reason} ->
          # Check if any window is already at limit before incrementing
          if at_limit?(tenant_id, :websocket) do
            # Already at limit, switch to passthrough
            reason = get_passthrough_reason(tenant_id, :websocket)
            {:error, :rate_limited, reason}
          else
            # Increment counters for all configured windows
            increment_all_windows(tenant_id, :websocket)
            {:ok, :record}
          end

        {:passthrough, ^manual_override_reason} ->
          # Manual pause - never auto-resume, respect the admin's decision
          {:error, :rate_limited, "manual_pause"}

        {:passthrough, _reason} ->
          # Rate-limited passthrough - check if windows have reset
          if at_limit?(tenant_id, :websocket) do
            # Still at limit
            reason = get_passthrough_reason(tenant_id, :websocket)
            {:error, :rate_limited, reason}
          else
            # Windows have reset, auto-resume to recording
            RateLimitManager.manual_override(tenant_id, :websocket, :recording)
            # Increment counters for all configured windows
            increment_all_windows(tenant_id, :websocket)
            {:ok, :record}
          end
      end
    else
      {:ok, :record}
    end
  end

  @doc """
  Get current statistics for all configured rate limit windows.

  Returns a map with counter values for each window:
  ```
  %{
    second: %{count: 45, threshold: 100},
    minute: %{count: 680, threshold: 1000},
    ...
  }
  ```

  Returns empty map if rate limiting is disabled.
  """
  @spec get_current_stats(Ecto.UUID.t(), :http | :websocket) :: map()
  def get_current_stats(tenant_id, traffic_type) do
    if rate_limiting_enabled?(tenant_id) do
      windows = [:second, :minute, :hour, :day, :week, :month]

      windows
      |> Enum.map(fn window ->
        count = RateLimitManager.get_counter(tenant_id, traffic_type, window)
        threshold = get_threshold(tenant_id, traffic_type, window)

        if threshold do
          {window, %{count: count, threshold: threshold}}
        else
          nil
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Map.new()
    else
      %{}
    end
  end

  @doc """
  Manual resume recording (admin override).
  """
  @spec manual_resume(Ecto.UUID.t(), :http | :websocket, Ecto.UUID.t() | nil) :: :ok
  def manual_resume(tenant_id, traffic_type, _admin_id \\ nil) do
    RateLimitManager.manual_override(tenant_id, traffic_type, :recording)
  end

  @doc """
  Manual pause recording (admin override).
  """
  @spec manual_pause(Ecto.UUID.t(), :http | :websocket, Ecto.UUID.t() | nil) :: :ok
  def manual_pause(tenant_id, traffic_type, _admin_id \\ nil) do
    RateLimitManager.manual_override(tenant_id, traffic_type, :passthrough)
  end

  # Private Helpers

  defp rate_limiting_enabled?(tenant_id) do
    # Will use Settings.get_rate_limit_enabled/1 in T021
    # For now, check if manager process is alive
    case Process.whereis(RateLimitManager) do
      nil -> false
      _pid -> check_tenant_rate_limit_enabled(tenant_id)
    end
  end

  defp check_tenant_rate_limit_enabled(tenant_id) do
    # Settings.get_rate_limit_enabled returns a boolean directly, not a tuple
    Settings.get_rate_limit_enabled(tenant_id)
  rescue
    _ -> false
  end

  defp increment_all_windows(tenant_id, traffic_type) do
    windows = [:second, :minute, :hour, :day, :week, :month]

    Enum.each(windows, fn window ->
      # Only increment if this window has a threshold configured
      if get_threshold(tenant_id, traffic_type, window) do
        RateLimitManager.increment_counter(tenant_id, traffic_type, window)
      end
    end)
  end

  defp get_passthrough_reason(tenant_id, traffic_type) do
    # Find which window(s) are exceeded
    windows = [:second, :minute, :hour, :day, :week, :month]

    exceeded =
      windows
      |> Enum.map(fn window ->
        count = RateLimitManager.get_counter(tenant_id, traffic_type, window)
        threshold = get_threshold(tenant_id, traffic_type, window)

        if threshold && count >= threshold do
          "#{threshold}/#{window}"
        else
          nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    case exceeded do
      [] -> "rate_limited"
      [first | _] -> "#{first} exceeded"
    end
  end

  defp at_limit?(tenant_id, traffic_type) do
    # Check if any configured window is already at or above its threshold
    windows = [:second, :minute, :hour, :day, :week, :month]

    Enum.any?(windows, fn window ->
      count = RateLimitManager.get_counter(tenant_id, traffic_type, window)
      threshold = get_threshold(tenant_id, traffic_type, window)

      threshold && count >= threshold
    end)
  end

  defp get_threshold(tenant_id, traffic_type, window) do
    field = Map.get(@threshold_fields, {traffic_type, window})

    case Settings.get_tenant_setting(tenant_id, field) do
      {:ok, value} when is_integer(value) -> value
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
