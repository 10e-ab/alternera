defmodule Alternera.Proxy.JwksCache do
  @moduledoc """
  The public keys of trusted issuers (`Accounts.TrustedIssuer`), fetched
  from their `jwks_url` and kept per issuer, for `Proxy.JwtSignIn`.

  A key set is read from the ETS table `:proxy_jwks_cache` and fetched again
  after `client_jwks_cache_ttl_ms` (ten minutes by default). A token signed
  by a key the cached set does not name (`kid`) fetches it again at once,
  which is how a provider's key rotation is picked up, but at most once per
  30 seconds per issuer, so tokens with made-up `kid`s
  cannot make the proxy fetch on every request.

  A fetch runs in a task of this server's, and every caller waiting for the
  same issuer's set waits on that one fetch, for up to 5 seconds. It goes out through the local proxy (`InternalHttpClient`),
  attributed to the issuer's tenant, as an auth profile's token fetch does:
  the tenant's outbound rules apply, and the fetch is recorded. A failed
  fetch is logged; the keys fetched before stay in use for up to
  `client_jwks_max_stale_ms` (an hour by default) after the last fetch that
  succeeded, so a key the provider withdrew while its key set URL is down is
  not trusted for ever. With none, or past that, the token is refused, and
  while no keys are held the set is fetched again at most once per 5 seconds
  per issuer, so a failing key set URL is not asked once per token. The first token of an issuer waits for its fetch, which
  on HTTP/2 holds the connection's other streams for as long.

  A simulated request's issuer carries its run (`:simulation`,
  `Simulated.sign_in_at/3`). Its fetch goes out in the run's trace, so the
  run's rules answer it, and the keys are kept for that run alone: a key a
  mock gave out never signs ordinary traffic in (`forget_run/1`).
  """

  use GenServer

  require Logger

  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Settings.Defaults

  @table :proxy_jwks_cache
  @refetch_interval_ms 30_000
  @failed_refetch_interval_ms 5_000
  @wait_ms 5_000
  @fetch_timeout_ms 4_000
  @max_body_bytes 256 * 1024

  @typedoc "What a key set is fetched for: the issuer's id, key set URL and tenant, and the run it belongs to."
  @type issuer :: %{
          required(:id) => String.t(),
          required(:jwks_url) => String.t(),
          required(:tenant_id) => String.t(),
          optional(:simulation) => %{run_id: String.t(), trace_id: String.t() | nil},
          optional(atom()) => term()
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The keys of `issuer`, as `JOSE.JWK`s. `refetch_for_kid`: the token names a
  `kid` the cached set lacks, so fetch again unless that was tried in the
  last #{div(@refetch_interval_ms, 1000)} seconds.
  """
  @spec keys(issuer(), String.t() | nil) :: {:ok, [JOSE.JWK.t()]} | {:error, String.t()}
  def keys(%{jwks_url: url} = issuer, wanted_kid \\ nil) do
    now = System.monotonic_time(:millisecond)

    case lookup(cache_id(issuer)) do
      %{url: ^url, keys: keys, expires_at: expires_at} = entry when expires_at > now ->
        if wanted_kid && not has_kid?(keys, wanted_kid) &&
             entry.attempted_at + @refetch_interval_ms <= now,
           do: fetch(issuer, entry),
           else: {:ok, keys}

      %{url: ^url, keys: [_ | _] = keys} = entry
      when entry.attempted_at + @refetch_interval_ms > now ->
        if fresh_enough?(entry, now),
          do: {:ok, keys},
          else: {:error, "the key set could not be fetched for too long"}

      # No keys after a failed fetch: refused without a new fetch until the
      # back-off passes, or every token naming the issuer would start one.
      %{url: ^url, keys: []} = entry
      when entry.attempted_at + @failed_refetch_interval_ms > now ->
        {:error, "the key set could not be fetched"}

      entry ->
        fetch(issuer, entry)
    end
  end

  @doc false
  # Test seam: a key set as if fetched from `issuer`'s URL just now.
  @spec put_keys(issuer(), [JOSE.JWK.t()]) :: :ok
  def put_keys(issuer, keys) do
    now = System.monotonic_time(:millisecond)

    :ets.insert(
      @table,
      {cache_id(issuer),
       %{
         url: issuer.jwks_url,
         keys: keys,
         fetched_at: now,
         attempted_at: now,
         expires_at: now + 600_000
       }}
    )

    :ok
  end

  @doc "Drops the cached key set of one issuer."
  @spec forget(String.t()) :: :ok
  def forget(issuer_id) do
    if table?(), do: :ets.delete(@table, issuer_id)
    :ok
  end

  @doc "Drops the key sets kept for a simulation run."
  @spec forget_run(String.t()) :: :ok
  def forget_run(run_id) do
    if table?(), do: :ets.match_delete(@table, {{:run, run_id, :_}, :_})
    :ok
  end

  # The issuer, or the issuer as one simulation run knows it.
  defp cache_id(%{simulation: %{run_id: run_id}, id: id}), do: {:run, run_id, id}
  defp cache_id(%{id: id}), do: id

  @doc "Drops every cached key set."
  @spec clear() :: :ok
  def clear do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Parses a JSON Web Key Set document into the keys that can verify a signature."
  @spec parse(binary()) :: {:ok, [JOSE.JWK.t()]} | {:error, String.t()}
  def parse(body) do
    case Jason.decode(body) do
      {:ok, %{"keys" => keys}} when is_list(keys) ->
        keys =
          keys
          |> Enum.filter(&signing_key?/1)
          |> Enum.flat_map(&List.wrap(to_jwk(&1)))

        if keys == [], do: {:error, "the key set holds no signing key"}, else: {:ok, keys}

      _ ->
        {:error, "not a JSON Web Key Set"}
    end
  end

  defp signing_key?(%{"kty" => kty} = key),
    do: kty in ["RSA", "EC", "OKP"] and Map.get(key, "use", "sig") == "sig"

  defp signing_key?(_key), do: false

  defp to_jwk(map) do
    JOSE.JWK.from_map(map)
  rescue
    _ -> nil
  end

  defp has_kid?(keys, kid), do: Enum.any?(keys, &(kid_of(&1) == kid))

  @doc false
  def kid_of(jwk) do
    {_modules, fields} = JOSE.JWK.to_map(jwk)
    fields["kid"]
  end

  defp lookup(id) do
    case table?() && :ets.lookup(@table, id) do
      [{^id, entry}] -> entry
      _ -> nil
    end
  end

  defp fetch(issuer, entry) do
    GenServer.call(__MODULE__, {:fetch, issuer}, @wait_ms)
  catch
    :exit, {:timeout, _} ->
      Logger.warning(
        "[JwksCache] key set of issuer #{issuer.id} not fetched within #{@wait_ms} ms"
      )

      stale_or(entry, "the key set could not be fetched in time")

    :exit, reason ->
      Logger.error("[JwksCache] key set of issuer #{issuer.id} not fetched: #{inspect(reason)}")
      stale_or(entry, "the key set could not be fetched")
  end

  defp stale_or(%{keys: [_ | _] = keys} = entry, detail) do
    if fresh_enough?(entry, System.monotonic_time(:millisecond)),
      do: {:ok, keys},
      else: {:error, detail}
  end

  defp stale_or(_entry, detail), do: {:error, detail}

  # Whether keys last fetched at `fetched_at` may still be used.
  defp fresh_enough?(%{fetched_at: fetched_at}, now) when is_integer(fetched_at),
    do: now - fetched_at <= Defaults.client_jwks_max_stale_ms()

  defp fresh_enough?(_entry, _now), do: false

  # ── server ─────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    if not table?(),
      do: :ets.new(@table, [:set, :public, :named_table, {:read_concurrency, true}])

    # fetching: {cache id, URL} => {task ref, waiters, issuer}.
    {:ok, %{fetching: %{}}}
  end

  @impl true
  def handle_call({:fetch, issuer}, from, state) do
    key = {cache_id(issuer), issuer.jwks_url}

    case state.fetching do
      %{^key => {ref, waiters, issuer}} ->
        {:noreply, put_in(state.fetching[key], {ref, [from | waiters], issuer})}

      _ ->
        # Not linked: a fetch that crashes arrives as `:DOWN` and fails that
        # issuer's waiters, not this process and its table.
        task =
          Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
            {key, do_fetch(issuer)}
          end)

        {:noreply, put_in(state.fetching[key], {task.ref, [from], issuer})}
    end
  end

  @impl true
  def handle_info({ref, {key, result}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {{_ref, waiters, issuer}, fetching} = Map.pop(state.fetching, key)
    reply = store(issuer, result)
    Enum.each(waiters, &GenServer.reply(&1, reply))
    {:noreply, %{state | fetching: fetching}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.fetching, fn {_key, {r, _waiters, _issuer}} -> r == ref end) do
      {key, {_ref, waiters, issuer}} ->
        Logger.error(
          "[JwksCache] fetch of issuer #{issuer.id}'s key set crashed: #{inspect(reason)}"
        )

        reply = store(issuer, {:error, "the key set fetch failed"})
        Enum.each(waiters, &GenServer.reply(&1, reply))
        {:noreply, %{state | fetching: Map.delete(state.fetching, key)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp store(issuer, result) do
    now = System.monotonic_time(:millisecond)
    previous = lookup(cache_id(issuer))

    case result do
      {:ok, keys} ->
        :ets.insert(
          @table,
          {cache_id(issuer),
           %{
             url: issuer.jwks_url,
             keys: keys,
             fetched_at: now,
             attempted_at: now,
             expires_at: now + Defaults.client_jwks_cache_ttl_ms()
           }}
        )

        {:ok, keys}

      {:error, detail} ->
        Logger.error("[JwksCache] key set of issuer #{issuer.id} (#{issuer.jwks_url}): #{detail}")

        # The keys fetched before, kept only while they are fresh enough:
        # past that a withdrawn key would be trusted for as long as the
        # provider stays unreachable.
        {kept, fetched_at} =
          case previous do
            %{url: url, keys: keys, fetched_at: fetched_at} = entry when url == issuer.jwks_url ->
              if fresh_enough?(entry, now), do: {keys, fetched_at}, else: {[], fetched_at}

            _ ->
              {[], nil}
          end

        if kept == [] and fetched_at != nil,
          do:
            Logger.error(
              "[JwksCache] key set of issuer #{issuer.id} last fetched over " <>
                "#{div(Defaults.client_jwks_max_stale_ms(), 1000)} s ago: its tokens are refused"
            )

        :ets.insert(
          @table,
          {cache_id(issuer),
           %{
             url: issuer.jwks_url,
             keys: kept,
             fetched_at: fetched_at,
             attempted_at: now,
             expires_at: now
           }}
        )

        if kept == [], do: {:error, detail}, else: {:ok, kept}
    end
  end

  defp do_fetch(issuer) do
    case InternalHttpClient.request(
           "GET",
           issuer.jwks_url,
           [{"accept", "application/json, application/jwk-set+json"}],
           nil,
           tenant_id: issuer.tenant_id,
           trace_id: get_in(issuer, [:simulation, :trace_id]),
           timeout: @fetch_timeout_ms,
           max_body_bytes: @max_body_bytes
         ) do
      {:ok, %{status: 200, body: body}} -> parse(body)
      {:ok, %{status: status}} -> {:error, "the key set URL answered #{status}"}
      {:error, reason} -> {:error, InternalHttpClient.format_error(reason)}
    end
  end

  defp table?, do: :ets.info(@table, :size) != :undefined
end
