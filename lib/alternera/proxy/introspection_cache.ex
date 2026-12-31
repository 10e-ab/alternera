defmodule Alternera.Proxy.IntrospectionCache do
  @moduledoc """
  The answers of introspection issuers (`Accounts.TrustedIssuer`, kind
  `:introspection`) about bearer tokens, for `Proxy.JwtSignIn`: an RFC 7662
  call to the issuer's `introspection_url`, kept per issuer and token.

  A token is kept by its SHA-256, never in the clear. An active answer is
  kept for the issuer's `introspection_cache_s`, never past the token's own
  `exp`, and not at all at 0: a token the provider revokes keeps signing in
  for at most that long, which is the price of not asking on every request
  (RFC 7662 §4). An inactive answer is kept for 5 seconds, so a stream of
  bad tokens costs the provider one call per token, not one per request. The
  table holds at most 50,000 answers; past that, the expired and the
  inactive ones are dropped first, and a new answer is not kept when that
  frees nothing.

  A call runs in a task of this server's, and every request waiting on the
  same issuer and token waits on that one call, for up to 4 seconds. It
  goes out through the local proxy (`InternalHttpClient`), attributed to the
  issuer's tenant, so the tenant's outbound rules apply and the call is
  recorded, with the token in its form body and the proxy's Basic
  credential redacted (`CredentialRedaction`). The proxy authenticates with
  the client id and secret of the issuer's auth profile
  (`Interceptors.TestHook.client_credentials/2`).

  A call that fails (no answer, a status other than 200, a body that is not
  an RFC 7662 answer, an auth profile that cannot be read) is logged and is
  the proxy's failure, `{:unavailable, detail}`: the request is refused
  with 401 and the failure is not kept, so the next request asks again. An
  answer kept from before is never served past its time while the provider
  is down: an introspection answer is about revocation.

  Because a failure is not kept, each new token would otherwise cost one
  call while the provider fails. So after 5 calls in a row that found the
  endpoint down (no answer, a 5xx or a 429) an issuer is not asked for 5
  seconds: its tokens are refused as unavailable without a call. A 4xx or
  a body that is no RFC 7662 answer is not counted: it may follow from the
  token one client sent, and must not stop the calls for every other. And at most 20 calls to one issuer are in flight at once;
  a token past that is refused as unavailable without one.

  A request that misses the cache waits for the call in the codec process,
  which on HTTP/2 holds the connection's other streams for as long.

  A simulated request's issuer carries its run (`:simulation`,
  `Simulated.sign_in_at/3`). The call then goes out in the run's trace, so the
  run's rules answer it, and its answer, its failures and its calls in flight
  are kept for that run alone: a mock's word about a token never reaches
  ordinary traffic, nor the other way round (`forget_run/1`).
  """

  use GenServer

  require Logger

  alias Alternera.LogSafe
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.InternalHttpClient

  @table :proxy_introspection_cache
  @inactive_ms 5_000
  @max_entries 50_000
  @wait_ms 4_000
  @call_timeout_ms 3_500
  @max_body_bytes 64 * 1024
  # A breaker per issuer: this many failed calls in a row stop the calls for
  # @breaker_open_ms. Its row in the table is `{{issuer_id, :failures},
  # failures_in_a_row, open_until | :closed}`, so `forget/1` and `clear/0`
  # reset it.
  @breaker_failures 5
  @breaker_open_ms 5_000
  @max_in_flight_per_issuer 20

  # The in-flight refusal is logged at most this often per issuer.
  @full_warning_ms 10_000

  @typedoc "What a call is made for: the issuer's id, endpoint, auth profile, tenant and cache time, and the run it belongs to."
  @type issuer :: %{
          required(:id) => String.t(),
          required(:tenant_id) => String.t(),
          required(:introspection_url) => String.t(),
          required(:introspection_auth_profile_id) => String.t(),
          required(:introspection_cache_s) => non_neg_integer(),
          optional(:simulation) => %{run_id: String.t(), trace_id: String.t() | nil},
          optional(atom()) => term()
        }

  @type answer :: {:active, map()} | :inactive | {:unavailable, String.t()}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The issuer's answer about `token`: `{:active, claims}` (the answer's
  members), `:inactive`, or `{:unavailable, detail}` when the provider could
  not be asked.
  """
  @spec introspect(issuer(), String.t()) :: answer()
  def introspect(issuer, token) do
    key = key(issuer, token)
    now = System.monotonic_time(:millisecond)

    case lookup(key) do
      {answer, expires_at} when expires_at > now ->
        answer

      _ ->
        if breaker_open?(cache_id(issuer), now),
          do: {:unavailable, "the introspection endpoint failed repeatedly; not asked for now"},
          else: call(issuer, token, key)
    end
  end

  defp breaker_open?(cache_id, now) do
    case table?() && :ets.lookup(@table, {cache_id, :failures}) do
      [{_key, _failures, open_until}] when is_integer(open_until) -> open_until > now
      _ -> false
    end
  end

  @doc false
  # Test seam: an answer as if the provider had just given it.
  @spec put_answer(issuer(), String.t(), answer(), pos_integer()) :: :ok
  def put_answer(issuer, token, answer, ttl_ms \\ 60_000) do
    :ets.insert(
      @table,
      {key(issuer, token), answer, System.monotonic_time(:millisecond) + ttl_ms}
    )

    :ok
  end

  @doc "Drops the kept answers of one issuer."
  @spec forget(String.t()) :: :ok
  def forget(issuer_id) do
    if table?(), do: :ets.match_delete(@table, {{issuer_id, :_}, :_, :_})
    :ok
  end

  @doc "Drops what was kept for a simulation run."
  @spec forget_run(String.t()) :: :ok
  def forget_run(run_id) do
    if table?(), do: :ets.match_delete(@table, {{{:run, run_id, :_}, :_}, :_, :_})
    :ok
  end

  @doc "Drops every kept answer."
  @spec clear() :: :ok
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc "The number of answers kept."
  @spec size() :: non_neg_integer()
  def size, do: if(table?(), do: :ets.info(@table, :size), else: 0)

  defp key(issuer, token), do: {cache_id(issuer), :crypto.hash(:sha256, token)}

  # The issuer, or the issuer as one simulation run knows it.
  defp cache_id(%{simulation: %{run_id: run_id}, id: id}), do: {:run, run_id, id}
  defp cache_id(%{id: id}), do: id

  defp lookup(key) do
    case table?() && :ets.lookup(@table, key) do
      [{^key, answer, expires_at}] -> {answer, expires_at}
      _ -> nil
    end
  end

  defp call(issuer, token, key) do
    GenServer.call(__MODULE__, {:introspect, issuer, token, key}, @wait_ms)
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "[IntrospectionCache] issuer #{issuer.id} did not answer within #{@wait_ms} ms"
      )

      {:unavailable, "the introspection endpoint did not answer in time"}

    :exit, reason ->
      Logger.error("[IntrospectionCache] issuer #{issuer.id} not asked: #{inspect(reason)}")
      {:unavailable, "the introspection endpoint could not be asked"}
  end

  # ── server ─────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    if not table?(),
      do: :ets.new(@table, [:set, :public, :named_table, {:read_concurrency, true}])

    # calls: key => {task ref, waiters, issuer}; refs: task ref => key;
    # in_flight: issuer id => calls running.
    # full_warned: issuer id => {last warning, refused since}.
    {:ok, %{calls: %{}, refs: %{}, in_flight: %{}, full_warned: %{}}}
  end

  # A crash report and `:sys.get_status/1` print the state and the message
  # at hand: without the token asked about and the issuers' own credentials.
  @impl true
  def format_status(status) do
    LogSafe.status(status, fn
      %{calls: calls} = state -> %{state | calls: map_size(calls), refs: map_size(state.refs)}
      state -> state
    end)
  end

  @impl true
  def handle_call({:introspect, issuer, token, key}, from, state) do
    case state.calls do
      %{^key => {ref, waiters, issuer}} ->
        {:noreply, put_in(state.calls[key], {ref, [from | waiters], issuer})}

      _ ->
        if Map.get(state.in_flight, cache_id(issuer), 0) >= @max_in_flight_per_issuer do
          {:reply, {:unavailable, "too many introspection calls in flight"},
           warn_full(state, issuer.id)}
        else
          {:noreply, start_call(state, issuer, token, key, from)}
        end
    end
  end

  # Said at most once per issuer every @full_warning_ms, with how many were
  # refused since: a flood of tokens must not write one line each.
  defp warn_full(state, issuer_id) do
    now = System.monotonic_time(:millisecond)
    {last, refused} = Map.get(state.full_warned, issuer_id, {nil, 0})

    if is_nil(last) or now - last >= @full_warning_ms do
      Logger.warning(
        "[IntrospectionCache] issuer #{issuer_id}: #{@max_in_flight_per_issuer} calls " <>
          "in flight, a token is refused without one (#{refused} more refused since " <>
          "the last warning)"
      )

      put_in(state.full_warned[issuer_id], {now, 0})
    else
      put_in(state.full_warned[issuer_id], {last, refused + 1})
    end
  end

  defp start_call(state, issuer, token, key, from) do
    # Not linked: a call that crashes arrives as `:DOWN` and fails that
    # token's waiters, not this process and its table.
    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        {answer, health} = ask(issuer, token)
        {key, answer, health}
      end)

    %{
      state
      | calls: Map.put(state.calls, key, {task.ref, [from], issuer}),
        refs: Map.put(state.refs, task.ref, key),
        in_flight: Map.update(state.in_flight, cache_id(issuer), 1, &(&1 + 1))
    }
  end

  # The call of `ref` is over: its waiters, and the state without it.
  defp finish_call(state, ref) do
    {key, refs} = Map.pop(state.refs, ref)
    {{_ref, waiters, issuer}, calls} = Map.pop(state.calls, key)

    cache_id = cache_id(issuer)

    in_flight =
      case Map.get(state.in_flight, cache_id, 1) do
        n when n <= 1 -> Map.delete(state.in_flight, cache_id)
        n -> Map.put(state.in_flight, cache_id, n - 1)
      end

    {key, waiters, issuer, %{state | calls: calls, refs: refs, in_flight: in_flight}}
  end

  @impl true
  def handle_info({ref, {_key, answer, health}}, state)
      when is_reference(ref) and is_map_key(state.refs, ref) do
    Process.demonitor(ref, [:flush])
    {key, waiters, issuer, state} = finish_call(state, ref)
    keep(key, issuer, answer)
    count_failure(issuer, health)
    Enum.each(waiters, &GenServer.reply(&1, answer))
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.refs, ref) do
    {_key, waiters, issuer, state} = finish_call(state, ref)

    Logger.error(
      "[IntrospectionCache] call to issuer #{issuer.id}'s endpoint crashed: #{inspect(reason)}"
    )

    answer = {:unavailable, "the introspection call failed"}
    count_failure(issuer, :down)
    Enum.each(waiters, &GenServer.reply(&1, answer))
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp keep(key, issuer, answer) do
    case ttl_ms(issuer, answer) do
      ttl when is_integer(ttl) and ttl > 0 ->
        if room?(),
          do: :ets.insert(@table, {key, answer, System.monotonic_time(:millisecond) + ttl})

      _ ->
        :ok
    end
  end

  # A call that found the endpoint down (`health` :down: no answer, a 5xx or
  # a 429, the proxy's credentials for it unusable) adds one to the
  # issuer's failures in a row and, at @breaker_failures, stops its calls
  # for @breaker_open_ms. Any other answer, a 4xx or a body that is no RFC
  # 7662 answer included, resets them: those follow from the token a
  # client sent, and must not let one client stop the calls for every
  # other. A call that ends while the breaker is open, one that was in
  # flight when it opened, changes nothing: it would otherwise close it.
  defp count_failure(issuer, :down) do
    key = {cache_id(issuer), :failures}
    now = System.monotonic_time(:millisecond)

    failures =
      case :ets.lookup(@table, key) do
        [{^key, _failures, open_until}] when is_integer(open_until) and open_until > now -> nil
        [{^key, failures, _open_until}] -> failures + 1
        _ -> 1
      end

    cond do
      is_nil(failures) -> true
      failures >= @breaker_failures -> open_breaker(issuer, key, failures, now)
      # :closed, not a time: monotonic time can be negative.
      true -> :ets.insert(@table, {key, failures, :closed})
    end
  end

  defp count_failure(issuer, :up), do: :ets.delete(@table, {cache_id(issuer), :failures})

  defp open_breaker(issuer, key, failures, now) do
    Logger.error(
      "[IntrospectionCache] issuer #{issuer.id}: #{failures} failed calls in a row, " <>
        "not asked for #{@breaker_open_ms} ms"
    )

    :ets.insert(@table, {key, 0, now + @breaker_open_ms})
  end

  defp ttl_ms(_issuer, :inactive), do: @inactive_ms
  defp ttl_ms(_issuer, {:unavailable, _detail}), do: 0

  defp ttl_ms(issuer, {:active, claims}) do
    configured = issuer.introspection_cache_s * 1000

    case claims["exp"] do
      exp when is_number(exp) ->
        min(configured, trunc(exp * 1000) - System.system_time(:millisecond))

      _ ->
        configured
    end
  end

  # Under the cap, or brought under it by dropping what is expired and then
  # what is inactive.
  defp room? do
    if :ets.info(@table, :size) < @max_entries do
      true
    else
      now = System.monotonic_time(:millisecond)
      :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
      :ets.match_delete(@table, {:_, :inactive, :_})
      :ets.info(@table, :size) < @max_entries
    end
  end

  defp ask(issuer, token) do
    case TestHook.client_credentials(issuer.tenant_id, issuer.introspection_auth_profile_id) do
      {:ok, credentials} ->
        post(issuer, token, credentials)

      {:error, detail} ->
        Logger.error(
          "[IntrospectionCache] issuer #{issuer.id}: auth profile " <>
            "#{issuer.introspection_auth_profile_id}: #{detail}"
        )

        {{:unavailable, "the proxy's credentials for the introspection endpoint: #{detail}"},
         :down}
    end
  end

  defp post(issuer, token, credentials) do
    body = URI.encode_query(%{"token" => token, "token_type_hint" => "access_token"})

    headers = [
      {"authorization", "Basic " <> basic(credentials)},
      {"content-type", "application/x-www-form-urlencoded"},
      {"accept", "application/json"}
    ]

    case InternalHttpClient.request("POST", issuer.introspection_url, headers, body,
           tenant_id: issuer.tenant_id,
           trace_id: get_in(issuer, [:simulation, :trace_id]),
           redact_credentials: true,
           timeout: @call_timeout_ms,
           max_body_bytes: @max_body_bytes
         ) do
      {:ok, %{status: 200, body: body}} ->
        {parse(issuer, body), :up}

      {:ok, %{status: status}} ->
        {unavailable(issuer, "the introspection endpoint answered #{status}"), health(status)}

      {:error, reason} ->
        {unavailable(issuer, InternalHttpClient.format_error(reason)), :down}
    end
  end

  # The endpoint is down for a 5xx or a 429; a 4xx is its answer to the
  # token or the request this proxy built from it.
  defp health(status) when status >= 500 or status == 429, do: :down
  defp health(_status), do: :up

  # RFC 7662 §2.1: the client id and secret, each form-encoded, joined.
  defp basic(%{client_id: id, client_secret: secret}),
    do: Base.encode64(URI.encode_www_form(id) <> ":" <> URI.encode_www_form(secret))

  @doc """
  An RFC 7662 answer: `{:active, members}` when `active` is `true`,
  `:inactive` when it is `false`, `{:error, detail}` for anything else.
  """
  @spec parse_answer(binary()) :: {:active, map()} | :inactive | {:error, String.t()}
  def parse_answer(body) do
    case Jason.decode(body) do
      {:ok, %{"active" => true} = claims} -> {:active, claims}
      {:ok, %{"active" => false}} -> :inactive
      {:ok, %{}} -> {:error, "the answer has no active member"}
      _ -> {:error, "the answer is not a JSON object"}
    end
  end

  defp parse(issuer, body) do
    case parse_answer(body) do
      {:error, detail} -> unavailable(issuer, detail)
      answer -> answer
    end
  end

  defp unavailable(issuer, detail) do
    Logger.error(
      "[IntrospectionCache] issuer #{issuer.id} (#{issuer.introspection_url}): #{detail}"
    )

    {:unavailable, detail}
  end

  defp table?, do: :ets.info(@table, :size) != :undefined
end
