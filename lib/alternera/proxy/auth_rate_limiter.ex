defmodule Alternera.Proxy.AuthRateLimiter do
  # Above the moduledoc, which interpolates it: an attribute is only
  # readable after its definition.
  @blocked_lookups_per_second 5

  # How long a password waits to be checked (`check_password/2`).
  @place_timeout_ms :timer.seconds(30)

  @moduledoc """
  Rate limiter for failed authentication attempts.

  Tracks failed authentication attempts per IP address and blocks IPs that
  exceed the configured threshold. This provides protection against brute-force
  authentication attacks before they can cause significant load.

  An address is counted as itself and blocked after
  `failed_auth_max_attempts` failures. An IPv6 address is counted by its /64
  too, which counts addresses rather than failures: each address once per
  count window of the /64 (the address row keeps which window counted it,
  so it is counted again when the /64's count starts over, after a block or
  after cleanup forgot the /64), and the /64 is blocked once
  `failed_auth_max_attempts` of its addresses have failed in one window.
  A client with a
  stale password, however long it keeps retrying, is one address, so a few
  of them never block the rest of their LAN (a /64 is usually a whole
  segment), while a client that rotates through the addresses of its /64
  gets fewer than `failed_auth_max_attempts` tries from each before the
  /64 is blocked.
  An IPv4-mapped address counts as its IPv4 form. A reverse site counts in
  buckets of its own (`site_key/2`), so failures at one site, which a
  balancer in front may relay from one address for every client, block
  neither the other sites nor the forward door, the token endpoint or the
  proxy's own loopback calls from that address. Bad draft tokens count in
  buckets of their own too (`draft_key/1`).

  A request from a blocked address at a reverse site may still sign in
  with a good credential (`Proxy.ReverseSignIn.check_blocked/4`); the
  database reads that costs for a key not yet cached are held to
  `#{@blocked_lookups_per_second}` a second per blocked bucket
  (`blocked_lookup_allowed?/1`).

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

  alias Alternera.IpBlock
  alias Alternera.Settings.Defaults

  # ETS table for tracking failed attempts per IP
  # `{ip_key, failure_count, first_failure_time, blocked_until, window,
  # counted_in}`. `first_failure_time` starts the key's count window and
  # `window` is that window's unique id; `counted_in` is, on an IPv6
  # address's row, the `window` of the /64 row that counted the address
  # (nil before it was counted, and on every other row).
  @failed_auth_table :auth_rate_limiter_failures
  # `{{key, second}, count}`: the uncached credential lookups a blocked
  # bucket made in one second (`blocked_lookup_allowed?/1`). Bounded by
  # the failures table: only a blocked bucket makes rows, one a second at
  # most, and cleanup (every `failed_auth_cleanup_interval_ms`, 60 s by
  # default) deletes every row older than a second.
  @blocked_lookup_table :auth_rate_limiter_blocked_lookups

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The key a reverse site counts `client_ip` under: the site's own buckets
  for the address, passed to `blocked?/1`, `record_failure/1`,
  `blocked_for_ms/1` and `blocked_lookup_allowed?/1` in place of the
  address.
  """
  @spec site_key(String.t(), tuple() | binary()) :: {:site, String.t(), tuple() | binary()}
  def site_key(site_id, client_ip) when is_binary(site_id), do: {:site, site_id, client_ip}

  @doc """
  The key bad draft tokens from `client_ip` count under (`Proxy.DraftCall`):
  buckets of their own, which sign-in never reads, so a wrong
  `Alternera-Draft` header blocks no ordinary call from the address.
  """
  @spec draft_key(tuple() | binary() | nil) :: {:draft, tuple() | binary() | nil}
  def draft_key(client_ip), do: {:draft, client_ip}

  @doc """
  Check if an IP is currently blocked due to too many failed auth attempts:
  the address itself, or for IPv6 its /64.
  """
  @spec blocked?(tuple() | binary()) :: boolean()
  def blocked?(client_ip), do: blocked_for_ms(client_ip) > 0

  @doc """
  How much longer an IP stays blocked, in milliseconds; 0 when it is not
  blocked. For the `Retry-After` of the 429 a blocked address gets.
  """
  @spec blocked_for_ms(tuple() | binary()) :: non_neg_integer()
  def blocked_for_ms(client_ip) do
    now = System.monotonic_time(:millisecond)

    client_ip
    |> counting_keys()
    |> Enum.map(&remaining_ms(&1, now))
    |> Enum.max()
  end

  defp remaining_ms(key, now) do
    case lookup_ip(key) do
      {_count, _first_failure, blocked_until} when is_integer(blocked_until) ->
        max(blocked_until - now, 0)

      _ ->
        0
    end
  end

  @doc """
  Whether a request from the blocked `client_ip` may still cause a
  credential lookup that is not cached (a database read): at most
  #{@blocked_lookups_per_second} a second per bucket, counted under the
  coarsest key (an IPv6 address's /64), so rotating addresses gains
  nothing. True, with a warning logged, without the table.
  """
  @spec blocked_lookup_allowed?(term()) :: boolean()
  def blocked_lookup_allowed?(client_ip) do
    if :ets.whereis(@blocked_lookup_table) == :undefined do
      Logger.warning("[AuthRateLimiter] blocked-lookup table missing, letting the lookup through")

      true
    else
      key = client_ip |> counting_keys() |> List.last()
      row_key = {key, System.monotonic_time(:second)}

      :ets.update_counter(@blocked_lookup_table, row_key, {2, 1}, {row_key, 0}) <=
        @blocked_lookups_per_second
    end
  rescue
    error in ArgumentError ->
      Logger.warning(
        "[AuthRateLimiter] blocked-lookup budget unavailable, letting the lookup through: " <>
          Exception.message(error)
      )

      true
  end

  @doc """
  Runs `fun`, which verifies a password presented from `client_ip`, once
  the address has a place: `fun`'s result, or without running it
  `{:error, :rate_limited}` when the address was blocked meanwhile and
  `{:error, :authentication_unavailable}` when no place came up in
  #{div(@place_timeout_ms, 1000)} seconds.

  `blocked?/1` before a check and `record_failure/1` after it do not bound
  guesses that arrive together: all of them read "not blocked" while the
  first is still being verified. So an address (an IPv6 one by its /64) has
  as many places as it has failures left before its block, and at least
  one; the others wait, and all still waiting are refused when it is
  blocked. They wait rather than being refused at once because many
  clients may share an address and sign in together with good passwords. A
  place is given back before its caller has counted the refusal, so a
  burst can get a few guesses past the limit, never twice it.

  `fun` runs in the calling process; one that dies gives its place back.
  Without an address, or without the limiter's process, it runs at once.
  """
  @spec check_password(tuple() | binary() | nil, (-> result)) ::
          result | {:error, :rate_limited | :authentication_unavailable}
        when result: term()
  def check_password(nil, fun), do: fun.()

  def check_password(client_ip, fun) do
    place = make_ref()

    case take_place(place, counting_keys(client_ip)) do
      :ok ->
        try do
          if blocked?(client_ip), do: {:error, :rate_limited}, else: fun.()
        after
          GenServer.cast(__MODULE__, {:give_place, place})
        end

      {:error, _reason} = refused ->
        refused
    end
  end

  defp take_place(place, keys) do
    GenServer.call(__MODULE__, {:take_place, place, keys}, @place_timeout_ms)
  catch
    :exit, {:timeout, _call} ->
      GenServer.cast(__MODULE__, {:give_place, place})
      Logger.warning("[AuthRateLimiter] no password check came free for #{hd(keys)}")
      {:error, :authentication_unavailable}

    :exit, reason ->
      Logger.error("[AuthRateLimiter] password check not limited: #{inspect(reason)}")
      :ok
  end

  @doc """
  Records the refusal of `client_ip` for `reason` as `record_failure/1`
  does, unless the proxy could not check the credential
  (`:authentication_unavailable`: a lookup the database did not answer).
  That is not the caller's failure, as `Proxy.ReverseSignIn` does not count
  it at the reverse door, and counting it would block a client for an
  outage of the proxy's own. Nor is a password that was not looked at
  (`:rate_limited`, `check_password/2`) counted.
  """
  @spec record_failure(tuple() | binary(), term()) :: :ok | {:blocked, non_neg_integer()}
  def record_failure(_client_ip, reason)
      when reason in [:authentication_unavailable, :rate_limited],
      do: :ok

  def record_failure(client_ip, _reason), do: record_failure(client_ip)

  @doc """
  Record a failed authentication attempt for an IP.
  Returns :ok, or {:blocked, remaining_ms} if the IP is now blocked.
  """
  @spec record_failure(tuple() | binary()) :: :ok | {:blocked, non_neg_integer()}
  def record_failure(client_ip) do
    # Only proceed if table exists (GenServer must be running)
    if table_exists?() do
      case blocked_for_ms(client_ip) do
        # Already blocked, nothing to do
        remaining when remaining > 0 ->
          {:blocked, remaining}

        0 ->
          [own | prefixes] = counting_keys(client_ip)
          outcome = count_failure(own)
          Enum.reduce(prefixes, outcome, &merge(count_address(own, &1), &2))
      end
    else
      # Table doesn't exist, rate limiting not available
      :ok
    end
  end

  defp merge({:blocked, ms}, {:blocked, other}), do: {:blocked, max(ms, other)}
  defp merge({:blocked, _ms} = blocked, _acc), do: blocked
  defp merge(:ok, acc), do: acc

  # Counts the address `own` at `prefix` (its /64) unless the prefix's
  # current window counted it already. The address row claims the window
  # with `select_replace`, one atomic compare-and-set, so failures that
  # arrive together from one address count it once (but for the moment
  # between a new /64 row and the address recording its window); after the
  # count it records the window the count landed in, which is a new one
  # when this count started or restarted the prefix's row.
  defp count_address(own, prefix) do
    window = window_of(prefix)

    claim = [
      {{own, :"$1", :"$2", :"$3", :"$4", :"$5"}, [{:"=/=", :"$5", {:const, window}}],
       [{{own, :"$1", :"$2", :"$3", :"$4", {:const, window}}}]}
    ]

    if :ets.select_replace(@failed_auth_table, claim) == 1 do
      outcome = count_failure(prefix)

      case window_of(prefix) do
        ^window -> true
        counted_in -> :ets.update_element(@failed_auth_table, own, {6, counted_in})
      end

      outcome
    else
      :ok
    end
  end

  defp window_of(key) do
    case :ets.lookup(@failed_auth_table, key) do
      [{^key, _count, _first_failure, _blocked_until, window, _counted_in}] -> window
      [] -> :none
    end
  end

  # Counts one failure under `ip_key`: `:ok`, or `{:blocked, ms}` when the
  # key is (now) blocked.
  defp count_failure(ip_key) do
    now = System.monotonic_time(:millisecond)

    max_attempts =
      :persistent_term.get({__MODULE__, :max_attempts}, Defaults.failed_auth_max_attempts())

    block_duration =
      :persistent_term.get(
        {__MODULE__, :block_duration_ms},
        Defaults.failed_auth_block_duration_ms()
      )

    case lookup_ip(ip_key) do
      nil ->
        # First failure for this key. `insert_new`, so two first failures
        # arriving together count as two.
        if :ets.insert_new(@failed_auth_table, {ip_key, 1, now, nil, new_window(), nil}),
          do: :ok,
          else: count_failure(ip_key)

      {_count, _first_failure, blocked_until}
      when is_integer(blocked_until) and now < blocked_until ->
        {:blocked, blocked_until - now}

      {_count, _first_failure, blocked_until} when is_integer(blocked_until) ->
        # A previous block has expired (the guard above didn't match). Start
        # a fresh window instead of carrying the old count forward — otherwise
        # a single new failure would instantly re-block the key forever.
        # `update_element`, not an insert, keeps the row's `counted_in`: a
        # client with a stale password retrying after every block of its own
        # is counted at its /64 once per window of the /64, as one address,
        # and never adds up to a block of its whole LAN.
        :ets.update_element(
          @failed_auth_table,
          ip_key,
          [{2, 1}, {3, now}, {4, nil}, {5, new_window()}]
        )

        :ok

      # Counted with `update_counter`, not a read and a write: failures that
      # arrive together from one address (a burst over many connections)
      # each read the same count and wrote the same count plus one, so far
      # more than the threshold were verified before a block was written.
      _counting ->
        new_count =
          :ets.update_counter(
            @failed_auth_table,
            ip_key,
            {2, 1},
            {ip_key, 0, now, nil, new_window(), nil}
          )

        if new_count >= max_attempts do
          :ets.update_element(@failed_auth_table, ip_key, {4, now + block_duration})

          counted =
            if String.ends_with?(ip_key, "/64"),
              do: "failing addresses",
              else: "failed auth attempts"

          Logger.warning(
            "[AuthRateLimiter] #{ip_key} blocked for #{block_duration}ms after #{new_count} #{counted}"
          )

          emit_block_telemetry(ip_key, new_count, block_duration)
          {:blocked, block_duration}
        else
          :ok
        end
    end
  end

  @doc """
  Clear all rate limiting data for an IP. Use for testing or manual unblocking.
  """
  @spec clear(tuple() | binary()) :: :ok
  def clear(client_ip) do
    if table_exists?() do
      for key <- counting_keys(client_ip), do: :ets.delete(@failed_auth_table, key)
    end

    :ok
  end

  @doc """
  Clear the count of the address `client_ip` itself, and not its /64: a
  block the address's neighbours earned stays.
  """
  @spec clear_address(tuple() | binary()) :: :ok
  def clear_address(client_ip) do
    if table_exists?() do
      [own | _] = counting_keys(client_ip)
      :ets.delete(@failed_auth_table, own)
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

    if :ets.whereis(@blocked_lookup_table) != :undefined do
      :ets.delete_all_objects(@blocked_lookup_table)
    end

    :ok
  end

  @doc """
  Get the current failure count for an IP.
  """
  @spec get_failure_count(tuple() | binary()) :: non_neg_integer()
  def get_failure_count(client_ip) do
    [ip_key | _] = counting_keys(client_ip)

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
        Enum.count(all_entries, fn {_ip, _count, _first, blocked_until, _window, _counted_in} ->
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

    :ets.new(@blocked_lookup_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true}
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

    # `waiting`: key => queue of `{place, from, keys}`; `held`: place =>
    # `{key, monitor}`; `monitors`: monitor => place; `counts`: key => how
    # many of its places are held (`check_password/2`).
    {:ok, %{waiting: %{}, held: %{}, monitors: %{}, counts: %{}}}
  end

  @impl true
  def handle_call({:take_place, place, keys}, from, state) do
    # The widest key, so that the addresses of one /64 share its places.
    key = List.last(keys)
    queue = Map.get(state.waiting, key, :queue.new())
    waiting = Map.put(state.waiting, key, :queue.in({place, from, keys}, queue))
    {:noreply, serve(%{state | waiting: waiting}, key)}
  end

  @impl true
  def handle_cast({:give_place, place}, state), do: {:noreply, give_back(state, place)}

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_expired_entries()
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case state.monitors do
      %{^monitor => place} -> {:noreply, give_back(state, place)}
      _given_back -> {:noreply, state}
    end
  end

  # Gives the head of `key`'s queue a place, or refuses it when it is
  # blocked, until one has to wait.
  defp serve(state, key) do
    queue = Map.get(state.waiting, key, :queue.new())

    case :queue.out(queue) do
      {:empty, _queue} ->
        %{state | waiting: Map.delete(state.waiting, key)}

      {{:value, {place, {pid, _tag} = from, keys}}, rest} ->
        now = System.monotonic_time(:millisecond)
        served = %{state | waiting: Map.put(state.waiting, key, rest)}

        cond do
          Enum.any?(keys, &(remaining_ms(&1, now) > 0)) ->
            GenServer.reply(from, {:error, :rate_limited})
            serve(served, key)

          Map.get(state.counts, key, 0) < places(keys) ->
            monitor = Process.monitor(pid)
            GenServer.reply(from, :ok)

            serve(
              %{
                served
                | held: Map.put(state.held, place, {key, monitor}),
                  monitors: Map.put(state.monitors, monitor, place),
                  counts: Map.update(state.counts, key, 1, &(&1 + 1))
              },
              key
            )

          true ->
            state
        end
    end
  end

  # The failures left before the first of `keys` is blocked. A count whose
  # block has ended starts over with the next failure.
  defp places(keys) do
    max_attempts =
      :persistent_term.get({__MODULE__, :max_attempts}, Defaults.failed_auth_max_attempts())

    failures =
      keys
      |> Enum.map(fn key ->
        case lookup_ip(key) do
          {count, _first_failure, nil} -> count
          _none_or_ended -> 0
        end
      end)
      |> Enum.max()

    max(max_attempts - failures, 1)
  end

  # A place held is freed for the next in line; one still waited for (its
  # caller gave up) leaves the queue.
  defp give_back(state, place) do
    case Map.pop(state.held, place) do
      {{key, monitor}, held} ->
        Process.demonitor(monitor, [:flush])

        counts =
          case Map.fetch!(state.counts, key) do
            1 -> Map.delete(state.counts, key)
            count -> Map.put(state.counts, key, count - 1)
          end

        serve(
          %{state | held: held, monitors: Map.delete(state.monitors, monitor), counts: counts},
          key
        )

      {nil, _held} ->
        waiting =
          state.waiting
          |> Map.new(fn {key, queue} ->
            {key, :queue.filter(fn {waited, _from, _keys} -> waited != place end, queue)}
          end)
          |> Map.reject(fn {_key, queue} -> :queue.is_empty(queue) end)

        %{state | waiting: waiting}
    end
  end

  # Private functions

  # The keys a failure of `client_ip` counts under: an IPv4 address (an
  # IPv4-mapped one in its IPv4 form) itself; an IPv6 address itself and its
  # /64; a `site_key/2` the address's keys within the site, a `draft_key/1`
  # its keys for draft tokens. Anything else is a key already. The address's own key comes first.
  defp counting_keys({:site, site_id, client_ip}) do
    for key <- counting_keys(client_ip), do: "site:" <> site_id <> "|" <> key
  end

  defp counting_keys({:draft, client_ip}) do
    for key <- counting_keys(client_ip), do: "draft:" <> key
  end

  defp counting_keys(client_ip) do
    case IpBlock.parse_address(client_ip) do
      {_, _, _, _} = v4 ->
        [address_text(v4)]

      {_, _, _, _, _, _, _, _} = v6 ->
        [address_text(v6), address_text(IpBlock.client_prefix(v6)) <> "/64"]

      nil when is_binary(client_ip) ->
        [client_ip]

      nil ->
        [inspect(client_ip)]
    end
  end

  defp new_window, do: :erlang.unique_integer()

  defp address_text(ip), do: ip |> :inet.ntoa() |> List.to_string()

  defp table_exists? do
    :ets.whereis(@failed_auth_table) != :undefined
  rescue
    _ -> false
  end

  defp lookup_ip(ip_key) do
    if table_exists?() do
      case :ets.lookup(@failed_auth_table, ip_key) do
        [{^ip_key, count, first_failure, blocked_until, _window, _counted_in}] ->
          {count, first_failure, blocked_until}

        [] ->
          nil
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
    if :ets.whereis(@blocked_lookup_table) != :undefined do
      past = System.monotonic_time(:second) - 1

      :ets.select_delete(@blocked_lookup_table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", past}], [true]}])
    end

    if table_exists?() do
      now = System.monotonic_time(:millisecond)
      block_duration = Defaults.failed_auth_block_duration_ms()
      # Clean up entries that are expired (blocked_until has passed or never blocked but old)
      max_age = block_duration * 2

      # In ETS, without copying the table out: a row whose block ended
      # `max_age` ago, and a row never blocked whose window started longer
      # ago than that.
      :ets.select_delete(@failed_auth_table, [
        {{:_, :_, :_, :"$1", :_, :_}, [{:is_integer, :"$1"}, {:>, now, {:+, :"$1", max_age}}],
         [true]},
        {{:_, :_, :"$2", nil, :_, :_}, [{:>, {:-, now, :"$2"}, max_age}], [true]}
      ])
    end
  end

  defp emit_block_telemetry(ip_key, count, duration) do
    :telemetry.execute(
      [:alternera, :auth_rate_limiter, :ip_blocked],
      %{count: 1, failures: count, block_duration_ms: duration},
      %{ip: ip_key}
    )
  end
end
