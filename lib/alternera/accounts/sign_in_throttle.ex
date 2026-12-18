defmodule Alternera.Accounts.SignInThrottle do
  @moduledoc """
  Failed web sign-in attempts, counted per client address and per account.

  `Preparations.ThrottleSignIn` takes a reservation with `begin/4` before
  `:sign_in_with_password` verifies a password and settles it with
  `finish/3` afterwards, so every way in —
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

  The check and the count are one step. `begin/4` runs in this process: it
  refuses an attempt when the failures already counted plus the attempts
  still being verified reach a limit, and otherwise counts the attempt as in
  flight before the password hash is looked at. A check that only read the
  failures let a burst of parallel requests all pass before the first of
  them had failed: thousands of guesses per address and block instead of
  `ip_max_failures`, and the account delay bypassed the same way. Per
  address, at most `ip_max_failures` minus the failures counted may be in
  flight; per account, up to `account_free_failures` minus its failures, and
  past that one at a time, each after its delay. `finish/3` turns the
  reservation into a failure or a success; a caller that dies first releases
  it (the process monitors it), and one older than 60
  seconds is dropped by the cleanup, so a lost reservation cannot hold an
  address or account for longer.

  State is one ETS table per node, read directly by `check/3` and written
  only through this process, so concurrent failures are never lost; the
  attempts in flight are this process's own state. With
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
    link_account_max: 5,
    link_account_window_ms: :timer.hours(1),
    link_account_total_max: 20,
    link_known_ms: :timer.hours(24 * 30)
  ]

  @cleanup_interval_ms :timer.minutes(1)

  # How long a reservation counts as in flight without being settled. A
  # bcrypt verification takes well under a second; this only bounds a
  # reservation whose caller neither settled it nor died.
  @reservation_ttl_ms :timer.seconds(60)

  # What a refusal for attempts still in flight tells the client to wait:
  # long enough for the verifications ahead of it to finish.
  @in_flight_retry_ms :timer.seconds(1)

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

  @doc """
  Reserves an attempt from `ip` for `identity` under `reservation`, a
  reference the caller made: `:ok` when it may go ahead, now counted as in
  flight, or `{:throttled, retry_after_ms}`. Settle it with `finish/3`.
  Either argument may be nil, which skips that limit. `:ok` when the
  throttle's process is not running (nothing is throttled then, as
  `check/3` reads nothing).

  The caller makes the reference so that it can hand it to the hook that
  settles the attempt before it knows whether the attempt will be let
  through, or run at all: `Preparations.ThrottleSignIn` reserves at
  execution, in a `before_action`, because a read's preparations run
  whenever its query is built, run or not.
  """
  @spec begin(reference(), ip(), identity(), keyword()) :: :ok | {:throttled, pos_integer()}
  def begin(reservation, ip, identity, config \\ config()) when is_reference(reservation) do
    GenServer.call(__MODULE__, {:begin, reservation, ip_key(ip), account_key(identity), config})
  catch
    :exit, reason ->
      Logger.error("[SignInThrottle] attempt not reserved: #{inspect(reason)}")
      :ok
  end

  @doc """
  Settles a reservation from `begin/4`: `:failure` counts a failed attempt
  against the address and the account, `:success` forgets the account's
  failures. A reservation not held (refused, never taken because the query
  did not run, or released already) counts nothing: the counters measure
  passwords actually tried.
  """
  @spec finish(reference(), :success | :failure, keyword()) :: :ok
  def finish(reservation, outcome, config \\ config())
      when is_reference(reservation) and outcome in [:success, :failure] do
    call({:finish, reservation, outcome, config})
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
  address, at most `link_account_total_max` in that window. An IPv6
  address counts by its /64, the block one host is usually given, so
  walking through it does not multiply the limits.

  Nobody can lock a guest out with these. The account's limits count per
  address, so someone else asking for a guest's address from elsewhere
  does not use up the guest's own requests. The total, a guard against
  flooding the guest's mailbox, is shared, but it does not hold back an
  address the account signed in from within `link_known_ms`
  (`known_address/2`), and its window is an hour, not a day: a stranger
  with many addresses can at most keep a guest on a new network waiting
  while they keep asking, never shut out the guest where they signed in
  before.

  Counted in this process, so two requests at once cannot both pass, and
  counted whether or not the address has a login, so the answer says
  nothing about which ones do. A refused request is not counted. Like the
  rest of the throttle it is per node, and a throttle that cannot be
  reached lets the request through (logged): a link still goes only to the
  guest's own mailbox, so the worst either allows is more mail, never a
  sign-in.
  """
  @spec link_request(ip(), identity(), keyword()) :: :ok | :throttled
  def link_request(ip, identity, config \\ config()) do
    if enabled?(config) do
      ip_key = ip_key(ip && link_address(ip))
      call({:link_request, link_ip_key(ip_key), link_keys(account_key(identity), ip_key), config})
    else
      :ok
    end
  end

  defp link_ip_key({:ip, address}), do: {:link_ip, address}
  defp link_ip_key(nil), do: nil

  defp link_keys({:account, hash}, ip_key) do
    address = with {:ip, address} <- ip_key, do: address

    {{:link, hash, address || :unknown}, {:link_total, hash},
     address && {:link_known, hash, address}}
  end

  defp link_keys(nil, _ip_key), do: nil

  # Link requests count an IPv6 address by its /64.
  defp link_address(ip) when tuple_size(ip) == 8 do
    {a, b, c, d, _, _, _, _} = ip
    {a, b, c, d, 0, 0, 0, 0}
  end

  defp link_address(ip), do: ip

  @doc """
  Notes that the account `identity` signed in from `ip`: for
  `link_known_ms` the account's shared total of link requests
  (`link_request/3`) does not hold back a request from there.
  `AlterneraWeb.AuthController` calls it after every sign-in of a guest.
  """
  @spec known_address(ip(), identity()) :: :ok
  def known_address(ip, identity, config \\ config()) do
    with true <- enabled?(config),
         {:ip, address} <- ip && ip_key(link_address(ip)),
         {:account, hash} <- account_key(identity) do
      call({:known_address, {:link_known, hash, address}})
    else
      _ -> :ok
    end
  end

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
    {:ok, %{reservations: %{}, monitors: %{}, in_flight: %{}}}
  end

  @impl true
  def handle_call({:failure, ip_key, account_key, config}, _from, state) do
    now = now()
    if ip_key, do: count_ip_failure(ip_key, now, config)
    if account_key, do: count_account_failure(account_key, now, config)
    {:reply, :ok, state}
  end

  def handle_call({:begin, token, ip_key, account_key, config}, {pid, _tag}, state) do
    now = now()
    # A query run twice reserves under the same reference; the first is
    # released rather than left counted.
    {_previous, state} = release(state, token)

    case refusal(ip_key, account_key, now, config, state.in_flight) do
      nil ->
        monitor = Process.monitor(pid)

        state =
          state
          |> put_in([:reservations, token], {monitor, ip_key, account_key, now})
          |> put_in([:monitors, monitor], token)
          |> move_in_flight([ip_key, account_key], 1)

        {:reply, :ok, state}

      wait ->
        {:reply, {:throttled, wait}, state}
    end
  end

  def handle_call({:finish, token, outcome, config}, _from, state) do
    case release(state, token) do
      {nil, state} ->
        {:reply, :ok, state}

      {{_monitor, ip_key, account_key, _started}, state} ->
        settle(outcome, ip_key, account_key, now(), config)
        {:reply, :ok, state}
    end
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
    {account_key, total_key, known_key} = account_keys || {nil, nil, nil}
    known? = known_key != nil and known?(known_key, now, config)

    counts = [
      {ip_key, ip_key && window_count(ip_key, now, Keyword.fetch!(config, :link_ip_window_ms))},
      {account_key, account_key && link_account(account_key, now, config)},
      {total_key, total_key && not known? && window_count(total_key, now, window)}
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

  def handle_call({:known_address, key}, _from, state) do
    :ets.insert(@table, {key, now()})
    {:reply, :ok, state}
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
    now = now()
    cleanup(now, config())
    schedule_cleanup()
    {:noreply, drop_stale_reservations(state, now)}
  end

  # A caller that died before settling: its attempt is no longer in flight.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.fetch(state.monitors, monitor) do
      {:ok, token} ->
        {_reservation, state} = release(state, token)
        {:noreply, state}

      :error ->
        {:noreply, state}
    end
  end

  # ── Reservations ────────────────────────────────────────────────────

  # The wait an attempt is refused with, or nil when it may go ahead.
  defp refusal(ip_key, account_key, now, config, in_flight) do
    waits =
      [
        ip_wait(ip_key, now),
        account_wait(account_key, now, config),
        ip_in_flight_wait(ip_key, now, config, in_flight),
        account_in_flight_wait(account_key, now, config, in_flight)
      ]
      |> Enum.filter(&(&1 > 0))

    case waits do
      [] -> nil
      waits -> Enum.max(waits)
    end
  end

  defp ip_in_flight_wait(nil, _now, _config, _in_flight), do: 0

  defp ip_in_flight_wait(key, now, config, in_flight) do
    if ip_failures(key, now, config) + Map.get(in_flight, key, 0) >=
         Keyword.fetch!(config, :ip_max_failures),
       do: @in_flight_retry_ms,
       else: 0
  end

  defp account_in_flight_wait(nil, _now, _config, _in_flight), do: 0

  defp account_in_flight_wait(key, now, config, in_flight) do
    pending = Map.get(in_flight, key, 0)

    if pending > 0 and
         account_failures(key, now, config) + pending >=
           Keyword.fetch!(config, :account_free_failures),
       do: @in_flight_retry_ms,
       else: 0
  end

  defp ip_failures(key, now, config) do
    case lookup(key) do
      {_key, count, started, nil} ->
        if now - started < Keyword.fetch!(config, :ip_window_ms), do: count, else: 0

      _none_or_blocked ->
        0
    end
  end

  defp account_failures(key, now, config) do
    case lookup(key) do
      {_key, count, last} ->
        if now - last < Keyword.fetch!(config, :account_reset_ms), do: count, else: 0

      nil ->
        0
    end
  end

  defp settle(:failure, ip_key, account_key, now, config) do
    if ip_key, do: count_ip_failure(ip_key, now, config)
    if account_key, do: count_account_failure(account_key, now, config)
  end

  defp settle(:success, _ip_key, nil, _now, _config), do: :ok
  defp settle(:success, _ip_key, account_key, _now, _config), do: :ets.delete(@table, account_key)

  defp release(state, token) do
    case Map.pop(state.reservations, token) do
      {nil, _reservations} ->
        {nil, state}

      {{monitor, ip_key, account_key, _started} = reservation, reservations} ->
        Process.demonitor(monitor, [:flush])

        state = %{
          state
          | reservations: reservations,
            monitors: Map.delete(state.monitors, monitor)
        }

        {reservation, move_in_flight(state, [ip_key, account_key], -1)}
    end
  end

  defp move_in_flight(state, keys, by) do
    in_flight =
      Enum.reduce(keys, state.in_flight, fn
        nil, acc ->
          acc

        key, acc ->
          case Map.get(acc, key, 0) + by do
            n when n > 0 -> Map.put(acc, key, n)
            _zero -> Map.delete(acc, key)
          end
      end)

    %{state | in_flight: in_flight}
  end

  defp drop_stale_reservations(state, now) do
    state.reservations
    |> Enum.filter(fn {_token, {_monitor, _ip, _account, started}} ->
      now - started >= @reservation_ttl_ms
    end)
    |> Enum.reduce(state, fn {token, _reservation}, acc ->
      Logger.warning("[SignInThrottle] dropping a sign-in reservation never settled")
      {_reservation, acc} = release(acc, token)
      acc
    end)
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
          "[SignInThrottle] link requests for one account held back: its total for the hour is reached"
        )

        :throttled

      true ->
        nil
    end
  end

  defp count_link_request({_key, nil}, _now), do: :ok
  defp count_link_request({_key, false}, _now), do: :ok

  defp count_link_request({key, %{count: count, started: started}}, now),
    do: :ets.insert(@table, {key, count + 1, started, now})

  defp count_link_request({key, {count, started}}, _now),
    do: :ets.insert(@table, {key, count + 1, started})

  defp known?(key, now, config) do
    case lookup(key) do
      {_key, at} -> now - at < Keyword.fetch!(config, :link_known_ms)
      nil -> false
    end
  end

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
    known = Keyword.fetch!(config, :link_known_ms)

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
      {{{:link_total, :_}, :_, :"$1"}, [{:>=, {:-, now, :"$1"}, link_window}], [true]},
      # Known addresses: no sign-in from there for `link_known_ms`.
      {{{:link_known, :_, :_}, :"$1"}, [{:>=, {:-, now, :"$1"}, known}], [true]}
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
