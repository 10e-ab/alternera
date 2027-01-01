defmodule Alternera.Proxy.Authenticator do
  @moduledoc """
  Handles proxy authentication with caching for performance.
  Supports both HTTP Basic Authentication (RFC 7617) and IP-based authentication.
  Credentials live on `Client`, scoped to a tenant.

  ## Test Isolation

  For async tests, each test can use its own isolated cache tables:

      setup do
        Authenticator.start_test_instance(self())
        :ok
      end

  This creates private ETS tables for the test process.
  """

  require Logger
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.SignInMethods
  alias Alternera.Accounts.Tenant
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.ApiKeySignIn
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ClientGroups
  alias Alternera.Proxy.ClientIdentityToken
  alias Alternera.Proxy.ClientNetworks
  alias Alternera.Proxy.GrantedClients
  alias Alternera.Proxy.InternalAuth
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Settings.Defaults

  defp cache_ttl_ms, do: Defaults.auth_cache_ttl_ms()

  # Default table names
  @default_auth_table :proxy_auth_cache
  @default_ip_table :proxy_ip_cache

  # Process dictionary keys for test isolation
  @pdict_auth_table_key :authenticator_auth_table
  @pdict_ip_table_key :authenticator_ip_table

  @doc """
  The auth cache this process reads: the named application-wide table, or —
  inside a test that called `start_test_instance/1` — the reference of that
  test's own unnamed table. Both work with every `:ets` function except
  `:ets.whereis/1`, which insists on a name.
  """
  def auth_table_name do
    Process.get(@pdict_auth_table_key, @default_auth_table)
  end

  @doc """
  The IP cache this process reads; see `auth_table_name/0` for the two shapes
  this returns.
  """
  def ip_table_name do
    Process.get(@pdict_ip_table_key, @default_ip_table)
  end

  @doc """
  Start isolated cache tables for a test process.
  Sets up process dictionary so all calls from this process use the isolated tables.
  Returns :ok.
  """
  def start_test_instance(test_pid) when is_pid(test_pid) do
    # Unnamed tables: the reference IS the identity. The names used to be atoms
    # built from `phash2({test_pid, monotonic_time})`, which minted two atoms
    # per test and could collide with a table a live test still owned. The atom
    # passed to `:ets.new/2` without `:named_table` is only a label, so nothing
    # is registered and no atom is created.
    auth_table = :ets.new(@default_auth_table, [:set, :public, {:read_concurrency, true}])
    ip_table = :ets.new(@default_ip_table, [:set, :public, {:read_concurrency, true}])

    Process.put(@pdict_auth_table_key, auth_table)
    Process.put(@pdict_ip_table_key, ip_table)

    :ok
  end

  @doc """
  Initialize the ETS cache tables for authentication.
  Should be called during application startup.
  """
  def init_cache do
    auth_table = auth_table_name()
    ip_table = ip_table_name()

    # A test's tables are references and already exist; the `is_atom/1` clause
    # of create_named_table/1 leaves them alone.
    create_named_table(auth_table)
    create_named_table(ip_table)
    ClientGroups.init_cache()
    GrantedClients.init_cache()
    ApiKeySignIn.init_cache()
    ClientNetworks.init_cache()
    JwtSignIn.init_cache()
    ClientIdentityToken.init_cache()
    SignInCopy.init_cache()
    RequestEnvironment.init_cache()

    # Don't pre-load IP addresses during init - they'll be loaded on first auth attempt
    # This avoids trying to access the Repo before it's started

    :ok
  end

  defp create_named_table(name) when is_atom(name) do
    unless table_exists?(name) do
      :ets.new(name, [:set, :public, :named_table, {:read_concurrency, true}])
    end

    :ok
  end

  defp create_named_table(_table), do: :ok

  # Existence check that accepts both shapes a table value can take — the
  # application-wide name and a test instance's reference. `:ets.whereis/1`
  # raises on the latter; `:ets.info/2` answers `:undefined` for either kind of
  # table that is not there.
  defp table_exists?(table), do: :ets.info(table, :size) != :undefined

  @doc """
  Authenticate a request using either IP address or Proxy-Authorization header.
  Returns {:ok, client_id, auth_info} if authenticated, {:error, reason} otherwise.

  A presented `Proxy-Authorization` header is evaluated before the source
  address: it names the user, and the address counts only as evidence for
  that user. A header that does not verify fails the request; the address
  does not stand in for it. Without a header the address alone decides.
  auth_info is a map with :method ("ip", "basic", or "both"), :ip (if IP auth was used),
  :tenant_id, :display_name, and :client_id (same value as the tuple's second
  element — carried in the map so downstream consumers that only thread auth_info
  can attribute without a parallel positional parameter).
  """
  def authenticate(headers, client_ip \\ nil) do
    start_time = System.monotonic_time(:microsecond)

    result =
      headers
      |> do_authenticate(client_ip)
      |> within_networks(client_ip)

    duration = System.monotonic_time(:microsecond) - start_time

    :telemetry.execute(
      [:alternera, :hot_path, :authentication],
      %{duration: duration},
      %{
        success: match?({:ok, _, _}, result),
        method: extract_auth_method(result),
        tenant_id: extract_tenant_id(result)
      }
    )

    result
  end

  defp do_authenticate(headers, client_ip) do
    # An internal single-use token (Replay/Probe executor looping back through
    # the proxy) wins over IP/basic auth: it names the exact tenant whose
    # exchange is being replayed, which loopback IP attribution can't. Only
    # honored on a loopback connection — the token must never let a remote
    # client assume a tenant. The one exception is the token of a simulation
    # run that load nodes send for, good from their addresses too
    # (`InternalAuth.consume/2`). A present-but-invalid token falls through to
    # normal auth (which will reject the `Internal` scheme).
    case maybe_internal_token_auth(headers, client_ip) do
      {:ok, _client_id, _info} = ok ->
        ok

      :not_internal ->
        do_ip_or_basic_authenticate(headers, client_ip)
    end
  end

  defp do_ip_or_basic_authenticate(headers, client_ip) do
    ip_auth_result = if client_ip, do: authenticate_by_ip(client_ip), else: {:error, :no_ip}

    case get_proxy_authorization(headers) do
      nil -> handle_ip_auth_result(ip_auth_result, headers)
      _presented -> authenticate_presented_credential(headers, ip_auth_result, client_ip)
    end
  end

  # An address is ambient evidence: every client behind it presents it, and
  # whoever registered it first owns it. Evaluated first, it let the user
  # that claimed an address take every request from it, including those of
  # clients that presented another user's valid credential, in another
  # tenant. So a presented credential names the user, the way the relay
  # channel has always read one (`SecureIngress.resolve_password_channel/2`):
  #
  #   * it verifies, and the address is that user's own: the result is what
  #     the address-first order gave (`"ip"` under :any, `"both"` under :all);
  #   * it verifies, and the address is unregistered or another user's: the
  #     address is no evidence for this user, and the user's policy is
  #     evaluated on the password alone;
  #   * it does not verify (wrong password, unknown user, a scheme other
  #     than Basic): refused. Falling back to the address would hand a
  #     client that mistyped its credential to whoever registered its
  #     address.
  defp authenticate_presented_credential(headers, ip_auth_result, client_ip) do
    case try_basic_auth(headers, client_ip) do
      {:ok, client_id, _tenant_id, _display_name, _mock_version, _spy_version, _methods, _match} =
          credential ->
        case ip_auth_result do
          {:ok, ^client_id, ip, _methods_match, _tenant_id, _display_name, _mock_version,
           _spy_version} ->
            own_address_auth(credential, ip)

          _ ->
            handle_basic_only_auth(credential, ip_auth_result)
        end

      {:error, _reason} = refused ->
        handle_basic_only_auth(refused, ip_auth_result)
    end
  end

  # Both the credential and the address belong to this user, so every
  # method but a client certificate has passed.
  defp own_address_auth(
         {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match},
         ip
       ) do
    granted = fn method ->
      {:ok, client_id,
       %{
         method: method,
         ip: ip,
         tenant_id: tenant_id,
         display_name: display_name,
         client_id: client_id,
         mock_version: mock_version,
         spy_version: spy_version
       }}
    end

    cond do
      match == :any ->
        granted.("ip")

      :client_cert in methods ->
        Logger.warning(
          "Authentication failed - client #{client_id} requires a client certificate " <>
            "(auth_match :all) which this connection did not present"
        )

        {:error, :authentication_failed}

      true ->
        granted.("both")
    end
  end

  # The second layer over a password or a reserved address: a user with
  # allowed networks (`Proxy.ClientNetworks`) is refused from any other
  # address. The forward door answers it as it answers every refusal (407,
  # counted against the address), since it has no response that says a
  # credential was right but its place was wrong. The proxy's own internal
  # token names no client and is not checked.
  defp within_networks({:ok, client_id, _info} = result, client_ip)
       when is_binary(client_id) do
    case ClientNetworks.check(client_id, client_ip) do
      :ok ->
        result

      {:error, detail} ->
        Logger.warning("Authentication failed - client #{client_id}: #{detail}")
        {:error, :source_not_allowed}

      {:unavailable, detail} ->
        Logger.warning("Authentication failed - client #{client_id}: #{detail}")
        {:error, :authentication_unavailable}
    end
  end

  defp within_networks(result, _client_ip), do: result

  defp extract_auth_method({:ok, _, %{method: method}}), do: method
  defp extract_auth_method(_), do: nil

  defp extract_tenant_id({:ok, _, %{tenant_id: tenant_id}}), do: tenant_id
  defp extract_tenant_id(_), do: nil

  # IP evidence resolved to a user. The IP cache only contains users whose
  # auth_methods include :ip (filtered at load), so the IP method itself has
  # passed — what remains is the user's auth_match policy over the OTHER
  # selected methods.
  defp handle_ip_auth_result(
         {:ok, client_id, ip, {methods, match}, tenant_id, display_name, mock_version,
          spy_version},
         _headers
       ) do
    cond do
      match == :any or methods == [:ip] ->
        {:ok, client_id,
         %{
           method: "ip",
           ip: ip,
           tenant_id: tenant_id,
           display_name: display_name,
           client_id: client_id,
           mock_version: mock_version,
           spy_version: spy_version
         }}

      :client_cert in methods ->
        # auth_match :all with :client_cert selected can only ever be
        # satisfied on the TLS-to-proxy leg (where the cert-leg dispatcher
        # enforces the non-cert extras itself and never consults this
        # path). Here — plain leg or certless TLS leg — it must fail.
        Logger.warning(
          "Authentication failed - client #{client_id} requires a client certificate " <>
            "(auth_match :all) which this connection did not present"
        )

        {:error, :authentication_failed}

      true ->
        # :all over {password, ip}: IP passed, but the credentials are owed
        # and this request presented none (a presented credential takes
        # `authenticate_presented_credential/2` instead).
        Logger.warning(
          "Authentication failed - client #{client_id} requires credentials as well " <>
            "as its address (auth_match :all) and the request presented none"
        )

        {:error, :authentication_failed}
    end
  end

  defp handle_ip_auth_result(ip_auth_result, headers) do
    # No credential was presented: nothing is verified, so no address.
    basic_auth_result = try_basic_auth(headers, nil)
    handle_basic_only_auth(basic_auth_result, ip_auth_result)
  end

  defp try_basic_auth(headers, client_ip) do
    case get_proxy_authorization(headers) do
      nil -> {:error, :no_auth_header}
      auth_header -> authenticate_with_header(auth_header, client_ip)
    end
  end

  defp handle_basic_only_auth(
         {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match},
         _ip_auth_result
       ) do
    # Credential verification already required :password in methods; what
    # remains is the auth_match policy over the OTHER selected methods.
    # We are on the basic-only path, so IP evidence has already failed.
    cond do
      match == :any or methods == [:password] ->
        {:ok, client_id,
         %{
           method: "basic",
           ip: nil,
           tenant_id: tenant_id,
           display_name: display_name,
           client_id: client_id,
           mock_version: mock_version,
           spy_version: spy_version
         }}

      :client_cert in methods ->
        Logger.warning(
          "Authentication failed - client #{client_id} requires a client certificate " <>
            "(auth_match :all) which this connection did not present"
        )

        {:error, :authentication_failed}

      true ->
        {:error, :ip_auth_required}
    end
  end

  defp handle_basic_only_auth(basic_auth_result, ip_auth_result) do
    Logger.warning(
      "Authentication failed - no valid credentials found (IP auth: #{inspect(ip_auth_result)}, Basic auth: #{inspect(basic_auth_result)})"
    )

    # A credential the proxy could not look up keeps saying so, so that the
    # refusal is not counted against the address (`AuthRateLimiter.record_failure/2`),
    # and so does one it did not look at (`AuthRateLimiter.check_password/2`).
    case basic_auth_result do
      {:error, reason} = unchecked when reason in [:authentication_unavailable, :rate_limited] ->
        unchecked

      _refused ->
        {:error, :authentication_failed}
    end
  end

  @doc """
  Whether `client_ip` is on `client_id`'s active IP allowlist (via the
  IP cache). Used by the secure-ingress cert leg to enforce the `:ip`
  member of an `auth_match: :all` method set at handshake time — the
  user's overall policy is NOT re-evaluated here (the cert method is
  already satisfied by the caller).
  """
  def ip_matches_user?(client_ip, client_id) do
    case authenticate_by_ip(client_ip) do
      {:ok, ^client_id, _ip, _methods_match, _tenant_id, _display_name, _mock_version,
       _spy_version} ->
        true

      _ ->
        false
    end
  end

  @doc """
  The client that reserved the address `client_ip` (a string), from
  the IP cache, which holds only users with `:ip` among their methods:
  who a reverse site that accepts the client address signs a client in as
  (`Proxy.ReverseSignIn`), which applies the user's own policy; nil when
  no user reserved the address.
  """
  @spec reserved_address_user(String.t() | nil) ::
          %{client_id: String.t(), tenant_id: String.t(), display_name: String.t() | nil}
          | nil
  def reserved_address_user(client_ip) when is_binary(client_ip) do
    case authenticate_by_ip(client_ip) do
      {:ok, client_id, _ip, _methods_match, tenant_id, display_name, _mock_version, _spy_version} ->
        %{client_id: client_id, tenant_id: tenant_id, display_name: display_name}

      _ ->
        nil
    end
  end

  def reserved_address_user(_client_ip), do: nil

  @doc """
  Resolve `Proxy-Authorization` basic credentials to a client WITHOUT
  applying the user's auth_match policy. Used by the secure-ingress cert
  leg to enforce the `:password` member of an `auth_match: :all` method
  set — the cert method is already satisfied, so running the full
  `authenticate/2` policy (which cannot see certs) would wrongly fail.

  Credential verification itself still requires `:password` to be one of
  the user's methods (a user without the password method has no usable
  password). `client_ip` is the address the password came from, whose
  checks are held to its failures left (`AuthRateLimiter.check_password/2`).
  """
  def resolve_password_credentials(headers, client_ip) do
    case try_basic_auth(headers, client_ip) do
      {:ok, client_id, _tenant_id, _display_name, _mock_version, _spy_version, _methods, _match} ->
        {:ok, client_id}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Resolve `Proxy-Authorization` basic credentials to the user's FULL
  identity — tenant, display name, versions, and the `auth_methods` /
  `auth_match` policy — WITHOUT applying that policy.

  Used by the secure-ingress `rpsr/1` channel auth (feature 030, D13) for
  its credential-FIRST evaluation on no-cert connections: the client
  enforces the named user's policy itself (with the certificate absent and
  the observed peer address as IP evidence). `authenticate/2` reads a
  presented credential the same way, before the address, but applies the
  policy itself and has no place for the channel's own refusals.

  Like `resolve_password_credentials/2`, verification requires `:password`
  among the user's methods (a user without it has no usable password).
  """
  def resolve_credential_identity(headers, client_ip) do
    case try_basic_auth(headers, client_ip) do
      {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match} ->
        {:ok,
         %{
           client_id: client_id,
           tenant_id: tenant_id,
           display_name: display_name,
           mock_version: mock_version,
           spy_version: spy_version,
           auth_methods: methods,
           auth_match: match
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Build a 407 Proxy Authentication Required response.
  """
  def build_auth_required_response do
    """
    HTTP/1.1 407 Proxy Authentication Required\r
    Proxy-Authenticate: Basic realm="Alternera"\r
    Content-Type: text/plain\r
    Content-Length: 29\r
    Connection: close\r
    \r
    Proxy authentication required
    """
  end

  # Private functions

  defp get_proxy_authorization(headers) do
    # The names are lower case where the streaming doors parsed the head, and
    # as the client spelled them on a plain-leg CONNECT.
    Map.get(headers, "proxy-authorization") ||
      Enum.find_value(headers, fn {name, value} ->
        if HeaderUtils.lower?(name, "proxy-authorization"), do: value
      end)
  end

  # Returns {:ok, client_id, auth_info} for a valid internal token on a
  # loopback connection (or a run's from its load nodes), or :not_internal
  # otherwise (no token, not loopback, or the token is unknown/spent/expired
  # — `InternalAuth.consume/2` is single-use, so this also enforces
  # one-request-per-token).
  defp maybe_internal_token_auth(headers, client_ip) do
    with token when is_binary(token) <- internal_token(headers),
         {:ok, %{tenant_id: tenant_id, record_exchange: record_exchange} = payload} <-
           InternalAuth.consume(token, if(loopback?(client_ip), do: :local, else: client_ip)) do
      {:ok, nil,
       %{
         method: "internal",
         ip: client_ip,
         tenant_id: tenant_id,
         display_name: "Internal",
         client_id: nil,
         # Threaded into the recording ctx so the caller can opt the replay
         # out of being persisted as a new exchange.
         record_exchange: record_exchange,
         # An auth-profile token fetch: `Streaming.Recording` redacts the
         # credentials it carries before the row is stored.
         redact_credentials: Map.get(payload, :redact_credentials, false),
         # The trace the sender records the request in (`Proxy.TraceContext`):
         # the door takes it ahead of the request's own `traceparent`.
         trace_id: Map.get(payload, :trace_id),
         # An auth-profile token fetch names the token it fetches: a
         # pipeline call that needs that token fails rather than wait for
         # this request (`Plugins.Request`).
         token_fetch: Map.get(payload, :token_fetch),
         # One of the assistant's own model calls (`Alternera.AssistantTraffic`):
         # only its token can say so, never a header.
         assistant_traffic: Map.get(payload, :assistant_traffic) == true,
         # The environment a replay chose to run in (`ReplayExecutor`):
         # `RequestEnvironment.put/2` takes it over the site's, licence
         # permitting. Nil when the sender chose none.
         chosen_environment: Map.get(payload, :environment),
         # A simulation run's login, good for that run's requests alone
         # (`Simulated.outside_run?/2`).
         run_login: Map.get(payload, :run_id),
         # Who is told what the request's pipelines redact (`InternalHttpClient`).
         redaction_to: Map.get(payload, :redaction_to),
         mock_version: nil,
         spy_version: nil
       }}
    else
      _ -> :not_internal
    end
  end

  defp internal_token(headers) do
    case get_proxy_authorization(headers) do
      auth when is_binary(auth) ->
        case String.split(auth, " ", parts: 2) do
          [scheme, token] ->
            if HeaderUtils.lower?(scheme, "internal"), do: String.trim(token), else: nil

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  # Strictly anchored, with each octet bounded to 0–255 and no leading zeros, so
  # a hostile/garbage client_ip string ("127.0.0.1.evil.com", "127.0.0.1 ",
  # "127.999.0.1", or octal-looking "127.01.0.1") can never be treated as
  # loopback. `client_ip` is produced by `:inet.ntoa/1` (the real socket peer),
  # so it's always a clean dotted-quad in practice — this is defense in depth.
  @loopback_v4 ~r/\A127(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}\z/

  defp loopback?(ip) when is_binary(ip) do
    ip in ["::1", "::ffff:127.0.0.1"] or Regex.match?(@loopback_v4, ip)
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false

  defp authenticate_with_header(auth_header, client_ip) do
    with {:ok, credentials} <- parse_basic_auth(auth_header),
         {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match} <-
           verify_credentials(credentials, client_ip) do
      {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match}
    else
      error -> error
    end
  end

  defp parse_basic_auth(auth_header) do
    case String.split(auth_header, " ", parts: 2) do
      ["Basic", encoded] ->
        case Base.decode64(encoded) do
          {:ok, decoded} ->
            case String.split(decoded, ":", parts: 2) do
              [username, password] ->
                {:ok, {username, password}}

              _ ->
                {:error, :invalid_credentials}
            end

          _ ->
            {:error, :invalid_base64}
        end

      _ ->
        {:error, :invalid_auth_scheme}
    end
  end

  defp verify_credentials({username, password} = credentials, client_ip) do
    # Check cache first
    cache_key = {username, hash_for_cache(password)}

    with :miss <- verify_from_cache(username, cache_key) do
      AuthRateLimiter.check_password(client_ip, fn ->
        # Another connection may have verified the same password while this
        # one waited its turn.
        with :miss <- verify_from_cache(username, cache_key),
             do: verify_uncached(credentials, cache_key)
      end)
    end
  end

  defp verify_from_cache(username, cache_key) do
    case check_cache(cache_key) do
      {:ok,
       {client_id, tenant_id, display_name, mock_version, spy_version, methods, match, checked}} ->
        # The cache holds the (expensive) Bcrypt verification, never the
        # user's continued right to authenticate: revocation must take
        # effect immediately, including on nodes whose local cache the
        # write-hook invalidation never reached (no clustering — see
        # invalidate_client_cache/1). So the client's row is read on every
        # hit: whether it is active, how it may sign in, and whether its
        # password is still the one that was verified.
        case client_status(client_id) do
          {:active, ^checked, methods, match} ->
            Logger.debug("✓ Auth cache HIT for username: #{inspect(username)}")

            {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match}

          {:active, _password, _methods, _match} ->
            Logger.info(
              "The password of client #{client_id}, or how it may sign in, changed since it was " <>
                "verified here — dropping the cache entry"
            )

            :ets.delete(auth_table_name(), cache_key)
            :miss

          :inactive ->
            Logger.warning(
              "Authentication failed - cached credentials for #{inspect(username)} belong to client " <>
                "#{client_id}, which is no longer active — dropping the cache entry"
            )

            :ets.delete(auth_table_name(), cache_key)
            {:error, :invalid_credentials}

          # The database could not answer. That is NOT evidence of
          # revocation, and treating it as such takes proxy authentication
          # down for the whole outage: the miss path cannot reach the DB
          # either, so every basic-auth connection would 407 until it
          # recovers. Serve the cached entry — it is exactly what the cache
          # is for — and let its TTL bound how long a revocation can lag.
          # Evicting here would also throw away the Bcrypt work, so recovery
          # would arrive with a thundering herd of re-hashes.
          :unknown ->
            {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match}
        end

      :miss ->
        :miss
    end
  end

  defp verify_uncached({username, password}, cache_key) do
    Logger.debug("✗ Auth cache MISS for username: #{inspect(username)} - querying database")

    case verify_from_database(username, password) do
      {:ok,
       {client_id, tenant_id, display_name, mock_version, spy_version, methods, match, _} = row} ->
        update_cache(cache_key, row)

        Logger.debug("✓ Cached credentials for username: #{inspect(username)}")

        {:ok, client_id, tenant_id, display_name, mock_version, spy_version, methods, match}

      error ->
        error
    end
  end

  # THREE states, deliberately — "the user is gone" and "we could not ask"
  # are different facts and the caller acts on them differently. Collapsing
  # them into a boolean made a database blip indistinguishable from a
  # revocation, which is the difference between a stale cache entry living
  # out its TTL and every cached credential in the installation being
  # refused at once.
  @spec client_status(binary()) ::
          {:active, binary() | nil, [atom()], atom()} | :inactive | :unknown
  defp client_status(client_id) do
    import Ecto.Query

    # A plain Ecto query, not an Ash read: it runs on every cache hit, and
    # building the Ash query took more work than the rest of the connection
    # and its request together.
    #
    # `tenant.disabled` rides the same query: a disabled tenant revokes every
    # one of its users' continued right to authenticate, exactly like the user
    # being deactivated. This is also what makes disabling take effect across
    # nodes for cached basic-auth entries — the write-hook invalidation is
    # node-local, but this re-check hits the database on every cached hit.
    query =
      from c in Client,
        join: t in Tenant,
        on: c.tenant_id == t.id,
        where: c.id == ^client_id and c.active == true and t.disabled == false,
        select: map(c, [:password_hash, :auth_methods, :auth_match])

    from_copy = fn -> SignInCopy.active(SignInCopy.client(client_id)) end

    case SignInCopy.read(fn -> Alternera.Repo.one(query) end, from_copy) do
      nil ->
        :inactive

      client ->
        {:active, password_mark(client), SignInMethods.forward(client.auth_methods),
         client.auth_match}
    end
  rescue
    # An unavailable database raises (a pool checkout timeout surfaces as a
    # DBConnection exception). The verdict is unknown, not revoked.
    e ->
      Logger.error(
        "Could not confirm whether client #{client_id} is still active " <>
          "(#{Exception.message(e)}) — serving the cached credential until its TTL expires; " <>
          "a revocation made during this outage will lag by up to that TTL"
      )

      :unknown
  end

  # Which password was verified, without keeping its hash in the cache; nil
  # for a client that may not sign in with one, which matches no entry.
  defp password_mark(client) do
    if :password in client.auth_methods,
      do: :crypto.hash(:sha256, client.password_hash || "")
  end

  defp verify_from_database(username, password) do
    # Bytes PostgreSQL takes in no text value are nobody's username. Looked
    # up, they fail the query, and the refusal passes for an outage, which
    # is not counted against the address.
    if String.valid?(username) and not String.contains?(username, "\0") do
      look_up_and_verify(username, password)
    else
      Bcrypt.no_user_verify()
      Logger.warning("No active client found with username: #{inspect(username)}")
      {:error, :invalid_credentials}
    end
  end

  defp look_up_and_verify(username, password) do
    require Ash.Query

    # Looks the user up by username, with two extra gates folded into the
    # query: the user must be active and their tenant must not be disabled —
    # a disabled tenant's users cannot authenticate by any method.
    from_database = fn ->
      Client
      |> Ash.Query.filter(username == ^username and active == true and tenant.disabled == false)
      |> Ash.read(actor: Alternera.SystemActor.new())
    end

    from_copy = fn ->
      {:ok, List.wrap(SignInCopy.active(SignInCopy.client_by_username(username)))}
    end

    case SignInCopy.read(from_database, from_copy) do
      {:ok, [client | _]} ->
        # A user without the :password method has no usable password —
        # their password_hash is the "not_used" placeholder, which must
        # never verify (previously auth_mode :ip users skipped Bcrypt
        # entirely and any password "verified" here, gated only later).
        if password_verified?(client, password) do
          {:ok,
           {client.id, client.tenant_id, client.display_name, client.mock_version,
            client.spy_version, SignInMethods.forward(client.auth_methods), client.auth_match,
            password_mark(client)}}
        else
          Logger.warning("Invalid password for client: #{inspect(username)}")
          {:error, :invalid_credentials}
        end

      {:ok, []} ->
        Bcrypt.no_user_verify()
        Logger.warning("No active client found with username: #{inspect(username)}")
        {:error, :invalid_credentials}

      {:error, error} ->
        Bcrypt.no_user_verify()

        Logger.error(
          "Could not look up client #{inspect(username)} to verify a password: " <>
            inspect(error)
        )

        # Not a wrong password: the proxy could not check it, and the
        # refusal is not counted against the address
        # (`AuthRateLimiter.record_failure/2`).
        {:error, :authentication_unavailable}
    end
  end

  # Every refusal costs one Bcrypt verification, so that how long a refusal
  # takes does not tell an unknown username, or a user who has no password,
  # from a wrong password. `no_user_verify/0` hashes and answers false.
  defp password_verified?(client, password) do
    if :password in client.auth_methods,
      do: Bcrypt.verify_pass(password, client.password_hash),
      else: Bcrypt.no_user_verify()
  end

  # IP-based authentication functions

  defp authenticate_by_ip(client_ip) do
    # Fast path: direct ETS lookup without any checks
    # Table is created in init_cache/0 during application startup
    ip_table = ip_table_name()

    case :ets.lookup(ip_table, client_ip) do
      [
        {^client_ip, client_id, methods_match, tenant_id, display_name, mock_version, spy_version,
         expiry}
      ] ->
        if System.monotonic_time(:millisecond) < expiry do
          {:ok, client_id, client_ip, methods_match, tenant_id, display_name, mock_version,
           spy_version}
        else
          # Cache expired - refresh and retry
          do_refresh_ip_cache_once()
          retry_ip_lookup(client_ip)
        end

      [] ->
        # Not in cache - try refresh once
        do_refresh_ip_cache_once()
        retry_ip_lookup(client_ip)

      [_other_shape] ->
        # An entry of an older shape (written before a code reload changed
        # the tuple): no entry, and the refresh replaces it.
        :ets.delete(ip_table, client_ip)
        do_refresh_ip_cache_once()
        retry_ip_lookup(client_ip)
    end
  end

  # Separate function for retry to avoid recursion and keep hot path clean
  defp retry_ip_lookup(client_ip) do
    ip_table = ip_table_name()

    case :ets.lookup(ip_table, client_ip) do
      [
        {^client_ip, client_id, methods_match, tenant_id, display_name, mock_version, spy_version,
         _}
      ] ->
        {:ok, client_id, client_ip, methods_match, tenant_id, display_name, mock_version,
         spy_version}

      _none_or_older_shape ->
        {:error, :ip_not_authorized}
    end
  end

  # Atomic refresh with lock to prevent thundering herd
  defp do_refresh_ip_cache_once do
    ip_table = ip_table_name()
    current_time = System.monotonic_time(:millisecond)

    # Check if cache was recently refreshed successfully (not just locked)
    ttl = cache_ttl_ms()

    case :ets.lookup(ip_table, :last_refresh) do
      [{:last_refresh, last_refresh}] when current_time - last_refresh < ttl ->
        # Cache is still valid, no refresh needed
        :ok

      _ ->
        # Cache needs refresh - try to acquire lock
        acquire_refresh_lock_and_refresh(ip_table, current_time)
    end
  end

  defp acquire_refresh_lock_and_refresh(ip_table, current_time) do
    # Try to acquire lock atomically
    if :ets.insert_new(ip_table, {:refresh_lock, current_time}) do
      # We got the lock, do the refresh
      do_refresh_ip_cache()
    else
      # Lock exists - check if it's from a current refresh or a stale previous one
      case :ets.lookup(ip_table, :refresh_lock) do
        [{:refresh_lock, lock_time}] when current_time - lock_time < 5000 ->
          # Lock is recent - someone is actively refreshing, wait for completion
          wait_or_refresh_ip_cache(ip_table, current_time)

        _ ->
          # Lock is stale (>5s old) or gone - try atomic re-acquire.
          # delete + insert_new prevents multiple processes from all forcing a refresh
          # when they see the same stale lock simultaneously.
          :ets.delete(ip_table, :refresh_lock)

          if :ets.insert_new(ip_table, {:refresh_lock, current_time}) do
            do_refresh_ip_cache()
          else
            # Another process won the race — wait for their refresh
            wait_or_refresh_ip_cache(ip_table, current_time)
          end
      end
    end
  end

  @wait_poll_interval_ms 25
  @wait_timeout_ms 500
  @wait_max_iterations div(@wait_timeout_ms, @wait_poll_interval_ms)

  # Wait for an in-progress IP cache refresh to complete, or take over if it stalls.
  # Polls :last_refresh every 25ms for up to 500ms. On timeout, attempts to re-acquire
  # the lock via delete+insert_new. This is not fully atomic — under simultaneous
  # timeouts, more than one process may win and run concurrent refreshes. This is safe
  # (same DB query, idempotent result) but trades extra DB queries for simplicity.
  defp wait_or_refresh_ip_cache(ip_table, wait_start) do
    Enum.reduce_while(1..@wait_max_iterations, :timeout, fn _i, _acc ->
      Process.sleep(@wait_poll_interval_ms)

      if refresh_completed?(ip_table, wait_start) do
        {:halt, :ok}
      else
        now = System.monotonic_time(:millisecond)

        if now - wait_start >= @wait_timeout_ms do
          {:halt, handle_wait_timeout(ip_table, wait_start, now)}
        else
          {:cont, :timeout}
        end
      end
    end)
  end

  defp refresh_completed?(ip_table, since) do
    case :ets.lookup(ip_table, :last_refresh) do
      [{:last_refresh, t}] when t >= since -> true
      _ -> false
    end
  end

  # Timed out waiting — try to re-acquire lock and refresh ourselves.
  # delete+insert_new is not fully atomic, so multiple waiters may win under load.
  # Losers return :ok without waiting — the caller's retry_ip_lookup may still
  # miss if the refresh isn't done yet, which is acceptable (best-effort).
  defp handle_wait_timeout(ip_table, wait_start, now) do
    if refresh_completed?(ip_table, wait_start) do
      :ok
    else
      :ets.delete(ip_table, :refresh_lock)

      if :ets.insert_new(ip_table, {:refresh_lock, now}) do
        do_refresh_ip_cache()
      end

      :ok
    end
  end

  # Called from do_refresh_ip_cache_once with lock protection.
  # Users whose auth_methods do not include :ip are excluded entirely: an
  # allowlisted IP is only auth evidence when the IP method is selected, so
  # such rows must be cache MISSES (falling through to basic auth), not
  # hits that then need per-request filtering.
  defp active_ip_query do
    import Ecto.Query

    from ip in "proxy_ip_addresses",
      join: pu in "clients",
      on: ip.client_id == pu.id,
      join: t in "tenants",
      on: pu.tenant_id == t.id,
      where:
        ip.active == true and pu.active == true and t.disabled == false and
          fragment("? = ANY(?)", "ip", pu.auth_methods),
      select: %{
        ip_address: ip.ip_address,
        client_id: type(ip.client_id, Ecto.UUID),
        client_display_name: pu.display_name,
        client_auth_methods: pu.auth_methods,
        client_auth_match: pu.auth_match,
        tenant_id: type(ip.tenant_id, Ecto.UUID),
        mock_version: pu.mock_version,
        spy_version: pu.spy_version
      }
  end

  # The rows of `query`, or the copy's of the same scope while the database is
  # away (`Proxy.SignInCopy`).
  defp active_ips(query, scope),
    do:
      SignInCopy.read(fn -> Alternera.Repo.all(query) end, fn -> SignInCopy.addresses(scope) end)

  defp insert_ip_entry(ip_table, ip_data, expiry) do
    methods = parse_auth_methods(ip_data.client_auth_methods)
    match = parse_auth_match(ip_data.client_auth_match)

    :ets.insert(
      ip_table,
      {ip_data.ip_address, ip_data.client_id, {methods, match}, ip_data.tenant_id,
       ip_data.client_display_name, ip_data.mock_version, ip_data.spy_version, expiry}
    )
  end

  # Post-invalidation targeted reload: re-resolves one client's active
  # IPs against the committed DB state. Disabled/deleted users simply get no
  # rows, so their entries stay gone. Leaves `:last_refresh` untouched — no
  # false cold start, no full-table reload.
  defp reload_ips_for_client(ip_table, client_id) do
    import Ecto.Query

    query =
      from [ip, _pu] in active_ip_query(),
        where: ip.client_id == type(^client_id, Ecto.UUID)

    expiry = System.monotonic_time(:millisecond) + cache_ttl_ms()

    query
    |> active_ips({:client, client_id})
    |> Enum.each(&insert_ip_entry(ip_table, &1, expiry))

    :ok
  rescue
    e ->
      # Fail closed for this user only: their entries stay deleted (misses
      # return :ip_not_authorized) until the next successful full refresh.
      Logger.error("Failed to reload IP cache for client #{client_id}: #{Exception.message(e)}")

      :ok
  end

  defp do_refresh_ip_cache do
    ip_table = ip_table_name()

    query = active_ip_query()

    # Only true when :last_refresh has never been written (first successful load).
    # Sampled here (inside the lock) rather than passed from the caller so it
    # accurately reflects whether this is truly the first successful cache load.
    #
    # Note: in edge cases (stale-lock/timeout recovery), multiple processes may
    # each see cold_start?=true and call AuthRateLimiter.clear/1 — this is safe
    # because clear/1 is idempotent (just deletes the counter).
    #
    # If DB is down and refresh fails (exception or error tuple), :last_refresh
    # stays absent so this remains cold_start? on retries — but clear/1 is only
    # called inside the success branch, so rate limits are preserved until the
    # DB recovers and a refresh actually succeeds.
    cold_start? = :ets.lookup(ip_table, :last_refresh) == []

    try do
      case active_ips(query, :all) do
        ip_addresses when is_list(ip_addresses) ->
          current_time = System.monotonic_time(:millisecond)
          expiry = current_time + cache_ttl_ms()

          # Clear old IP entries (keep lock and last_refresh markers)
          :ets.match_delete(ip_table, {:_, :_, :_, :_, :_, :_, :_, :_})

          # Add new entries
          Enum.each(ip_addresses, &insert_ip_entry(ip_table, &1, expiry))

          # Update last refresh time (signals to waiting processes that refresh is done)
          :ets.insert(ip_table, {:last_refresh, current_time})
          Logger.info("IP cache refreshed with #{length(ip_addresses)} active IP addresses")

          # On cold-start only, clear AuthRateLimiter for all IPs now in cache.
          # This recovers from race-caused blocks where concurrent connections
          # failed auth before the first cache load completed within this boot.
          # Note: the rate limiter ETS table is already empty on process restart,
          # so this only addresses the window between accepting connections and
          # first successful cache load — not a restart-based bypass vector.
          # We don't clear on routine refreshes to preserve legitimate rate limits.
          # The address's own count only: its /64's count is its neighbours'.
          if cold_start? do
            Enum.each(ip_addresses, fn ip_data ->
              AuthRateLimiter.clear_address(ip_data.ip_address)
            end)
          end

        error ->
          Logger.error("Failed to refresh IP cache: #{inspect(error)}")
      end
    rescue
      e ->
        Logger.error("IP cache refresh crashed: #{Exception.message(e)}")
    after
      # Always release the lock so insert_new works on the next refresh cycle
      :ets.delete(ip_table, :refresh_lock)
    end
  end

  # The raw Ecto query returns auth_methods as a list of strings and
  # auth_match as a string; the resource constraints bound both, so the
  # whitelist below is belt-and-braces (unknown values are dropped/logged,
  # never String.to_atom'd).
  defp parse_auth_methods(methods) when is_list(methods) do
    Enum.flat_map(methods, fn
      "password" ->
        [:password]

      :password ->
        [:password]

      "ip" ->
        [:ip]

      :ip ->
        [:ip]

      "client_cert" ->
        [:client_cert]

      :client_cert ->
        [:client_cert]

      # Methods of the reverse door (`Accounts.SignInMethods`): this door
      # cannot check them, so they take no part in its policy.
      reverse_only when reverse_only in ["api_key", "jwt", :api_key, :jwt] ->
        []

      other ->
        Logger.warning("Unknown auth_method #{inspect(other)} in IP cache load — ignoring")
        []
    end)
  end

  defp parse_auth_methods(_), do: []

  defp parse_auth_match("all"), do: :all
  defp parse_auth_match(:all), do: :all
  defp parse_auth_match(_), do: :any

  # Cache helpers

  defp check_cache(cache_key) do
    auth_table = auth_table_name()

    case :ets.lookup(auth_table, cache_key) do
      [{^cache_key, value, expiry}] ->
        if System.monotonic_time(:millisecond) < expiry do
          case value do
            row when tuple_size(row) == 8 ->
              {:ok, row}

            _ ->
              # Unknown/older cache format (it lacks the policy fields or
              # the password's mark, so it cannot be served) — treat as a
              # miss and re-verify from the DB.
              :miss
          end
        else
          # Expired
          :ets.delete(auth_table, cache_key)
          :miss
        end

      [] ->
        :miss
    end
  end

  defp update_cache(cache_key, value) do
    auth_table = auth_table_name()
    expiry = System.monotonic_time(:millisecond) + cache_ttl_ms()
    :ets.insert(auth_table, {cache_key, value, expiry})
  end

  @doc """
  Drops every IP cache entry along with both refresh markers, so the next IP
  lookup reloads the whole table from the database.

  Blunt by design, and meant for the test-mode reset endpoint
  (`POST /api/test/auth/force-refresh-ip-cache`). Production invalidation is
  per client (`invalidate_client_cache/1`), per tenant
  (`invalidate_tenant_cache/1`) or, for the whole table,
  `refresh_ip_cache/0`: those reload the affected entries and leave
  `:last_refresh` in place. Dropping that marker makes the next refresh a
  cold start, which also clears `AuthRateLimiter` for every IP it loads.

  `:ets.delete_all_objects/1` rather than a match pattern over the entry shape:
  the table holds nothing but entries and those two markers, and a pattern here
  would be one more copy of the tuple shape to drift out of sync — the test
  endpoint's own wipe pattern still had six elements long after the entry grew
  to nine, so it matched nothing at all.
  """
  def clear_ip_cache do
    ip_table = ip_table_name()

    if table_exists?(ip_table) do
      :ets.delete_all_objects(ip_table)
      :ok
    else
      Logger.warning("[Authenticator] clear_ip_cache/0 called before the IP cache existed")
      {:error, :no_ip_cache}
    end
  end

  @doc """
  Reloads one address's cache entry from the committed database state, replacing
  whatever the table held under that key.

  Lets a caller that has just written an allowlist row have it recognised
  immediately, without fabricating an entry: the row decides the client,
  tenant, display name and the mock/spy versions, exactly as a full refresh
  would (`insert_ip_entry/3`). Addresses are globally unique
  (`ProxyIpAddress.identity :unique_ip`), so at most one row can match.

  Returns `{:ok, client_id, tenant_id}`, or `{:error, :not_allowlisted}`
  when the address has no active row for an active client of an enabled
  tenant whose `auth_methods` include `:ip` — in which case any entry the table
  held for it is removed.
  """
  def reload_ip_entry(ip_address) when is_binary(ip_address) do
    import Ecto.Query

    ip_table = ip_table_name()

    if table_exists?(ip_table) do
      query = from [ip, _pu] in active_ip_query(), where: ip.ip_address == ^ip_address

      case SignInCopy.read(
             fn -> Alternera.Repo.all(query) end,
             fn -> SignInCopy.address(ip_address) end
           ) do
        [ip_data | _] ->
          insert_ip_entry(ip_table, ip_data, System.monotonic_time(:millisecond) + cache_ttl_ms())
          {:ok, ip_data.client_id, ip_data.tenant_id}

        [] ->
          :ets.delete(ip_table, ip_address)
          {:error, :not_allowlisted}
      end
    else
      Logger.warning("[Authenticator] reload_ip_entry/1 called before the IP cache existed")
      {:error, :no_ip_cache}
    end
  rescue
    e ->
      Logger.error("Failed to reload IP cache entry for #{ip_address}: #{Exception.message(e)}")
      {:error, :reload_failed}
  end

  @doc """
  Invalidates all auth caches for a specific client, its cached groups
  (`ClientGroups`), pipeline grant (`GrantedClients`), API keys
  (`ApiKeySignIn`) and JWT subjects (`JwtSignIn`) included.
  Forces re-authentication on next request to pick up version changes.

  With the Database offline mode on, every other node drops the client as well
  and takes the change (`Proxy.SignInCopy`).
  """
  def invalidate_client_cache(client_id) do
    forget_client(client_id)
    SignInCopy.changed({:client, client_id})
  end

  @doc "`invalidate_client_cache/1` for this node alone."
  @spec forget_client(String.t()) :: :ok
  def forget_client(client_id) do
    # Clear IP cache entries for this user
    ip_table = ip_table_name()

    if table_exists?(ip_table) do
      :ets.match_delete(ip_table, {:_, client_id, :_, :_, :_, :_, :_, :_})

      # Re-resolve THIS user's entries from the just-committed DB state.
      # Deleting alone locks the user's IPs out until the TTL expires — the
      # miss path (`do_refresh_ip_cache_once/0`) refuses to reload while
      # `:last_refresh` is fresh, so every request from those IPs fails
      # `:ip_not_authorized` and the AuthRateLimiter blocks them after 10
      # misses (2026-07-24 system-test lockout cascade). Deleting the
      # `:last_refresh` marker instead is worse: the next refresh becomes a
      # false cold start (full-table reload + `AuthRateLimiter.clear/1` for
      # every cached IP). A targeted reload touches neither.
      reload_ips_for_client(ip_table, client_id)
    end

    # Clear basic auth cache entries for this user
    # The auth cache stores {cache_key, {client_id, ...}, expiry}
    auth_table = auth_table_name()

    if table_exists?(auth_table) do
      match_spec = [
        {{:_, {client_id, :_, :_, :_, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {client_id, :_, :_, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {client_id, :_, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {client_id, :_, :_, :_, :_}, :_}, [], [true]},
        {{:_, {client_id, :_, :_}, :_}, [], [true]}
      ]

      :ets.select_delete(auth_table, match_spec)
    end

    ClientGroups.forget(client_id)
    GrantedClients.forget(client_id)
    ApiKeySignIn.forget_user(client_id)
    ClientNetworks.forget_user(client_id)
    JwtSignIn.forget_user(client_id)
    RequestEnvironment.forget_user(client_id)

    :ok
  end

  @doc """
  Drops every cached basic-auth decision.

  Safe to do outright, unlike the IP cache: a basic-auth miss costs one
  database read plus a Bcrypt verification and then succeeds, so an empty
  table refuses nobody. See `refresh_ip_cache/0` for why the IP side cannot
  be treated the same way.

  Node-local, like `invalidate_client_cache/1`. The cached groups
  (`ClientGroups`), pipeline grants (`GrantedClients`), API keys
  (`ApiKeySignIn`), JWT sign-in (`JwtSignIn`) and request environments
  (`RequestEnvironment`) go with it.
  """
  @spec clear_auth_cache() :: :ok | {:error, :no_auth_cache}
  def clear_auth_cache do
    auth_table = auth_table_name()

    ClientGroups.clear()
    GrantedClients.clear()
    ApiKeySignIn.clear()
    ClientNetworks.clear()
    JwtSignIn.clear()
    ClientIdentityToken.clear()
    RequestEnvironment.clear()

    if table_exists?(auth_table) do
      :ets.delete_all_objects(auth_table)
      :ok
    else
      Logger.warning("[Authenticator] clear_auth_cache/0 called before the auth cache existed")
      {:error, :no_auth_cache}
    end
  end

  @doc """
  Reloads the whole IP cache from the database.

  The "every user" counterpart to `invalidate_client_cache/1`: entries
  whose IP, client or tenant is no longer eligible disappear, every other
  entry is re-resolved from the committed database state.

  Deleting the entries instead of reloading them is NOT equivalent. The miss
  path (`do_refresh_ip_cache_once/0`) refuses to reload while `:last_refresh`
  is fresh, so every IP-authenticated client would be refused —
  `:ip_not_authorized`, then an `AuthRateLimiter` block after 10 misses —
  until the TTL expired. Deleting `:last_refresh` to force that reload is
  worse again: the next refresh becomes a false cold start, which reloads the
  full table and clears the rate-limit counter of every cached IP.

  `clear_ip_cache/0` is the other whole-table operation and deliberately does
  the opposite: it drops the markers too and accepts the cold start, because
  the reset endpoint it serves wants the table genuinely empty.

  Synchronous and unbounded by the caller: a full-table query, plus up to
  `#{@wait_timeout_ms}`ms spent waiting on another process's refresh when the
  lock is held. Meant for an operator or test endpoint, never a per-request
  path — those invalidate per client or per tenant.

  Answers `:ok` once the reload has been attempted; a reload that fails leaves
  the previous contents in place and is logged by `do_refresh_ip_cache/0`.
  `{:error, :no_ip_cache}` means there was no table to reload, as in
  `clear_ip_cache/0`.

  Node-local, like `invalidate_client_cache/1`.
  """
  @spec refresh_ip_cache() :: :ok | {:error, :no_ip_cache}
  def refresh_ip_cache do
    ip_table = ip_table_name()

    if table_exists?(ip_table) do
      # Straight to the lock-acquiring path rather than through
      # do_refresh_ip_cache_once/0, which skips the reload while
      # `:last_refresh` is fresh — precisely the case a forced invalidation
      # exists to handle. The lock is still respected: if another process is
      # mid-refresh we wait for theirs instead of running a second one.
      acquire_refresh_lock_and_refresh(ip_table, System.monotonic_time(:millisecond))
      :ok
    else
      Logger.warning("[Authenticator] refresh_ip_cache/0 called before the IP cache existed")
      {:error, :no_ip_cache}
    end
  end

  @doc """
  Invalidates all auth caches for every client of a tenant, its cached
  pipeline grants (`GrantedClients`), API keys (`ApiKeySignIn`) and JWT
  sign-in (`JwtSignIn`) included.

  Called when a tenant's `disabled` flag flips (see
  `Alternera.Accounts.Changes.RefreshAuthCachesOnDisabledChange`) so the
  change takes effect on the next request instead of after the cache TTL.
  Works in both directions: on disable the reload finds no rows (the load
  queries exclude disabled tenants) so the entries stay gone; on re-enable it
  restores the tenant's IP entries so its clients aren't refused — and then
  rate-limit blocked — until the TTL expires.

  Node-local, like `invalidate_client_cache/1`; other nodes reconcile via
  the basic-auth per-request DB re-check (immediate) and the IP cache TTL, or
  at once with the Database offline mode on (`Proxy.SignInCopy`).
  """
  def invalidate_tenant_cache(tenant_id) do
    forget_tenant(tenant_id)
    SignInCopy.changed({:tenant, tenant_id})
  end

  @doc "`invalidate_tenant_cache/1` for this node alone."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id) do
    GrantedClients.forget_tenant(tenant_id)
    ApiKeySignIn.forget_tenant(tenant_id)
    JwtSignIn.forget_tenant(tenant_id)
    ip_table = ip_table_name()

    if table_exists?(ip_table) do
      :ets.match_delete(ip_table, {:_, :_, :_, tenant_id, :_, :_, :_, :_})

      # Targeted reload for the same reason invalidate_client_cache/1
      # does one: deleting alone locks the tenant's IPs out until the TTL
      # expires even after a re-enable, because the miss path refuses to
      # reload while `:last_refresh` is fresh.
      reload_ips_for_tenant(ip_table, tenant_id)
    end

    # Basic-auth entries: tenant_id sits in slot 2 of the cached value.
    # Older/shorter cache formats carry no tenant but also cannot be served
    # (check_cache treats them as a miss), so they can be left to expire.
    auth_table = auth_table_name()

    if table_exists?(auth_table) do
      match_spec = [{{:_, {:_, tenant_id, :_, :_, :_, :_, :_, :_}, :_}, [], [true]}]
      :ets.select_delete(auth_table, match_spec)
    end

    :ok
  end

  defp reload_ips_for_tenant(ip_table, tenant_id) do
    import Ecto.Query

    query =
      from [ip, _pu] in active_ip_query(),
        where: ip.tenant_id == type(^tenant_id, Ecto.UUID)

    expiry = System.monotonic_time(:millisecond) + cache_ttl_ms()

    query
    |> active_ips({:tenant, tenant_id})
    |> Enum.each(&insert_ip_entry(ip_table, &1, expiry))

    :ok
  rescue
    e ->
      # Fail closed for this tenant only: its entries stay deleted until the
      # next successful full refresh.
      Logger.error("Failed to reload IP cache for tenant #{tenant_id}: #{Exception.message(e)}")

      :ok
  end

  defp hash_for_cache(password) do
    # Use a fast hash for cache key, not for security
    :crypto.hash(:sha256, password) |> Base.encode16()
  end
end
