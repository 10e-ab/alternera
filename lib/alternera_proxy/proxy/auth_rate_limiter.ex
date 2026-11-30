defmodule AlterneraProxy.Proxy.AuthRateLimiter do
  @moduledoc """
  Rate limiter for failed authentication attempts.

  Tracks failed authentication attempts per IP address and blocks IPs that
  exceed the configured threshold. This provides protection against brute-force
  authentication attacks before they can cause significant load.

  ## Configuration

  The following settings are read from `proxy_defaults` in config:
  - `failed_auth_max_attempts`: Number of failures before blocking (default: 10)
  - `failed_auth_block_duration_ms`: How long to block an IP (default: 60000ms = 1 minute)

  ## Usage

  Before authentication:
      if AuthRateLimiter.blocked?(client_ip) do
        send_429_response()
      else
        case authenticate(...) do
          {:ok, ...} -> ...
          {:error, ...} ->
            AuthRateLimiter.record_failure(client_ip)
            send_407_response()
        end
      end
  """

  use GenServer
  require Logger

  alias AlterneraProxy.Settings.Defaults

  # ETS table for tracking failed attempts per IP
  # Key: ip_key (string), Value: {failure_count, first_failure_time, blocked_until}
  @failed_auth_table :auth_rate_limiter_failures

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Check if an IP is currently blocked due to too many failed auth attempts.
  """
  @spec blocked?(tuple() | binary()) :: boolean()
  def blocked?(client_ip) do
    ip_key = normalize_ip(client_ip)
    now = System.monotonic_time(:millisecond)

    case lookup_ip(ip_key) do
      nil ->
        false

      {_count, _first_failure, blocked_until} when is_integer(blocked_until) ->
        # Check if still blocked
        now < blocked_until

      _ ->
        false
    end
  end

  @doc """
  How much longer an IP stays blocked, in milliseconds; 0 when it is not
  blocked. For the `Retry-After` of the 429 a blocked address gets.
  """
  @spec blocked_for_ms(tuple() | binary()) :: non_neg_integer()
  def blocked_for_ms(client_ip) do
    now = System.monotonic_time(:millisecond)

    case lookup_ip(normalize_ip(client_ip)) do
      {_count, _first_failure, blocked_until} when is_integer(blocked_until) ->
        max(blocked_until - now, 0)

      _ ->
        0
    end
  end

  @doc """
  Records the refusal of `client_ip` for `reason` as `record_failure/1`
  does, unless the proxy could not check the credential
  (`:authentication_unavailable`: a lookup the database did not answer).
  That is not the caller's failure, as `Proxy.ReverseSignIn` does not count
  it at the reverse door, and counting it would block a client for an
  outage of the proxy's own.
  """
  @spec record_failure(tuple() | binary(), term()) :: :ok | {:blocked, non_neg_integer()}
  def record_failure(_client_ip, :authentication_unavailable), do: :ok
  def record_failure(client_ip, _reason), do: record_failure(client_ip)

  @doc """
  Record a failed authentication attempt for an IP.
  Returns :ok, or {:blocked, remaining_ms} if the IP is now blocked.
  """
  @spec record_failure(tuple() | binary()) :: :ok | {:blocked, non_neg_integer()}
  def record_failure(client_ip) do
    ip_key = normalize_ip(client_ip)
    now = System.monotonic_time(:millisecond)

    max_attempts =
      :persistent_term.get({__MODULE__, :max_attempts}, Defaults.failed_auth_max_attempts())

    block_duration =
      :persistent_term.get(
        {__MODULE__, :block_duration_ms},
        Defaults.failed_auth_block_duration_ms()
      )

    # Only proceed if table exists (GenServer must be running)
    if table_exists?() do
      case lookup_ip(ip_key) do
        nil ->
          # First failure for this IP. `insert_new`, so two first failures
          # arriving together count as two.
          if :ets.insert_new(@failed_auth_table, {ip_key, 1, now, nil}),
            do: :ok,
            else: record_failure(client_ip)

        {_count, _first_failure, blocked_until}
        when is_integer(blocked_until) and now < blocked_until ->
          # Already blocked, nothing to do
          {:blocked, blocked_until - now}

        {_count, _first_failure, blocked_until} when is_integer(blocked_until) ->
          # A previous block has expired (the guard above didn't match). Start
          # a fresh window instead of carrying the old count forward — otherwise
          # a single new failure would instantly re-block the IP forever.
          :ets.insert(@failed_auth_table, {ip_key, 1, now, nil})
          :ok

        # Counted with `update_counter`, not a read and a write: failures that
        # arrive together from one address (a burst over many connections)
        # each read the same count and wrote the same count plus one, so far
        # more than the threshold were verified before a block was written.
        _counting ->
          new_count =
            :ets.update_counter(@failed_auth_table, ip_key, {2, 1}, {ip_key, 0, now, nil})

          if new_count >= max_attempts do
            # Block the IP
            :ets.update_element(@failed_auth_table, ip_key, {4, now + block_duration})

            Logger.warning(
              "[AuthRateLimiter] IP #{ip_key} blocked for #{block_duration}ms after #{new_count} failed auth attempts"
            )

            emit_block_telemetry(ip_key, new_count, block_duration)
            {:blocked, block_duration}
          else
            :ok
          end
      end
    else
      # Table doesn't exist, rate limiting not available
      :ok
    end
  end

  @doc """
  Clear all rate limiting data for an IP. Use for testing or manual unblocking.
  """
  @spec clear(tuple() | binary()) :: :ok
  def clear(client_ip) do
    ip_key = normalize_ip(client_ip)

    if table_exists?() do
      :ets.delete(@failed_auth_table, ip_key)
    end

    :ok
  end

  @doc """
  Clear all failed-auth rate-limit state for every IP. Used by the
  system-test bootstrap to make per-IP block state independent across
  test files — without this, a test file that intentionally provokes
  failed-auth attempts (to exercise 407 paths) can leave a 429 block on
  its source IP that bleeds into the next file's setup.
  """
  @spec clear_all() :: :ok
  def clear_all do
    if table_exists?() do
      :ets.delete_all_objects(@failed_auth_table)
    end

    :ok
  end

  @doc """
  Get the current failure count for an IP.
  """
  @spec get_failure_count(tuple() | binary()) :: non_neg_integer()
  def get_failure_count(client_ip) do
    ip_key = normalize_ip(client_ip)

    case lookup_ip(ip_key) do
      nil -> 0
      {count, _, _} -> count
    end
  end

  @doc """
  Get stats about rate limiting.
  """
  @spec stats() :: map()
  def stats do
    if table_exists?() do
      now = System.monotonic_time(:millisecond)
      all_entries = :ets.tab2list(@failed_auth_table)

      blocked_count =
        Enum.count(all_entries, fn {_ip, _count, _first, blocked_until} ->
          is_integer(blocked_until) and now < blocked_until
        end)

      %{
        total_tracked_ips: length(all_entries),
        currently_blocked: blocked_count,
        max_attempts:
          :persistent_term.get({__MODULE__, :max_attempts}, Defaults.failed_auth_max_attempts()),
        block_duration_ms:
          :persistent_term.get(
            {__MODULE__, :block_duration_ms},
            Defaults.failed_auth_block_duration_ms()
          )
      }
    else
      %{total_tracked_ips: 0, currently_blocked: 0}
    end
  end

  # Server Implementation

  @impl true
  def init(_opts) do
    # Create ETS table for tracking failed attempts
    :ets.new(@failed_auth_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Schedule periodic cleanup
    schedule_cleanup()

    max_attempts = Defaults.failed_auth_max_attempts()
    block_duration = Defaults.failed_auth_block_duration_ms()

    # Cache in persistent_term for zero-cost reads from record_failure/1
    # (called directly from connection handlers, not via GenServer)
    :persistent_term.put({__MODULE__, :max_attempts}, max_attempts)
    :persistent_term.put({__MODULE__, :block_duration_ms}, block_duration)

    Logger.info(
      "[AuthRateLimiter] Started with max_attempts=#{max_attempts}, block_duration=#{block_duration}ms"
    )

    {:ok, %{}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_expired_entries()
    schedule_cleanup()
    {:noreply, state}
  end

  # Private functions

  defp normalize_ip(ip) when is_tuple(ip) do
    ip |> Tuple.to_list() |> Enum.join(".")
  end

  defp normalize_ip(ip) when is_binary(ip), do: ip

  defp table_exists? do
    :ets.whereis(@failed_auth_table) != :undefined
  rescue
    _ -> false
  end

  defp lookup_ip(ip_key) do
    if table_exists?() do
      case :ets.lookup(@failed_auth_table, ip_key) do
        [{^ip_key, count, first_failure, blocked_until}] -> {count, first_failure, blocked_until}
        [] -> nil
      end
    else
      nil
    end
  rescue
    ArgumentError -> nil
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, Defaults.failed_auth_cleanup_interval_ms())
  end

  defp cleanup_expired_entries do
    if table_exists?() do
      now = System.monotonic_time(:millisecond)
      block_duration = Defaults.failed_auth_block_duration_ms()
      # Clean up entries that are expired (blocked_until has passed or never blocked but old)
      max_age = block_duration * 2

      entries = :ets.tab2list(@failed_auth_table)

      Enum.each(entries, fn {ip_key, _count, first_failure, blocked_until} ->
        should_delete =
          cond do
            # Blocked entry whose block has expired
            is_integer(blocked_until) and now > blocked_until + max_age ->
              true

            # Entry that was never blocked but is old
            is_nil(blocked_until) and now - first_failure > max_age ->
              true

            true ->
              false
          end

        if should_delete do
          :ets.delete(@failed_auth_table, ip_key)
        end
      end)
    end
  end

  defp emit_block_telemetry(ip_key, count, duration) do
    :telemetry.execute(
      [:alternera_proxy, :auth_rate_limiter, :ip_blocked],
      %{count: 1, failures: count, block_duration_ms: duration},
      %{ip: ip_key}
    )
  end
end
