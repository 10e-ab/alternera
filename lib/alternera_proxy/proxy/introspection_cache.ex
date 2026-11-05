defmodule AlterneraProxy.Proxy.IntrospectionCache do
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

  A request that misses the cache waits for the call in the codec process,
  which on HTTP/2 holds the connection's other streams for as long.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Proxy.Interceptors.TestHook
  alias AlterneraProxy.Proxy.InternalHttpClient

  @table :proxy_introspection_cache
  @inactive_ms 5_000
  @max_entries 50_000
  @wait_ms 4_000
  @call_timeout_ms 3_500
  @max_body_bytes 64 * 1024

  @typedoc "What a call is made for: the issuer's id, endpoint, auth profile, tenant and cache time."
  @type issuer :: %{
          required(:id) => String.t(),
          required(:tenant_id) => String.t(),
          required(:introspection_url) => String.t(),
          required(:introspection_auth_profile_id) => String.t(),
          required(:introspection_cache_s) => non_neg_integer(),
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
      {answer, expires_at} when expires_at > now -> answer
      _ -> call(issuer, token, key)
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

  @doc "Drops every kept answer."
  @spec clear() :: :ok
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc "The number of answers kept."
  @spec size() :: non_neg_integer()
  def size, do: if(table?(), do: :ets.info(@table, :size), else: 0)

  defp key(issuer, token), do: {issuer.id, :crypto.hash(:sha256, token)}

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

    {:ok, %{calls: %{}}}
  end

  @impl true
  def handle_call({:introspect, issuer, token, key}, from, state) do
    case state.calls do
      %{^key => {ref, waiters, issuer}} ->
        {:noreply, put_in(state.calls[key], {ref, [from | waiters], issuer})}

      _ ->
        # Not linked: a call that crashes arrives as `:DOWN` and fails that
        # token's waiters, not this process and its table.
        task =
          Task.Supervisor.async_nolink(AlterneraProxy.TaskSupervisor, fn ->
            {key, ask(issuer, token)}
          end)

        {:noreply, put_in(state.calls[key], {task.ref, [from], issuer})}
    end
  end

  @impl true
  def handle_info({ref, {key, answer}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {{_ref, waiters, issuer}, calls} = Map.pop(state.calls, key)
    keep(key, issuer, answer)
    Enum.each(waiters, &GenServer.reply(&1, answer))
    {:noreply, %{state | calls: calls}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.calls, fn {_key, {r, _, _}} -> r == ref end) do
      {key, {_ref, waiters, issuer}} ->
        Logger.error(
          "[IntrospectionCache] call to issuer #{issuer.id}'s endpoint crashed: #{inspect(reason)}"
        )

        answer = {:unavailable, "the introspection call failed"}
        Enum.each(waiters, &GenServer.reply(&1, answer))
        {:noreply, %{state | calls: Map.delete(state.calls, key)}}

      nil ->
        {:noreply, state}
    end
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

        {:unavailable, "the proxy's credentials for the introspection endpoint: #{detail}"}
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
           redact_credentials: true,
           timeout: @call_timeout_ms,
           max_body_bytes: @max_body_bytes
         ) do
      {:ok, %{status: 200, body: body}} ->
        parse(issuer, body)

      {:ok, %{status: status}} ->
        unavailable(issuer, "the introspection endpoint answered #{status}")

      {:error, reason} ->
        unavailable(issuer, InternalHttpClient.format_error(reason))
    end
  end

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
