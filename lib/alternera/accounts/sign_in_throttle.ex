defmodule Alternera.Accounts.SignInThrottle do
  @moduledoc """
  Failed web sign-in attempts, counted per client address and per account.

  `Preparations.ThrottleSignIn` asks `check/3` before `:sign_in_with_password`
  verifies a password and reports the outcome afterwards, so every way in —
  the sign-in LiveView (Free and licensed pages) and the no-JavaScript
  `POST /auth/user/password/sign_in` — is covered by the same counters.
  `Alternera.Proxy.AuthRateLimiter` is the proxy port's equivalent and
  is kept separate: a browser mistyping its password must not block the
  clients behind the same address, nor the reverse.

  Two independent limits:

    * **Per address** — `ip_max_failures` failures inside `ip_window_ms`
      block the address for `ip_block_ms`. This is the brake on one source
      trying many passwords, against one account or many.

    * **Per account** — after `account_free_failures` failures the account
      waits `account_base_delay_ms`, doubling with every further failure up
      to `account_max_delay_ms`, before the next attempt is looked at. This
      brakes guessing spread over many addresses. It is a delay, never a
      lockout: Free installations publish the username (`admin`), so anyone
      can fail sign-ins for it, and a lockout would hand them the
      administrator's access. The worst a stranger can do is hold the
      account at the capped delay by failing once per window.

  The account key is the identity the sign-in action ends up looking for
  (after `Preparations.FreeModeAdminSignIn` maps `admin` to the super admin's
  address), lower-cased and hashed; it is counted whether or not such an
  account exists, so the throttle says nothing about which accounts do. A
  success clears the account's count, never the address's — otherwise a
  guesser holding any valid account could reset its own address.

  An attempt refused by the throttle is not counted: the counters measure
  passwords actually tried.

  State is one ETS table per node, read directly by `check/3` and written
  only through this process, so concurrent failures are never lost. With
  several instances each node counts its own attempts. It is gone on
  restart, and `clear_all/0` empties it (the console password reset does,
  so a reset is never followed by a wait).

  Settings come from `config :alternera, :sign_in_throttle` through
  `Alternera.ScopedEnv`. `SIGN_IN_THROTTLE_ENABLED=false` sets
  `enabled: false` at runtime (`config/runtime.exs`); `config/test.exs`
  switches it off and tests that exercise it switch it back on for
  themselves.
  """

  use GenServer

  require Logger

  alias Alternera.ScopedEnv

  @table :sign_in_throttle

  @defaults [
    enabled: true,
    ip_max_failures: 20,
    ip_window_ms: :timer.minutes(15),
    ip_block_ms: :timer.minutes(15),
    account_free_failures: 5,
    account_base_delay_ms: :timer.seconds(1),
    account_max_delay_ms: :timer.minutes(5),
    account_reset_ms: :timer.hours(1),
    reset_cooldown_ms: :timer.seconds(60),
    link_ip_max: 10,
    link_ip_window_ms: :timer.minutes(15),
    link_cooldown_ms: :timer.seconds(30),
    link_account_max: 10,
    link_account_window_ms: :timer.hours(24),
    link_account_total_max: 30
  ]

  @cleanup_interval_ms :timer.minutes(1)

  @type ip :: :inet.ip_address() | nil
  @type identity :: String.t() | nil

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "The effective settings, defaults merged with the configured ones."
  @spec config() :: keyword()
  def config do
    Keyword.merge(@defaults, ScopedEnv.get(:sign_in_throttle, []))
  end

  @doc "Whether sign-in attempts are throttled at all."
  @spec enabled?(keyword()) :: boolean()
  def enabled?(config \\ config()), do: Keyword.fetch!(config, :enabled) == true

  @doc """
  `:ok` when an attempt from `ip` for `identity` may go ahead, or
  `{:throttled, retry_after_ms}`. Either argument may be nil, which skips
  that limit.
  """
  @spec check(ip(), identity(), keyword()) :: :ok | {:throttled, pos_integer()}
  def check(ip, identity, config \\ config()) do
    now = now()

    waits =
      [ip_wait(ip_key(ip), now), account_wait(account_key(identity), now, config)]
      |> Enum.filter(&(&1 > 0))

    case waits do
      [] -> :ok
      waits -> {:throttled, Enum.max(waits)}
    end
  end

  @doc "Counts a failed attempt against the address and the account."
  @spec record_failure(ip(), identity(), keyword()) :: :ok
  def record_failure(ip, identity, config \\ config()) do
    call({:failure, ip_key(ip), account_key(identity), config})
  end

  @doc """
  Whether a password-reset email may go to `identity` now: `:ok` at most
  once per `reset_cooldown_ms` for an account, `:throttled` otherwise. The
  request is unauthenticated and mails the account, so without this anyone
  who knew an address could have the installation mail it as often as they
  liked. Counted whether or not the account exists, so the answer says
  nothing about which ones do.
  """
  @spec reset_request(identity(), keyword()) :: :ok | :throttled
  def reset_request(identity, config \\ config()) do
    with true <- enabled?(config),
         {:account, hash} <- account_key(identity) do
      call({:reset_request, {:reset, hash}, Keyword.fetch!(config, :reset_cooldown_ms)})
    else
      _ -> :ok
    end
  end

  @doc """
  Whether a guest's link by mail may be asked for now, from `ip` for the
  address `identity` (`AlterneraWeb.SignInLive`): `:ok`, or `:throttled`.
  Per address, at most `link_ip_max` requests in `link_ip_window_ms`; per
  account and address together, one per `link_cooldown_ms` and at most
  `link_account_max` in `link_account_window_ms`; per account from every
  address, at most `link_account_total_max` in that window. The account's
  limits count per address so that someone else asking for a guest's
  address from elsewhere does not use up the guest's own requests; only
  the total, a guard against flooding the guest's mailbox, is shared.
  Counted in this process, so two requests at once cannot both pass, and
  counted whether or not the address has a login, so the answer says
  nothing about which ones do. A refused request is not counted.
  """
  @spec link_request(ip(), identity(), keyword()) :: :ok | :throttled
  def link_request(ip, identity, config \\ config()) do
    if enabled?(config) do
      ip_key = ip_key(ip)
      call({:link_request, link_ip_key(ip_key), link_keys(account_key(identity), ip_key), config})
    else
      :ok
    end
  end

  defp link_ip_key({:ip, address}), do: {:link_ip, address}
  defp link_ip_key(nil), do: nil

  defp link_keys({:account, hash}, ip_key) do
    address = with {:ip, address} <- ip_key, do: address
    {{:link, hash, address || :unknown}, {:link_total, hash}}
  end

  defp link_keys(nil, _ip_key), do: nil

  @doc "Forgets the account's failures after a successful sign-in."
  @spec record_success(identity()) :: :ok
  def record_success(identity) do
    case account_key(identity) do
      nil -> :ok
      key -> call({:forget, key})
    end
  end

  @doc "Forgets every counted failure on this node."
  @spec clear_all() :: :ok
  def clear_all, do: call(:clear_all)

  # A missing process (a Mix task's node, a test without the application)
  # must not turn a sign-in or a password reset into a crash.
  defp call(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, reason ->
      Logger.error("[SignInThrottle] update not recorded: #{inspect(reason)}")
      :ok
  end

  # ── Server ──────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    schedule_cleanup()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:failure, ip_key, account_key, config}, _from, state) do
    now = now()
    if ip_key, do: count_ip_failure(ip_key, now, config)
    if account_key, do: count_account_failure(account_key, now, config)
    {:reply, :ok, state}
  end

  def handle_call({:reset_request, key, cooldown}, _from, state) do
    now = now()

    reply =
      case lookup(key) do
        {_key, last} when now - last < cooldown ->
          :throttled

        _none_or_stale ->
          :ets.insert(@table, {key, now})
          :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:link_request, ip_key, account_keys, config}, _from, state) do
    now = now()
    window = Keyword.fetch!(config, :link_account_window_ms)
    {account_key, total_key} = account_keys || {nil, nil}

    counts = [
      {ip_key, ip_key && window_count(ip_key, now, Keyword.fetch!(config, :link_ip_window_ms))},
      {account_key, account_key && link_account(account_key, now, config)},
      {total_key, total_key && window_count(total_key, now, window)}
    ]

    reply =
      case link_refusal(counts, config) do
        nil ->
          Enum.each(counts, &count_link_request(&1, now))
          :ok

        refusal ->
          refusal
      end

    {:reply, reply, state}
  end

  def handle_call({:forget, key}, _from, state) do
    :ets.delete(@table, key)
    {:reply, :ok, state}
  end

  def handle_call(:clear_all, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup(now(), config())
    schedule_cleanup()
    {:noreply, state}
  end

  defp count_ip_failure({:ip, address} = key, now, config) do
    window = Keyword.fetch!(config, :ip_window_ms)

    {count, started} =
      case lookup(key) do
        {_key, count, started, _blocked_until} when now - started < window -> {count + 1, started}
        _none_or_expired -> {1, now}
      end

    blocked_until =
      if count >= Keyword.fetch!(config, :ip_max_failures) do
        block = Keyword.fetch!(config, :ip_block_ms)

        Logger.warning(
          "[SignInThrottle] #{address} blocked from signing in for #{div(block, 1000)}s " <>
            "after #{count} failed attempts"
        )

        now + block
      end

    # A block ends the window: the next failure after it starts a fresh count.
    if blocked_until,
      do: :ets.insert(@table, {key, 0, blocked_until, blocked_until}),
      else: :ets.insert(@table, {key, count, started, nil})
  end

  # The first limit a link request is over, or nil.
  defp link_refusal([{ip_key, ip}, {_account_key, account}, {_total_key, total}], config) do
    cond do
      ip && elem(ip, 0) >= Keyword.fetch!(config, :link_ip_max) ->
        Logger.warning("[SignInThrottle] link requests from #{elem(ip_key, 1)} held back")
        :throttled

      account && account.waiting? ->
        :throttled

      total && elem(total, 0) >= Keyword.fetch!(config, :link_account_total_max) ->
        Logger.warning(
          "[SignInThrottle] link requests for one account held back: its daily total is reached"
        )

        :throttled

      true ->
        nil
    end
  end

  defp count_link_request({_key, nil}, _now), do: :ok

  defp count_link_request({key, %{count: count, started: started}}, now),
    do: :ets.insert(@table, {key, count + 1, started, now})

  defp count_link_request({key, {count, started}}, _now),
    do: :ets.insert(@table, {key, count + 1, started})

  # Requests in the window so far, and when the window started.
  defp window_count(key, now, window) do
    case lookup(key) do
      {_key, count, started} when now - started < window -> {count, started}
      _none_or_expired -> {0, now}
    end
  end

  defp link_account(key, now, config) do
    window = Keyword.fetch!(config, :link_account_window_ms)

    {count, started, last} =
      case lookup(key) do
        {_key, count, started, last} when now - started < window -> {count, started, last}
        _none_or_expired -> {0, now, nil}
      end

    %{
      count: count,
      started: started,
      waiting?:
        count >= Keyword.fetch!(config, :link_account_max) or
          (last != nil and now - last < Keyword.fetch!(config, :link_cooldown_ms))
    }
  end

  defp count_account_failure(key, now, config) do
    reset = Keyword.fetch!(config, :account_reset_ms)

    count =
      case lookup(key) do
        {_key, count, last} when now - last < reset -> count + 1
        _none_or_stale -> 1
      end

    if count == Keyword.fetch!(config, :account_free_failures) do
      Logger.warning(
        "[SignInThrottle] #{count} failed sign-ins for one account; delaying further attempts"
      )
    end

    :ets.insert(@table, {key, count, now})
  end

  # ── Reads ───────────────────────────────────────────────────────────

  defp ip_wait(nil, _now), do: 0

  defp ip_wait(key, now) do
    case lookup(key) do
      {_key, _count, _started, blocked_until} when is_integer(blocked_until) ->
        blocked_until - now

      _ ->
        0
    end
  end

  defp account_wait(nil, _now, _config), do: 0

  defp account_wait(key, now, config) do
    case lookup(key) do
      {_key, count, last} -> last + account_delay(count, config) - now
      nil -> 0
    end
  end

  @doc false
  # How long an account waits after its `count`-th consecutive failure.
  def account_delay(count, config) do
    over = count - Keyword.fetch!(config, :account_free_failures)

    if over < 0 do
      0
    else
      min(
        Keyword.fetch!(config, :account_base_delay_ms) * Integer.pow(2, min(over, 30)),
        Keyword.fetch!(config, :account_max_delay_ms)
      )
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [entry] -> entry
      [] -> nil
    end
  rescue
    # The table is gone with its owner; nothing is throttled then.
    ArgumentError -> nil
  end

  defp cleanup(now, config) do
    window = Keyword.fetch!(config, :ip_window_ms)
    reset = Keyword.fetch!(config, :account_reset_ms)
    cooldown = Keyword.fetch!(config, :reset_cooldown_ms)
    link_ip_window = Keyword.fetch!(config, :link_ip_window_ms)
    link_window = Keyword.fetch!(config, :link_account_window_ms)

    :ets.select_delete(@table, [
      # Addresses: not blocked and the window has run out, or the block has.
      {{{:ip, :_}, :_, :"$1", :"$2"},
       [
         {:orelse, {:andalso, {:==, :"$2", nil}, {:>=, {:-, now, :"$1"}, window}},
          {:andalso, {:is_integer, :"$2"}, {:>=, now, :"$2"}}}
       ], [true]},
      # Accounts: no failure for `account_reset_ms`.
      {{{:account, :_}, :_, :"$1"}, [{:>=, {:-, now, :"$1"}, reset}], [true]},
      # Reset requests: the cooldown has run out.
      {{{:reset, :_}, :"$1"}, [{:>=, {:-, now, :"$1"}, cooldown}], [true]},
      # Link requests: their window has run out.
      {{{:link_ip, :_}, :_, :"$1"}, [{:>=, {:-, now, :"$1"}, link_ip_window}], [true]},
      {{{:link, :_, :_}, :_, :"$1", :_}, [{:>=, {:-, now, :"$1"}, link_window}], [true]},
      {{{:link_total, :_}, :_, :"$1"}, [{:>=, {:-, now, :"$1"}, link_window}], [true]}
    ])
  end

  defp schedule_cleanup, do: Process.send_after(self(), :cleanup, @cleanup_interval_ms)

  # ── Keys ────────────────────────────────────────────────────────────

  defp ip_key(nil), do: nil

  defp ip_key(ip) when is_tuple(ip) do
    case :inet.ntoa(ip) do
      {:error, _} -> nil
      charlist -> {:ip, List.to_string(charlist)}
    end
  end

  defp ip_key(_other), do: nil

  # Hashed so a mistyped password pasted into the username field is not kept
  # in memory as typed.
  defp account_key(identity) when is_binary(identity) do
    case identity |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> {:account, :crypto.hash(:sha256, normalized)}
    end
  end

  defp account_key(_other), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
