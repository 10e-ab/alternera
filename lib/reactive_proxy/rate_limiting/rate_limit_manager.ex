defmodule ReactiveProxy.RateLimiting.RateLimitManager do
  @moduledoc """
  GenServer that manages rate limit counters and recording mode state.

  Uses ETS for high-performance counter operations (<5ms latency).
  Handles:
  - Atomic counter increments
  - Window resets via timers
  - Mode state management (recording vs passthrough)
  - Counter persistence across restarts

  ## Test Isolation

  For async tests, each test can start its own isolated instance:

      setup do
        {:ok, _pid} = RateLimitManager.start_test_instance(self())
        :ok
      end
  """

  use GenServer
  require Logger

  import Ecto.Query
  alias ReactiveProxy.RateLimiting.RateLimitCounter
  alias ReactiveProxy.Repo

  # Default names
  @default_server __MODULE__
  @default_counter_table :rate_limit_counters
  @default_mode_table :rate_limit_modes

  # Process dictionary keys for test isolation
  @pdict_server_key :rate_limit_manager_server
  @pdict_counter_table_key :rate_limit_manager_counter_table
  @pdict_mode_table_key :rate_limit_manager_mode_table

  @manual_override_reason "manual_override"

  @doc "Returns the manual override reason string, for use by other modules."
  def manual_override_reason, do: @manual_override_reason

  # Valid values for safe atom conversion from database
  @valid_traffic_types %{
    "http" => :http,
    "websocket" => :websocket
  }

  @valid_window_types %{
    "second" => :second,
    "minute" => :minute,
    "hour" => :hour,
    "day" => :day,
    "week" => :week,
    "month" => :month
  }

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

  # Client API

  @doc """
  How this process reaches its manager: the registered name of the
  application-wide singleton, or — inside a test that called
  `start_test_instance/1` — the pid of that test's own instance. Either is a
  valid `GenServer` destination.
  """
  def server_name do
    Process.get(@pdict_server_key, @default_server)
  end

  @doc """
  Get the current counter table name (from process dictionary or default).
  """
  def counter_table_name do
    Process.get(@pdict_counter_table_key, @default_counter_table)
  end

  @doc """
  Get the current mode table name (from process dictionary or default).
  """
  def mode_table_name do
    Process.get(@pdict_mode_table_key, @default_mode_table)
  end

  @doc """
  Start an isolated RateLimitManager instance for a test process.
  Sets up process dictionary so all calls from this process use the isolated instance.
  """
  def start_test_instance(test_pid) when is_pid(test_pid) do
    # Nothing here is registered under a name: the pid and the two table
    # references ARE the identity. All three used to be atoms built from
    # `phash2({test_pid, monotonic_time})`, which minted three atoms per test
    # and, over a suite of thousands, collided often enough to fail a setup
    # with `{:error, {:already_started, _}}` against a still-live instance.
    #
    # The tables are created here rather than in `init/1` so the test process
    # can record the references before the server starts; they are owned by the
    # test process and die with it, as the instance does.
    counter_table = :ets.new(@default_counter_table, [:set, :public, read_concurrency: true])
    mode_table = :ets.new(@default_mode_table, [:set, :public, read_concurrency: true])

    Process.put(@pdict_counter_table_key, counter_table)
    Process.put(@pdict_mode_table_key, mode_table)

    # Skip the initial DB load for tests.
    opts = [
      counter_table: counter_table,
      mode_table: mode_table,
      skip_initial_load: true
    ]

    with {:ok, pid} <- GenServer.start_link(__MODULE__, opts) do
      Process.put(@pdict_server_key, pid)
      {:ok, pid}
    end
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default_server)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Increment counter for a tenant/traffic_type/window combination.
  Returns :ok immediately (fire-and-forget for performance).
  """
  @spec increment_counter(Ecto.UUID.t(), :http | :websocket, atom()) :: :ok
  def increment_counter(tenant_id, traffic_type, window) do
    GenServer.cast(server_name(), {:increment, tenant_id, traffic_type, window})
  end

  @doc """
  Get current counter value for a tenant/traffic_type/window.
  Returns 0 if counter doesn't exist or table not initialized.
  """
  @spec get_counter(Ecto.UUID.t(), :http | :websocket, atom()) :: non_neg_integer()
  def get_counter(tenant_id, traffic_type, window) do
    key = {tenant_id, traffic_type, window}
    table = counter_table_name()

    # Guard against ETS table not existing (e.g., in tests)
    if table_exists?(table) do
      case :ets.lookup(table, key) do
        [{^key, counter}] ->
          # Check if counter is still valid
          if RateLimitCounter.valid?(counter, DateTime.utc_now()) do
            counter.count
          else
            0
          end

        [] ->
          0
      end
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Get current recording mode for a tenant/traffic_type.
  Returns :recording or :passthrough (defaults to :recording if table not initialized).
  """
  @spec get_mode(Ecto.UUID.t(), :http | :websocket) :: :recording | :passthrough
  def get_mode(tenant_id, traffic_type) do
    key = {tenant_id, traffic_type}
    table = mode_table_name()

    # Guard against ETS table not existing (e.g., in tests)
    if table_exists?(table) do
      case :ets.lookup(table, key) do
        [{^key, mode, _reason}] -> mode
        [] -> :recording
      end
    else
      :recording
    end
  rescue
    ArgumentError -> :recording
  end

  @doc """
  Get current recording mode and reason for a tenant/traffic_type.
  Returns {mode, reason} or {:recording, nil} as default.
  """
  @spec get_mode_with_reason(Ecto.UUID.t(), :http | :websocket) ::
          {atom(), String.t() | nil}
  def get_mode_with_reason(tenant_id, traffic_type) do
    key = {tenant_id, traffic_type}
    table = mode_table_name()

    if table_exists?(table) do
      case :ets.lookup(table, key) do
        [{^key, mode, reason}] -> {mode, reason}
        [] -> {:recording, nil}
      end
    else
      {:recording, nil}
    end
  rescue
    ArgumentError -> {:recording, nil}
  end

  @doc """
  Set recording mode for a tenant/traffic_type.
  """
  @spec set_mode(Ecto.UUID.t(), :http | :websocket, atom(), String.t()) :: :ok
  def set_mode(tenant_id, traffic_type, mode, reason) do
    GenServer.call(server_name(), {:set_mode, tenant_id, traffic_type, mode, reason})
  end

  @doc """
  Manual override to force a specific mode (admin action).
  """
  @spec manual_override(Ecto.UUID.t(), :http | :websocket, atom()) :: :ok
  def manual_override(tenant_id, traffic_type, mode) do
    GenServer.call(server_name(), {:manual_override, tenant_id, traffic_type, mode})
  end

  @doc """
  Reset all rate limit counters for a specific tenant.
  Clears counters from ETS and database, but preserves mode state.
  """
  @spec reset_tenant_counters(Ecto.UUID.t()) :: :ok
  def reset_tenant_counters(tenant_id) do
    GenServer.call(server_name(), {:reset_tenant_counters, tenant_id})
  end

  @doc """
  Reset all rate limit counters AND mode state for a specific tenant.
  Completely resets the tenant's rate limiting to initial state.
  """
  @spec reset_tenant_all(Ecto.UUID.t()) :: :ok
  def reset_tenant_all(tenant_id) do
    GenServer.call(server_name(), {:reset_tenant_all, tenant_id})
  end

  if Mix.env() == :test do
    @doc false
    # Test helper only: immediately expires all counters for a tenant so that
    # auto-resume checks see them as expired without waiting for real time to pass.
    @spec expire_counters_for_test(Ecto.UUID.t()) :: :ok
    def expire_counters_for_test(tenant_id) do
      GenServer.call(server_name(), {:expire_counters_for_test, tenant_id})
    end
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    # Get table names from opts or use defaults
    counter_table = Keyword.get(opts, :counter_table, @default_counter_table)
    mode_table = Keyword.get(opts, :mode_table, @default_mode_table)
    skip_initial_load = Keyword.get(opts, :skip_initial_load, false)

    # Create the ETS tables, unless a test instance handed over ready-made ones
    # (references rather than names — see start_test_instance/1).
    ensure_table(counter_table)
    ensure_table(mode_table)

    Logger.info(
      "[RateLimitManager] Started with ETS tables: " <>
        "#{inspect(counter_table)}, #{inspect(mode_table)}"
    )

    state = %{counter_table: counter_table, mode_table: mode_table}

    # Load persisted counters from database (skip for test instances)
    unless skip_initial_load do
      load_persisted_counters(state)
    end

    # Schedule periodic window reset checks
    schedule_window_reset_check()

    {:ok, state}
  end

  @impl true
  def handle_cast({:increment, tenant_id, traffic_type, window}, state) do
    key = {tenant_id, traffic_type, window}
    now = DateTime.utc_now()
    counter_table = state.counter_table

    # Get or create counter
    counter =
      case :ets.lookup(counter_table, key) do
        [{^key, existing_counter}] ->
          if RateLimitCounter.valid?(existing_counter, now) do
            %{existing_counter | count: existing_counter.count + 1}
          else
            # Window expired, create new counter with count=1
            new_counter = create_new_counter(tenant_id, traffic_type, window, now)
            %{new_counter | count: 1}
          end

        [] ->
          # First increment, create counter with count=1
          new_counter = create_new_counter(tenant_id, traffic_type, window, now)
          %{new_counter | count: 1}
      end

    # Update ETS
    :ets.insert(counter_table, {key, counter})

    # Check if threshold exceeded
    if RateLimitCounter.exceeded?(counter) do
      check_and_switch_mode(tenant_id, traffic_type, window, counter, state)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:set_mode, tenant_id, traffic_type, mode, reason}, _from, state) do
    key = {tenant_id, traffic_type}
    :ets.insert(state.mode_table, {key, mode, reason})

    Logger.info(
      "[RateLimitManager] Mode changed for tenant #{tenant_id}/#{traffic_type}: #{mode} (#{reason})"
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:manual_override, tenant_id, traffic_type, mode}, _from, state) do
    key = {tenant_id, traffic_type}
    reason = @manual_override_reason
    :ets.insert(state.mode_table, {key, mode, reason})

    Logger.warning(
      "[RateLimitManager] Manual override for tenant #{tenant_id}/#{traffic_type}: #{mode}"
    )

    # Log event (async)
    Task.start(fn ->
      log_manual_override_event(tenant_id, traffic_type, mode)
    end)

    # Broadcast manual override to StreamBuffer
    counters = get_all_counters_for_tenant(tenant_id, traffic_type, state)

    broadcast_rate_limit_update(
      tenant_id,
      :manual_override,
      %{
        traffic_type: traffic_type,
        mode: mode,
        counters: counters,
        timestamp: DateTime.utc_now()
      }
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:reset_tenant_counters, tenant_id}, _from, state) do
    # Delete all counters for this tenant from ETS
    delete_tenant_counters(tenant_id, state.counter_table)

    # Delete persisted counters from database
    delete_tenant_counters_from_db(tenant_id)

    Logger.info("[RateLimitManager] Reset counters for tenant #{tenant_id}")

    # Broadcast counter reset
    broadcast_rate_limit_update(
      tenant_id,
      :counters_reset,
      %{
        traffic_type: :all,
        counters: %{},
        timestamp: DateTime.utc_now()
      }
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:reset_tenant_all, tenant_id}, _from, state) do
    # Delete all counters for this tenant from ETS
    delete_tenant_counters(tenant_id, state.counter_table)

    # Delete all mode entries for this tenant
    delete_tenant_modes(tenant_id, state.mode_table)

    # Delete persisted counters from database
    delete_tenant_counters_from_db(tenant_id)

    Logger.info("[RateLimitManager] Reset all rate limiting state for tenant #{tenant_id}")

    # Broadcast full reset
    broadcast_rate_limit_update(
      tenant_id,
      :full_reset,
      %{
        traffic_type: :all,
        mode: :recording,
        counters: %{},
        timestamp: DateTime.utc_now()
      }
    )

    {:reply, :ok, state}
  end

  if Mix.env() == :test do
    def handle_call({:expire_counters_for_test, tenant_id}, _from, state) do
      past = DateTime.add(DateTime.utc_now(), -10, :second)
      counter_table = state.counter_table

      :ets.select(counter_table, [
        {{{:"$1", :"$2", :"$3"}, :"$4"}, [{:==, :"$1", tenant_id}], [:"$_"]}
      ])
      |> Enum.each(fn {key, counter} ->
        :ets.insert(counter_table, {key, %{counter | window_end: past}})
      end)

      {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:check_window_resets, state) do
    # Check all counters and modes for potential auto-resume
    check_auto_resume(state)

    # Schedule next check
    schedule_window_reset_check()

    {:noreply, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("[RateLimitManager] Terminating: #{inspect(reason)}")

    # Save persisted counters to database
    save_persisted_counters(state)

    :ok
  end

  # Private Helper Functions

  # A name means "this table does not exist yet, register it under that name";
  # a reference means a test instance created it already.
  defp ensure_table(name) when is_atom(name) do
    :ets.new(name, [:named_table, :set, :public, read_concurrency: true])
    :ok
  end

  defp ensure_table(_table), do: :ok

  # Accepts both shapes a table value takes: the application-wide registered
  # name and a test instance's reference (see start_test_instance/1).
  # `:ets.whereis/1` raises on the latter, and this used to rescue that into
  # `false` — which answered every counter and mode read with its default.
  defp table_exists?(table), do: :ets.info(table, :size) != :undefined

  defp create_new_counter(tenant_id, traffic_type, window, now) do
    RateLimitCounter.new(tenant_id, traffic_type, window,
      now: now,
      threshold: get_threshold(tenant_id, traffic_type, window),
      persist: get_persist_setting(tenant_id, window)
    )
  end

  defp get_threshold(tenant_id, traffic_type, window) do
    field = Map.get(@threshold_fields, {traffic_type, window})
    fetch_tenant_limit(tenant_id, field)
  end

  defp fetch_tenant_limit(tenant_id, field) do
    case ReactiveProxy.Settings.get_tenant_setting(tenant_id, field) do
      {:ok, value} -> value
      {:error, :not_found} -> nil
    end
  end

  defp get_persist_setting(_tenant_id, window) do
    # Default persistence settings
    case window do
      :second -> false
      :minute -> false
      :hour -> true
      :day -> true
      :week -> true
      :month -> true
    end
  end

  defp check_and_switch_mode(tenant_id, traffic_type, window, counter, state) do
    # Check if already in passthrough mode
    key = {tenant_id, traffic_type}
    mode_table = state.mode_table

    case :ets.lookup(mode_table, key) do
      [{^key, :passthrough, _reason}] ->
        # Already in passthrough mode, do nothing
        :ok

      _ ->
        # Switch to passthrough mode
        reason = "#{counter.threshold}/#{window} exceeded"
        :ets.insert(mode_table, {key, :passthrough, reason})

        Logger.warning(
          "[RateLimitManager] Rate limit exceeded for tenant #{tenant_id}/#{traffic_type}: #{reason} (count: #{counter.count})"
        )

        # Log event (async)
        Task.start(fn ->
          log_limit_exceeded_event(tenant_id, traffic_type, window, counter)
        end)

        # Broadcast mode change to StreamBuffer
        counters = get_all_counters_for_tenant(tenant_id, traffic_type, state)
        mode = get_mode(tenant_id, traffic_type)

        broadcast_rate_limit_update(
          tenant_id,
          :mode_changed,
          %{
            traffic_type: traffic_type,
            mode: mode,
            reason: reason,
            counters: counters,
            timestamp: DateTime.utc_now()
          }
        )
    end
  end

  defp check_auto_resume(state) do
    mode_table = state.mode_table

    # Iterate through all modes in passthrough state
    passthrough_modes =
      :ets.match(mode_table, {:"$1", :passthrough, :"$2"})
      |> Enum.map(fn [key, reason] -> {key, reason} end)

    Enum.each(passthrough_modes, fn {{tenant_id, traffic_type}, reason} ->
      # Skip manual overrides — they should only be resumed explicitly
      if reason == @manual_override_reason do
        :ok
      else
        # Check if all counters for this tenant/traffic_type are below threshold
        if all_windows_below_threshold?(tenant_id, traffic_type, state) do
          # Auto-resume - update ETS directly to avoid deadlock
          key = {tenant_id, traffic_type}
          :ets.insert(mode_table, {key, :recording, "auto_resumed"})

          Logger.info(
            "[RateLimitManager] Auto-resumed recording for tenant #{tenant_id}/#{traffic_type}"
          )

          # Log event (async)
          Task.start(fn ->
            log_auto_resumed_event(tenant_id, traffic_type)
          end)

          # Broadcast auto-resume to StreamBuffer
          counters = get_all_counters_for_tenant(tenant_id, traffic_type, state)

          broadcast_rate_limit_update(
            tenant_id,
            :auto_resumed,
            %{
              traffic_type: traffic_type,
              mode: :recording,
              counters: counters,
              timestamp: DateTime.utc_now()
            }
          )
        end
      end
    end)
  end

  defp all_windows_below_threshold?(tenant_id, traffic_type, state) do
    windows = [:second, :minute, :hour, :day, :week, :month]
    counter_table = state.counter_table

    Enum.all?(windows, fn window ->
      key = {tenant_id, traffic_type, window}

      case :ets.lookup(counter_table, key) do
        [{^key, counter}] ->
          not RateLimitCounter.exceeded?(counter) or
            not RateLimitCounter.valid?(counter, DateTime.utc_now())

        [] ->
          true
      end
    end)
  end

  defp schedule_window_reset_check do
    # Check every second for window resets and auto-resume
    Process.send_after(self(), :check_window_resets, 1000)
  end

  # Event Logging Helpers

  defp log_limit_exceeded_event(tenant_id, traffic_type, window, counter) do
    # Will be implemented with RateLimitEventLogger in T019
    Logger.debug(
      "[RateLimitManager] Would log limit_exceeded event: tenant=#{tenant_id}, type=#{traffic_type}, window=#{window}, count=#{counter.count}"
    )
  end

  defp log_auto_resumed_event(tenant_id, traffic_type) do
    # Will be implemented with RateLimitEventLogger in T019
    Logger.debug(
      "[RateLimitManager] Would log auto_resumed event: tenant=#{tenant_id}, type=#{traffic_type}"
    )
  end

  defp log_manual_override_event(tenant_id, traffic_type, mode) do
    # Will be implemented with RateLimitEventLogger in T019
    Logger.debug(
      "[RateLimitManager] Would log manual_override event: tenant=#{tenant_id}, type=#{traffic_type}, mode=#{mode}"
    )
  end

  # StreamBuffer Broadcasting Helpers

  defp broadcast_rate_limit_update(tenant_id, event_type, data) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = ReactiveProxy.StreamTypes.rate_limit_stats(tenant_id_str)

    # Broadcast update to StreamBuffer (will batch automatically)
    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {event_type, data},
      %{tenant_id: tenant_id_str}
    )
  rescue
    e ->
      Logger.warning("[RateLimitManager] Failed to broadcast rate limit update: #{inspect(e)}")
  end

  defp get_all_counters_for_tenant(tenant_id, traffic_type, state) do
    windows = [:second, :minute, :hour, :day, :week, :month]
    counter_table = state.counter_table

    Enum.reduce(windows, %{}, fn window, acc ->
      key = {tenant_id, traffic_type, window}

      case :ets.lookup(counter_table, key) do
        [{^key, counter}] ->
          if RateLimitCounter.valid?(counter, DateTime.utc_now()) do
            Map.put(acc, window, %{count: counter.count, threshold: counter.threshold})
          else
            acc
          end

        [] ->
          acc
      end
    end)
  end

  # Counter Persistence Helpers

  defp save_persisted_counters(state) do
    Logger.info("[RateLimitManager] Saving persisted counters to database")
    counter_table = state.counter_table

    # Get all counters from ETS
    all_counters = :ets.tab2list(counter_table)

    # Filter for counters that should be persisted
    persisted_counters =
      Enum.filter(all_counters, fn {{_tenant_id, _traffic_type, _window}, counter} ->
        counter.persist && RateLimitCounter.valid?(counter, DateTime.utc_now())
      end)

    if persisted_counters == [] do
      Logger.debug("[RateLimitManager] No counters to persist")
    else
      # Delete old persisted counters
      Repo.delete_all("rate_limit_counters")

      # Save each counter
      Enum.each(persisted_counters, fn {{_tenant_id, _traffic_type, window}, counter} ->
        changeset = %{
          id: Ecto.UUID.generate(),
          tenant_id: counter.tenant_id,
          traffic_type: to_string(counter.traffic_type),
          window_type: to_string(window),
          count: counter.count,
          window_start: counter.window_start,
          window_end: counter.window_end,
          threshold: counter.threshold,
          saved_at: DateTime.utc_now(),
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        }

        Repo.insert_all("rate_limit_counters", [changeset])
      end)

      Logger.info("[RateLimitManager] Saved #{length(persisted_counters)} counters to database")
    end
  rescue
    e ->
      Logger.error("[RateLimitManager] Failed to save persisted counters: #{inspect(e)}")
  end

  defp load_persisted_counters(state) do
    Logger.info("[RateLimitManager] Loading persisted counters from database")
    counter_table = state.counter_table

    # Load all persisted counters
    counters =
      from(c in "rate_limit_counters",
        select: %{
          tenant_id: c.tenant_id,
          traffic_type: c.traffic_type,
          window_type: c.window_type,
          count: c.count,
          window_start: c.window_start,
          window_end: c.window_end,
          threshold: c.threshold
        }
      )
      |> Repo.all()

    if counters == [] do
      Logger.debug("[RateLimitManager] No persisted counters found")
    else
      # Load each counter into ETS
      loaded_count =
        Enum.reduce(counters, 0, fn counter_row, acc ->
          tenant_id = counter_row.tenant_id

          # Use safe atom conversion to prevent atom table exhaustion
          traffic_type = safe_traffic_type(counter_row.traffic_type)
          window = safe_window_type(counter_row.window_type)

          # Skip invalid types from database
          if is_nil(traffic_type) or is_nil(window) do
            Logger.warning(
              "[RateLimitManager] Skipping counter with invalid type: traffic=#{counter_row.traffic_type}, window=#{counter_row.window_type}"
            )

            acc
          else
            # Check if counter is still valid
            if DateTime.compare(counter_row.window_end, DateTime.utc_now()) == :gt do
              # Counter still valid - restore to ETS
              counter_struct = %RateLimitCounter{
                tenant_id: tenant_id,
                traffic_type: traffic_type,
                window: window,
                count: counter_row.count,
                window_start: counter_row.window_start,
                window_end: counter_row.window_end,
                threshold: counter_row.threshold,
                persist: true
              }

              key = {tenant_id, traffic_type, window}
              :ets.insert(counter_table, {key, counter_struct})

              Logger.debug(
                "[RateLimitManager] Restored counter for tenant #{tenant_id}/#{traffic_type}/#{window}: count=#{counter_row.count}"
              )

              acc + 1
            else
              # Counter expired - skip
              Logger.debug(
                "[RateLimitManager] Skipping expired counter for tenant #{tenant_id}/#{traffic_type}/#{window}"
              )

              acc
            end
          end
        end)

      Logger.info("[RateLimitManager] Loaded #{loaded_count} valid counters from database")

      # Clean up expired counters from database
      from(c in "rate_limit_counters", where: c.window_end < ^DateTime.utc_now())
      |> Repo.delete_all()
    end
  rescue
    e ->
      Logger.error("[RateLimitManager] Failed to load persisted counters: #{inspect(e)}")
  end

  # Safe atom conversion functions to prevent atom table exhaustion from database values
  defp safe_traffic_type(type) when is_binary(type), do: Map.get(@valid_traffic_types, type)
  defp safe_traffic_type(_), do: nil

  defp safe_window_type(type) when is_binary(type), do: Map.get(@valid_window_types, type)
  defp safe_window_type(_), do: nil

  # Delete all counters for a tenant from ETS
  defp delete_tenant_counters(tenant_id, counter_table) do
    # Match all counter keys for this tenant: {tenant_id, traffic_type, window}
    match_spec = [{{{tenant_id, :_, :_}, :_}, [], [true]}]
    :ets.select_delete(counter_table, match_spec)
  end

  # Delete all mode entries for a tenant from ETS
  defp delete_tenant_modes(tenant_id, mode_table) do
    # Match all mode keys for this tenant: {tenant_id, traffic_type}
    match_spec = [{{{tenant_id, :_}, :_, :_}, [], [true]}]
    :ets.select_delete(mode_table, match_spec)
  end

  # Delete persisted counters from database
  defp delete_tenant_counters_from_db(tenant_id) do
    from(c in "rate_limit_counters", where: c.tenant_id == type(^tenant_id, Ecto.UUID))
    |> Repo.delete_all()
  rescue
    e ->
      Logger.error(
        "[RateLimitManager] Failed to delete persisted counters for tenant #{tenant_id}: #{inspect(e)}"
      )
  end
end
