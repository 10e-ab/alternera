defmodule AlterneraProxy.Email.OAuthToken do
  @moduledoc """
  Per-instance cache of the OAuth2 client-credentials access token used to
  authenticate outbound SMTP (AUTH XOAUTH2), fetched from the installation's
  configured token endpoint.

  ## Cache

  Keyed by a hash of `{token_url, client_id, scope, client_secret}` (all four
  installation settings that determine what the token endpoint would return),
  so a settings change invalidates naturally: `fetch/1` with the NEW settings
  simply misses the cache and fetches a fresh token under the new key. It is
  NOT pruned, so every distinct settings tuple this node has ever seen stays
  in the state map for the life of the node — in practice this is one or two
  entries (an admin changing the client secret occasionally), so this is not
  worth the complexity of eviction. `invalidate/0` clears the whole cache
  (there is realistically only ever one "current" entry: this is an
  installation-wide setting, not per-tenant).

  A cached token is refreshed once it is within 60 seconds of the deadline it
  was issued for. The deadline is tracked in MONOTONIC time
  (`System.monotonic_time/1`), computed once at fetch time from the
  response's `expires_in` — never from a wall-clock `DateTime`, so a system
  clock step (NTP correction, VM suspend/resume) can never make a fresh
  token look expired or an expired one look fresh.

  ## Per-instance, not shared

  Each node in a multi-instance deployment keeps its own cache; there is no
  cross-instance coordination. Tokens are cheap to fetch (one HTTP round
  trip) and short-lived, so the alternative — a shared cache, with all the
  invalidation-on-settings-change complexity that implies — buys very little.

  ## Blocking

  `fetch/1` is a single, serialised `GenServer.call/3`: a fetch in progress
  blocks every other caller (including a concurrent `send_test/1` and any
  concurrently-queued mail) until it completes or times out. This is a
  deliberate simplification, not an oversight — outbound mail is rare enough
  on this installation-wide setting that a mailbox-blocking round trip is an
  acceptable cost, and it keeps the retry-with-backoff logic below trivially
  correct (no risk of two concurrent fetches racing to store different
  results for the same key). `@call_timeout` is sized well above the worst
  case (3 attempts × `@receive_timeout` + backoff) so a slow or down token
  endpoint surfaces as a clean timeout rather than a `GenServer.call/3`
  crash.

  ## Errors

  Logged errors never include the client secret or the access token: on a
  non-2xx response only the `error`/`error_description` JSON fields are
  logged (an OAuth2 token endpoint can echo request parameters in an error
  body, so the raw body is never logged), and every other failure logs a
  classification only (timeout, connection refused, etc.), never the raw
  transport-error term, which could in principle wrap request details.

  ## Testing without the network

  `request/2` (this module's own `@callback`) dispatches to a real `Req`
  POST by default, or to `config :alternera_proxy, :oauth_token_requester`
  (a module implementing the same callback) when set — the same "global
  app-env seam" pattern as `AlterneraProxy.Proxy.InternalHttpClient`, and for
  the same reason: this GenServer's calls do not run in the calling test
  process's tree, so a process-dictionary seam (`$callers`) would be
  invisible to it. The setting is unset in every non-test environment.
  """

  use GenServer

  require Logger

  @refresh_margin_seconds 60
  @max_attempts 3
  # Overridable only so the test suite does not sleep three seconds through
  # the retry tests; every other env compiles in the default.
  @backoff_ms Application.compile_env(
                :alternera_proxy,
                [__MODULE__, :backoff_ms],
                [1_000, 2_000]
              )
  @call_timeout 60_000
  @receive_timeout 15_000
  @default_lifetime_seconds 300

  @type settings :: %{
          oauth_token_url: String.t(),
          oauth_client_id: String.t(),
          oauth_scope: String.t() | nil,
          oauth_client_secret: String.t() | nil
        }

  @doc """
  Performs the token endpoint POST. Implemented by this module (a real
  `Req.post/2`) by default; see the moduledoc's "Testing without the
  network" section for the override.
  """
  @callback request(url :: String.t(), form_params :: [{String.t(), String.t()}]) ::
              {:ok, %{status: pos_integer(), body: term()}} | {:error, term()}

  ## ── public API ─────────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns a valid access token for `settings`, fetching (and caching) one if
  the cache is stale, absent, or these settings have never been seen before.
  """
  @spec fetch(settings()) :: {:ok, String.t()} | {:error, term()}
  def fetch(%{} = settings) do
    GenServer.call(__MODULE__, {:fetch, settings}, @call_timeout)
  catch
    :exit, reason ->
      Logger.error("[Email.OAuthToken] fetch call failed: #{inspect(reason)}")
      {:error, :unavailable}
  end

  @doc "Clears the whole token cache. Called after an SMTP AUTH failure so the next send fetches a fresh token."
  @spec invalidate() :: :ok
  def invalidate do
    GenServer.call(__MODULE__, :invalidate, @call_timeout)
  catch
    :exit, reason ->
      Logger.error("[Email.OAuthToken] invalidate call failed: #{inspect(reason)}")
      :ok
  end

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(_opts), do: {:ok, %{cache: %{}}}

  @impl true
  def handle_call({:fetch, settings}, _from, state) do
    key = cache_key(settings)

    case Map.get(state.cache, key) do
      %{token: token} = entry ->
        if fresh?(entry) do
          {:reply, {:ok, token}, state}
        else
          fetch_and_reply(settings, key, state)
        end

      nil ->
        fetch_and_reply(settings, key, state)
    end
  end

  def handle_call(:invalidate, _from, state) do
    {:reply, :ok, %{state | cache: %{}}}
  end

  ## ── fetch + cache ─────────────────────────────────────────────────────

  defp fetch_and_reply(settings, key, state) do
    case do_fetch(settings) do
      {:ok, %{token: token, expires_in: expires_in}} ->
        deadline = System.monotonic_time(:second) + expires_in
        entry = %{token: token, deadline: deadline}
        {:reply, {:ok, token}, %{state | cache: Map.put(state.cache, key, entry)}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp fresh?(%{deadline: deadline}) do
    System.monotonic_time(:second) < deadline - @refresh_margin_seconds
  end

  defp cache_key(settings) do
    :erlang.phash2({
      settings[:oauth_token_url],
      settings[:oauth_client_id],
      settings[:oauth_scope],
      settings[:oauth_client_secret]
    })
  end

  ## ── HTTP round trip (with retry on transport error only) ──────────────

  defp do_fetch(settings), do: attempt(settings, 1)

  defp attempt(settings, attempt_no) do
    params = token_request_params(settings)

    case requester().request(settings.oauth_token_url, params) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        parse_success(body)

      {:ok, %{status: status, body: body}} ->
        Logger.error(
          "[Email.OAuthToken] token endpoint returned HTTP #{status}#{oauth_error_detail(body)}"
        )

        {:error, {:http_error, status}}

      {:error, reason} when attempt_no < @max_attempts ->
        backoff = Enum.at(@backoff_ms, attempt_no - 1)

        Logger.warning(
          "[Email.OAuthToken] token request attempt #{attempt_no}/#{@max_attempts} failed " <>
            "(#{classify(reason)}); retrying in #{backoff}ms"
        )

        Process.sleep(backoff)
        attempt(settings, attempt_no + 1)

      {:error, reason} ->
        Logger.error(
          "[Email.OAuthToken] token request failed after #{attempt_no} attempts: #{classify(reason)}"
        )

        {:error, :transport_error}
    end
  end

  defp token_request_params(settings) do
    [
      {"grant_type", "client_credentials"},
      {"client_id", settings.oauth_client_id || ""},
      {"client_secret", settings.oauth_client_secret || ""}
    ] ++ scope_param(settings[:oauth_scope])
  end

  defp scope_param(nil), do: []
  defp scope_param(""), do: []
  defp scope_param(scope), do: [{"scope", scope}]

  # Never logs the raw `reason` term: a transport error can in principle wrap
  # request details (e.g. a %Req.TransportError{} carrying the connect
  # options), so only a coarse classification is logged.
  defp classify(%{__struct__: mod} = reason) do
    case Map.get(reason, :reason) do
      nil -> inspect(mod)
      inner -> "#{inspect(mod)}: #{inspect(inner)}"
    end
  end

  defp classify(reason) when is_atom(reason), do: inspect(reason)
  defp classify(_reason), do: "transport error"

  defp parse_success(body) when is_map(body) do
    case Map.get(body, "access_token") do
      token when is_binary(token) and token != "" ->
        {:ok, %{token: token, expires_in: expires_in_from(body)}}

      _other ->
        Logger.error("[Email.OAuthToken] token response missing access_token")
        {:error, :missing_access_token}
    end
  end

  defp parse_success(_body) do
    Logger.error("[Email.OAuthToken] token endpoint returned a non-JSON response")
    {:error, :invalid_response}
  end

  defp expires_in_from(%{"expires_in" => seconds}) when is_integer(seconds) and seconds > 0,
    do: seconds

  defp expires_in_from(%{"expires_in" => seconds}) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {n, _rest} when n > 0 -> n
      _other -> @default_lifetime_seconds
    end
  end

  defp expires_in_from(_body), do: @default_lifetime_seconds

  # RFC 6749 error responses carry machine-readable `error` / `error_description`
  # fields — surface them so a 401 says WHY. IdP-authored text, capped so a
  # misbehaving endpoint can't bloat the log; never the raw body (which can
  # echo request parameters, including in principle the client_secret).
  defp oauth_error_detail(body) when is_map(body) do
    case Map.get(body, "error") do
      error when is_binary(error) ->
        description = Map.get(body, "error_description")

        detail =
          if is_binary(description) and description != "",
            do: "#{error}: #{description}",
            else: error

        " (#{String.slice(detail, 0, 200)})"

      _other ->
        ""
    end
  end

  defp oauth_error_detail(_body), do: ""

  defp requester do
    Application.get_env(:alternera_proxy, :oauth_token_requester, __MODULE__)
  end

  @doc false
  def request(url, params) do
    case Req.post(url,
           form: params,
           receive_timeout: @receive_timeout,
           connect_options: [timeout: @receive_timeout],
           retry: false
         ) do
      {:ok, %Req.Response{status: status, body: body}} ->
        {:ok, %{status: status, body: body}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
