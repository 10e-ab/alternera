# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/reverse_site.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ClientAuthUpstream do
  @moduledoc """
  The upstream of the client-auth system test: answers every request 200
  with a JSON echo of the request line and the headers it received
  (lower-case names), one request per connection.
  """

  require Logger

  def start do
    owner = self()

    pid =
      spawn(fn ->
        case :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true]) do
          {:ok, listen} ->
            {:ok, port} = :inet.port(listen)
            send(owner, {:client_auth_upstream, self(), port})
            accept(listen)

          {:error, reason} ->
            Logger.error("[ClientAuthUpstream] listen failed: #{inspect(reason)}")
            send(owner, {:client_auth_upstream, self(), {:error, reason}})
        end
      end)

    receive do
      {:client_auth_upstream, ^pid, port} when is_integer(port) -> {:ok, pid, port}
      {:client_auth_upstream, ^pid, error} -> error
    after
      5_000 -> {:error, :listen_timeout}
    end
  end

  defp accept(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handler = spawn(fn -> receive(do: (:go -> serve(socket, <<>>))) end)

        case :gen_tcp.controlling_process(socket, handler) do
          :ok -> send(handler, :go)
          {:error, _} -> :gen_tcp.close(socket)
        end

        accept(listen)

      {:error, reason} ->
        Logger.error("[ClientAuthUpstream] accept failed: #{inspect(reason)}")
    end
  end

  defp serve(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, _rest] ->
        [line | fields] = String.split(head, "\r\n")

        headers =
          Map.new(fields, fn field ->
            [name, value] = String.split(field, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end)

        body = Jason.encode!(%{"line" => line, "headers" => headers})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
        )

        :gen_tcp.close(socket)

      [_] ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> serve(socket, buffer <> data)
          {:error, _} -> :gen_tcp.close(socket)
        end
    end
  end
end

defmodule AlterneraProxy.SystemTest.ReverseClientAuthTest do
  @moduledoc """
  How a proxy user signs in, end to end against a live proxy
  (`Accounts.SignInMethods`, `Proxy.ReverseSignIn`, `Proxy.CallerNetworks`,
  the forward port's `Proxy.Authenticator`).

  A proxy user has one list of sign-in methods for both doors (password,
  API key, a trusted issuer's token, client certificate, IP address),
  combined per door with Any or All, and "Only from" (`allowed_networks`),
  which restricts whatever signed the user in and never identifies anyone.
  This file drives every variant over the wire:

  * an API key signs in only for a user with the API key method, and a
    key that does not sign in is counted until the address is blocked;
  * the client address signs in only when the request presents no
    credential: an `Authorization` or key header blocks it, even one that
    holds nothing the site can read;
  * under All, every method the door can check must pass for the same
    user, and a method the site does not accept cannot be proved there;
  * Only from answers 403 outside its networks, never counted, at the
    reverse door, at the token endpoint and for a token issued earlier,
    and 407 at the forward port;
  * the tenant's token endpoint issues only to a user that signs in with
    keys, and its token stops when the user stops;
  * a trusted issuer's token and a client certificate, alone and under All;
  * the same answers over HTTP/2 at the reverse TLS listener.

  The caller's address is varied by binding the client socket to a
  loopback alias: `127.0.0.2` is reserved to a test user, `127.0.0.99` is
  nobody's. Both must be configured on the loopback interface
  (`sudo ifconfig lo0 alias 127.0.0.2 up`, the same for `.99`), and neither
  may be reserved in the target database. Proxy users, keys, reserved
  addresses, the trusted issuer and certificates are written on the proxy
  node by RPC, so its caches see every change; the site is created through
  the JSON:API (`ReverseSite`).

  Run with:
      ./system_test/run_system_test.sh system_test/reverse_client_auth_test.exs

  Requires: the proxy as a named node (`PROXY_NODE`, default
  `alternera_proxy@127.0.0.1`), the reverse listeners
  (`ALTERNERA_REVERSE_PROXY_ENABLED=true`, ports from
  `ALTERNERA_REVERSE_PROXY_HTTP_PORT`/`_TLS_PORT`) and the client-auth
  licence. The file self-skips when the reverse listener is unreachable.
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.Accounts.ProxyIpAddress
  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Accounts.ProxyUserJwtSubject
  alias AlterneraProxy.Accounts.TrustedIssuer
  alias AlterneraProxy.Proxy.AuthRateLimiter
  alias AlterneraProxy.Proxy.JwksCache
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.ProxyClientCertStore
  alias AlterneraProxy.SystemTest.Bootstrap
  alias AlterneraProxy.SystemTest.ClientAuthUpstream
  alias AlterneraProxy.SystemTest.ReverseSite
  alias AlterneraProxy.SystemTest.SystemTestHelper

  require Logger

  @moduletag :system_test
  @moduletag :reverse_proxy
  @moduletag timeout: 120_000

  # A loopback alias reserved to a test user, and one that is nobody's.
  @reserved {127, 0, 0, 2}
  @reserved_text "127.0.0.2"
  @stranger {127, 0, 0, 99}

  @name_prefix "ST client auth "

  # ── setup ────────────────────────────────────────────────────────────────

  setup_all do
    Bootstrap.start_distributed()

    unless Node.ping(proxy_node()) == :pong do
      raise "cannot reach the proxy node #{inspect(proxy_node())} (set PROXY_NODE)"
    end

    sweep()

    ctx = %{
      tenant: SystemTestHelper.get_system_test_tenant(),
      api_key: SystemTestHelper.get_system_test_api_key()
    }

    {:ok, upstream_pid, upstream_port} = ClientAuthUpstream.start()
    upstream = %{scheme: "http", host: "127.0.0.1", port: upstream_port}

    case ReverseSite.start(ctx, "client-auth-#{System.unique_integer([:positive])}", upstream) do
      {:ok, site} ->
        on_exit(fn ->
          ReverseSite.stop(site)
          Process.exit(upstream_pid, :kill)
          sweep()
        end)

        record = rpc!(Ash, :get!, [AlterneraProxy.Proxy.ReverseSite, site.id, opts(ctx)])
        {:ok, Map.merge(ctx, %{site: record, host: site.host, upstream_port: upstream_port})}

      {:skip, reason} ->
        raise "reverse site unavailable: #{reason}"
    end
  end

  setup ctx do
    rpc!(AuthRateLimiter, :clear_all, [])
    on_exit(fn -> rpc!(AuthRateLimiter, :clear_all, []) end)

    site =
      site!(ctx,
        sign_in: :required,
        sign_in_methods: [:api_key],
        api_key_header: nil,
        trusted_issuer_ids: []
      )

    {:ok, site: site}
  end

  # ── API key ──────────────────────────────────────────────────────────────

  describe "an API key" do
    test "signs in a user with the API key method; the upstream never sees it", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, user)

      assert %{status: 200, body: body} = get(ctx, "/key-ok", bearer(key))
      refute body =~ key
      assert_signed_in(ctx, "/key-ok", "api_key", user.id)
    end

    test "does not sign in a user without the API key method", ctx do
      user = user!(ctx, auth_methods: [:password])
      key = key!(ctx, user)

      assert %{status: 401} = get(ctx, "/key-no-method", bearer(key))
    end

    test "stops when the user's method is turned off", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, user)
      assert %{status: 200} = get(ctx, "/key-before", bearer(key))

      update_user!(user, auth_methods: [:password])
      assert %{status: 401} = get(ctx, "/key-after", bearer(key))
    end

    test "a key that does not sign in is counted until the address is blocked", ctx do
      # A key's format but no one's key; a token of another shape is no key.
      wrong = ProxyUserApiKey.key_prefix() <> "nope"

      for n <- 1..10 do
        assert %{status: 401} = get(ctx, "/key-wrong-#{n}", bearer(wrong), from: @stranger)
      end

      assert %{status: 429} = get(ctx, "/key-blocked", bearer(wrong), from: @stranger)
    end

    test "the site's own key header carries it", ctx do
      site!(ctx, api_key_header: "api-key")
      user = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, user)

      assert %{status: 200} = get(ctx, "/key-header", [{"api-key", key}])
      assert %{status: 401} = get(ctx, "/key-header-bearer", bearer(key))
    end
  end

  # ── client address ───────────────────────────────────────────────────────

  describe "the client address, at a site that accepts it" do
    setup ctx do
      site!(ctx, sign_in_methods: [:api_key, :client_address])
      user = user!(ctx, auth_methods: [:ip])
      reserve!(ctx, user)
      %{address_user: user}
    end

    test "signs in its user when the request presents nothing", ctx do
      assert %{status: 200} = get(ctx, "/address-ok", [], from: @reserved)
      assert_signed_in(ctx, "/address-ok", "client_address", ctx.address_user.id)
    end

    test "signs in no one from an address nobody reserved", ctx do
      assert %{status: 401} = get(ctx, "/address-stranger", [], from: @stranger)
    end

    test "is blocked by an Authorization header that holds no credential", ctx do
      assert %{status: 401} = get(ctx, "/address-bearer", bearer("wrong"), from: @reserved)

      assert %{status: 401} =
               get(ctx, "/address-basic", [{"authorization", "Basic eDp5"}], from: @reserved)
    end

    test "is blocked by the site's key header, whatever it holds", ctx do
      site!(ctx, api_key_header: "api-key")

      assert %{status: 401} =
               get(ctx, "/address-key-header", [{"api-key", "junk"}], from: @reserved)
    end

    test "gives way to a key: the key's user signs in, not the address's", ctx do
      other = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, other)

      assert %{status: 200} = get(ctx, "/address-key", bearer(key), from: @reserved)
      assert_signed_in(ctx, "/address-key", "api_key", other.id)
    end

    test "does not sign in a user that is not let into the site", ctx do
      update_user!(ctx.address_user, reverse_site_ids: [])
      assert %{status: 401} = get(ctx, "/address-other-site", [], from: @reserved)
    end
  end

  describe "the client address, at a site that does not accept it" do
    test "signs in no one", ctx do
      user = user!(ctx, auth_methods: [:ip])
      reserve!(ctx, user)

      assert %{status: 401} = get(ctx, "/address-not-accepted", [], from: @reserved)
    end
  end

  # ── All ──────────────────────────────────────────────────────────────────

  describe "a user that signs in with all its methods" do
    test "IP address and API key: the key from its address, nothing less", ctx do
      site!(ctx, sign_in_methods: [:api_key, :client_address])
      user = user!(ctx, auth_methods: [:ip, :api_key], auth_match: :all)
      reserve!(ctx, user)
      key = key!(ctx, user)

      assert %{status: 401} = get(ctx, "/all-address-only", [], from: @reserved)
      assert %{status: 401} = get(ctx, "/all-key-elsewhere", bearer(key), from: @stranger)
      assert %{status: 200} = get(ctx, "/all-both", bearer(key), from: @reserved)
      assert_signed_in(ctx, "/all-both", "api_key", user.id)
    end

    test "IP address and API key at a site without the address: refused", ctx do
      user = user!(ctx, auth_methods: [:ip, :api_key], auth_match: :all)
      reserve!(ctx, user)
      key = key!(ctx, user)

      assert %{status: 401} = get(ctx, "/all-no-address-method", bearer(key), from: @reserved)
    end

    test "IP address and password: the address alone at the reverse door", ctx do
      site!(ctx, sign_in_methods: [:api_key, :client_address])
      user = user!(ctx, auth_methods: [:ip, :password], auth_match: :all)
      reserve!(ctx, user)

      assert %{status: 200} = get(ctx, "/all-ip-password", [], from: @reserved)
      assert_signed_in(ctx, "/all-ip-password", "client_address", user.id)
    end
  end

  # ── Only from ────────────────────────────────────────────────────────────

  describe "Only from" do
    test "answers 403 outside its networks, never counted, and lets the inside in", ctx do
      user = user!(ctx, auth_methods: [:api_key], allowed_networks: ["#{@reserved_text}/32"])
      key = key!(ctx, user)

      for n <- 1..11 do
        assert %{status: 403} = get(ctx, "/only-from-out-#{n}", bearer(key), from: @stranger)
      end

      assert %{status: 200} = get(ctx, "/only-from-in", bearer(key), from: @reserved)
    end

    test "takes effect at once when changed", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, user)
      assert %{status: 200} = get(ctx, "/only-from-before", bearer(key), from: @stranger)

      update_user!(user, allowed_networks: ["#{@reserved_text}/32"])
      assert %{status: 403} = get(ctx, "/only-from-after", bearer(key), from: @stranger)

      update_user!(user, allowed_networks: [])
      assert %{status: 200} = get(ctx, "/only-from-cleared", bearer(key), from: @stranger)
    end

    test "restricts a reserved address too: it identifies, Only from restricts", ctx do
      site!(ctx, sign_in_methods: [:api_key, :client_address])
      user = user!(ctx, auth_methods: [:ip, :api_key], allowed_networks: ["10.0.0.0/8"])
      reserve!(ctx, user)

      assert %{status: 403} = get(ctx, "/only-from-address", [], from: @reserved)
    end
  end

  # ── the tenant's token endpoint ──────────────────────────────────────────

  describe "the tenant's token endpoint" do
    setup ctx do
      site!(ctx, sign_in_methods: [:tenant_token])
      user = user!(ctx, auth_methods: [:api_key], allowed_networks: ["#{@reserved_text}/32"])
      %{token_user: user, token_key: key!(ctx, user)}
    end

    test "issues inside Only from, refuses outside with 403, uncounted", ctx do
      for _ <- 1..11 do
        assert %{status: 403, json: %{"error" => "access_denied"}} =
                 token_request(ctx, ctx.token_user, ctx.token_key, from: @stranger)
      end

      assert %{status: 200, json: %{"access_token" => token}} =
               token_request(ctx, ctx.token_user, ctx.token_key, from: @reserved)

      assert %{status: 200} = get(ctx, "/token-in", bearer(token), from: @reserved)
      assert_signed_in(ctx, "/token-in", "tenant_token", ctx.token_user.id)
      assert %{status: 403} = get(ctx, "/token-out", bearer(token), from: @stranger)
    end

    test "issues nothing to a user that does not sign in with keys", ctx do
      update_user!(ctx.token_user, auth_methods: [:ip])

      assert %{status: 400, json: %{"error" => "unauthorized_client"}} =
               token_request(ctx, ctx.token_user, ctx.token_key, from: @reserved)
    end

    test "a token stops when its user stops signing in with keys", ctx do
      assert %{status: 200, json: %{"access_token" => token}} =
               token_request(ctx, ctx.token_user, ctx.token_key, from: @reserved)

      assert %{status: 200} = get(ctx, "/token-before", bearer(token), from: @reserved)

      update_user!(ctx.token_user, auth_methods: [:ip])
      assert %{status: 401} = get(ctx, "/token-after", bearer(token), from: @reserved)
    end

    test "a token stops when Only from no longer covers its caller", ctx do
      assert %{status: 200, json: %{"access_token" => token}} =
               token_request(ctx, ctx.token_user, ctx.token_key, from: @reserved)

      update_user!(ctx.token_user, allowed_networks: ["10.0.0.0/8"])
      assert %{status: 403} = get(ctx, "/token-narrowed", bearer(token), from: @reserved)
    end
  end

  # ── a trusted issuer's token ─────────────────────────────────────────────

  describe "a trusted issuer's token" do
    setup ctx do
      jwk =
        {:ec, "P-256"}
        |> JOSE.JWK.generate_key()
        |> JOSE.JWK.merge(%{"kid" => "st1", "use" => "sig", "alg" => "ES256"})

      issuer =
        track!(
          rpc!(Ash, :create!, [
            TrustedIssuer,
            %{
              tenant_id: ctx.tenant.id,
              name: @name_prefix <> "issuer",
              issuer: "https://idp-#{System.unique_integer([:positive])}.alternera-systest.test/",
              jwks_url: "https://idp.alternera-systest.test/jwks.json",
              audiences: ["orders-api"]
            },
            opts(ctx)
          ])
        )

      rpc!(JwksCache, :put_keys, [issuer, [JOSE.JWK.to_public(jwk)]])
      on_exit(fn -> rpc!(JwksCache, :forget, [issuer.id]) end)

      site!(ctx, sign_in_methods: [:jwt, :client_address], trusted_issuer_ids: [issuer.id])
      %{jwk: jwk, issuer: issuer}
    end

    test "signs in a user with the token method", ctx do
      user = user!(ctx, auth_methods: [:jwt])
      subject!(ctx, user, "orders-client")

      assert %{status: 200} = get(ctx, "/jwt-ok", bearer(jwt(ctx, "orders-client")))
      assert_signed_in(ctx, "/jwt-ok", "jwt", user.id)
    end

    test "does not sign in a user without the token method", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      subject!(ctx, user, "keys-only")

      assert %{status: 401} = get(ctx, "/jwt-no-method", bearer(jwt(ctx, "keys-only")))
    end

    test "under All with the IP address: the token from the address", ctx do
      user = user!(ctx, auth_methods: [:jwt, :ip], auth_match: :all)
      subject!(ctx, user, "all-client")
      reserve!(ctx, user)
      token = jwt(ctx, "all-client")

      assert %{status: 401} = get(ctx, "/jwt-all-elsewhere", bearer(token), from: @stranger)
      assert %{status: 401} = get(ctx, "/jwt-all-address-only", [], from: @reserved)
      assert %{status: 200} = get(ctx, "/jwt-all-both", bearer(token), from: @reserved)
    end
  end

  # ── a client certificate ─────────────────────────────────────────────────

  describe "a client certificate" do
    setup ctx do
      site!(ctx, sign_in_methods: [:client_certificate, :api_key])
      on_exit(fn -> rpc!(ProxyClientCertStore, :refresh, []) end)
      %{client: client_certificate()}
    end

    test "signs in a user with the certificate method", ctx do
      user = user!(ctx, auth_methods: [:client_cert])
      register!(ctx, user, ctx.client)

      assert %{status: 200} = get(ctx, "/cert-ok", [], tls: ctx.client)
      assert_signed_in(ctx, "/cert-ok", "client_certificate", user.id)
    end

    test "does not sign in a user without the certificate method", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      register!(ctx, user, ctx.client)

      assert %{status: 401} = get(ctx, "/cert-no-method", [], tls: ctx.client)
    end

    test "under All with an API key: the certificate and the key", ctx do
      user = user!(ctx, auth_methods: [:client_cert, :api_key], auth_match: :all)
      register!(ctx, user, ctx.client)
      key = key!(ctx, user)

      assert %{status: 401} = get(ctx, "/cert-all-cert-only", [], tls: ctx.client)
      assert %{status: 401} = get(ctx, "/cert-all-key-only", bearer(key), tls: :none)
      assert %{status: 200} = get(ctx, "/cert-all-both", bearer(key), tls: ctx.client)
    end
  end

  # ── HTTP/2 ───────────────────────────────────────────────────────────────

  describe "over HTTP/2" do
    test "a key, a missing credential, Only from and the client address", ctx do
      site!(ctx, sign_in_methods: [:api_key, :client_address])
      keyed = user!(ctx, auth_methods: [:api_key], allowed_networks: ["#{@reserved_text}/32"])
      key = key!(ctx, keyed)
      by_address = user!(ctx, auth_methods: [:ip])
      reserve!(ctx, by_address)

      assert %{status: 200} = h2_get(ctx, "/h2-key", bearer(key), @reserved)
      assert %{status: 403} = h2_get(ctx, "/h2-only-from", bearer(key), @stranger)
      assert %{status: 401} = h2_get(ctx, "/h2-nothing", [], @stranger)
      assert %{status: 401} = h2_get(ctx, "/h2-wrong", bearer("wrong"), @reserved)

      assert %{status: 200} = h2_get(ctx, "/h2-address", [], @reserved)
      assert_signed_in(ctx, "/h2-address", "client_address", by_address.id)
    end
  end

  # ── the forward proxy port ───────────────────────────────────────────────

  describe "the forward proxy port" do
    test "a password inside Only from passes, outside gets 407", ctx do
      user = user!(ctx, auth_methods: [:password], allowed_networks: ["#{@reserved_text}/32"])
      password = user.__metadata__.plaintext_password
      auth = [{"proxy-authorization", "Basic " <> Base.encode64("#{user.username}:#{password}")}]

      assert %{status: 407} = forward_get(ctx, "/forward-out", auth, @stranger)
      assert %{status: 200} = forward_get(ctx, "/forward-in", auth, @reserved)
    end

    test "a reserved address signs in its user with no credential", ctx do
      user = user!(ctx, auth_methods: [:ip])
      reserve!(ctx, user)

      assert %{status: 200} = forward_get(ctx, "/forward-address", [], @reserved)
    end

    test "methods only the reverse door checks do not sign in here", ctx do
      user = user!(ctx, auth_methods: [:api_key])
      key = key!(ctx, user)

      assert %{status: 407} =
               forward_get(
                 ctx,
                 "/forward-key",
                 [{"proxy-authorization", "Bearer " <> key}],
                 @stranger
               )
    end
  end

  # ── fixtures on the proxy node ───────────────────────────────────────────

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera_proxy@127.0.0.1"
      node -> String.to_atom(node)
    end
  end

  defp rpc!(module, fun, args) do
    case :rpc.call(proxy_node(), module, fun, args, 30_000) do
      {:badrpc, reason} -> raise "RPC #{inspect(module)}.#{fun} failed: #{inspect(reason)}"
      result -> result
    end
  end

  defp opts(ctx), do: [tenant: ctx.tenant.id, authorize?: false]

  # The site as the node has it now: an update computes its changes against
  # the record it is given, so a stale one would drop a reset to a value
  # the stale copy already holds.
  defp site!(ctx, attrs) do
    site = rpc!(Ash, :get!, [AlterneraProxy.Proxy.ReverseSite, ctx.site.id, opts(ctx)])
    rpc!(Ash, :update!, [site, Map.new(attrs), Keyword.put(opts(ctx), :action, :update)])
  end

  # Every record a test makes is removed when the test ends, the last made
  # first (`on_exit` runs in reverse), so a key or address goes before its
  # user. A proxy user that served traffic cannot be deleted for a day, so
  # it is switched off instead (and swept by name on a later run).
  defp track!(record) do
    on_exit(fn -> remove(record) end)
    record
  end

  defp remove(%ProxyUser{} = user) do
    case :rpc.call(proxy_node(), Ash, :destroy, [user, [authorize?: false]]) do
      :ok ->
        :ok

      {:error, _served_traffic} ->
        case :rpc.call(proxy_node(), Ash, :update, [
               user,
               %{active: false},
               [action: :update, authorize?: false]
             ]) do
          {:ok, _} -> :ok
          other -> Logger.warning("could not switch off proxy user #{user.id}: #{inspect(other)}")
        end

      other ->
        Logger.warning("could not remove proxy user #{user.id}: #{inspect(other)}")
    end
  end

  defp remove(record) do
    case :rpc.call(proxy_node(), Ash, :destroy, [record, [authorize?: false]]) do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> Logger.warning("could not remove #{inspect(record.__struct__)}: #{inspect(other)}")
    end
  end

  defp user!(ctx, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          display_name: @name_prefix <> "#{System.unique_integer([:positive])}",
          reverse_site_ids: [ctx.site.id]
        },
        Map.new(attrs)
      )

    track!(rpc!(Ash, :create!, [ProxyUser, attrs, opts(ctx)]))
  end

  # Read fresh for the same reason as `site!/2`.
  defp update_user!(user, attrs) do
    read = [tenant: user.tenant_id, authorize?: false]
    user = rpc!(Ash, :get!, [ProxyUser, user.id, read])
    rpc!(Ash, :update!, [user, Map.new(attrs), Keyword.put(read, :action, :update)])
  end

  defp key!(ctx, user) do
    key =
      rpc!(Ash, :create!, [
        ProxyUserApiKey,
        %{proxy_user_id: user.id, tenant_id: ctx.tenant.id, name: "system test"},
        opts(ctx)
      ])

    track!(key).__metadata__.plaintext_key
  end

  defp reserve!(ctx, user) do
    track!(
      rpc!(Ash, :create!, [
        ProxyIpAddress,
        %{
          proxy_user_id: user.id,
          tenant_id: ctx.tenant.id,
          ip_address: @reserved_text,
          description: @name_prefix <> "address",
          active: true
        },
        opts(ctx)
      ])
    )
  end

  defp subject!(ctx, user, subject) do
    track!(
      rpc!(Ash, :create!, [
        ProxyUserJwtSubject,
        %{
          proxy_user_id: user.id,
          trusted_issuer_id: ctx.issuer.id,
          tenant_id: ctx.tenant.id,
          subject: subject
        },
        opts(ctx)
      ])
    )
  end

  defp register!(ctx, user, client) do
    track!(
      rpc!(Ash, :create!, [
        ProxyClientCertificate,
        %{name: @name_prefix <> "certificate", cert_pem: client.pem, proxy_user_id: user.id},
        opts(ctx)
      ])
    )

    :ok = rpc!(ProxyClientCertStore, :refresh, [])
  end

  # Records an interrupted earlier run left behind, found by the users'
  # names: their addresses, keys, subjects and certificates are removed
  # through the node (so its caches drop them), then the users themselves.
  defp sweep do
    tenant_id = SystemTestHelper.get_system_test_tenant().id
    read = [tenant: tenant_id, authorize?: false]

    {:ok, %{rows: rows}} =
      AlterneraProxy.Repo.query(
        "SELECT id::text FROM proxy_users WHERE tenant_id = $1 AND display_name LIKE $2 AND active",
        [Ecto.UUID.dump!(tenant_id), @name_prefix <> "%"]
      )

    for [id] <- rows do
      for resource <- [
            ProxyIpAddress,
            ProxyUserApiKey,
            ProxyUserJwtSubject,
            ProxyClientCertificate
          ],
          record <- rpc!(Ash, :read!, [resource, read]),
          record.proxy_user_id == id,
          do: remove(record)

      remove(rpc!(Ash, :get!, [ProxyUser, id, read]))
    end

    for issuer <- rpc!(Ash, :read!, [TrustedIssuer, read]),
        String.starts_with?(issuer.name, @name_prefix),
        do: remove(issuer)
  end

  defp jwt(ctx, subject) do
    claims = %{
      "iss" => ctx.issuer.issuer,
      "aud" => "orders-api",
      "sub" => subject,
      "exp" => System.system_time(:second) + 600
    }

    ctx.jwk
    |> JOSE.JWT.sign(%{"alg" => "ES256", "kid" => "st1"}, claims)
    |> JOSE.JWS.compact()
    |> elem(1)
  end

  # A certificate of a throwaway CA, registered by fingerprint: the site
  # has no CA bundle, so the listener asks for any certificate.
  defp client_certificate do
    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "/CN=Alternera system test CA", template: :root_ca)
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      key
      |> X509.PublicKey.derive()
      |> X509.Certificate.new("/CN=client-auth-#{System.unique_integer([:positive])}", ca, ca_key)

    %{
      pem: X509.Certificate.to_pem(cert),
      ssl: [
        cert: X509.Certificate.to_der(cert),
        key: {:ECPrivateKey, X509.PrivateKey.to_der(key)}
      ]
    }
  end

  # ── recording ────────────────────────────────────────────────────────────

  # The exchange names the method and the proxy user that signed in.
  defp assert_signed_in(ctx, path, method, user_id, attempts \\ 50) do
    {:ok, %{rows: rows}} =
      AlterneraProxy.Repo.query(
        "SELECT auth_method FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND url LIKE $2 AND proxy_user_id::text = $3",
        [Ecto.UUID.dump!(ctx.tenant.id), "%" <> path, user_id]
      )

    case rows do
      [_ | _] ->
        assert [method] in rows

      [] when attempts > 0 ->
        Process.sleep(100)
        assert_signed_in(ctx, path, method, user_id, attempts - 1)

      [] ->
        flunk("no exchange recorded for #{path} as proxy user #{user_id}")
    end
  end

  # ── wire clients ─────────────────────────────────────────────────────────

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  # One HTTP/1.1 request to the site, from the address `from`: on the plain
  # listener, or on the TLS listener with `tls:` (a client certificate's
  # options, or `:none` for none).
  defp get(ctx, path, headers, options \\ []) do
    from = Keyword.get(options, :from, {127, 0, 0, 1})

    case Keyword.get(options, :tls) do
      nil ->
        h1(:gen_tcp, ReverseSite.http_port(), from, [], "GET", path, ctx.host, headers)

      tls ->
        ssl =
          [verify: :verify_none, server_name_indication: String.to_charlist(ctx.host)] ++
            if(tls == :none, do: [], else: tls.ssl)

        h1(:ssl, ReverseSite.tls_port(), from, ssl, "GET", path, ctx.host, headers)
    end
  end

  defp forward_get(ctx, path, headers, from) do
    authority = "127.0.0.1:#{ctx.upstream_port}"
    port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
    h1(:gen_tcp, port, from, [], "GET", "http://#{authority}#{path}", authority, headers)
  end

  defp token_request(ctx, user, key, options) do
    body = URI.encode_query(%{"grant_type" => "client_credentials"})
    port = String.to_integer(System.get_env("PHOENIX_PORT", "4000"))

    headers = [
      {"authorization", "Basic " <> Base.encode64("#{user.id}:#{key}")},
      {"content-type", "application/x-www-form-urlencoded"}
    ]

    response =
      h1(
        :gen_tcp,
        port,
        Keyword.fetch!(options, :from),
        [],
        "POST",
        "/oauth/#{ctx.tenant.id}/token",
        "127.0.0.1:#{port}",
        headers,
        body
      )

    Map.put(response, :json, Jason.decode!(response.body))
  end

  defp h1(transport, port, from, extra, method, target, host, headers, body \\ "") do
    {:ok, socket} =
      transport.connect(
        ~c"127.0.0.1",
        port,
        [:binary, active: false, ip: from] ++ extra,
        10_000
      )

    head =
      Enum.map_join([{"host", host} | headers], "", fn {name, value} ->
        "#{name}: #{value}\r\n"
      end)

    :ok =
      transport.send(
        socket,
        "#{method} #{target} HTTP/1.1\r\n" <>
          head <> "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
      )

    response = read_all(transport, socket, <<>>)
    transport.close(socket)
    parse(response)
  end

  defp read_all(transport, socket, acc) do
    case transport.recv(socket, 0, 15_000) do
      {:ok, data} -> read_all(transport, socket, acc <> data)
      {:error, _closed} -> acc
    end
  end

  defp parse(raw) do
    [head, body] = :binary.split(raw, "\r\n\r\n")
    ["HTTP/1.1 " <> status_line | fields] = String.split(head, "\r\n")
    {status, _} = Integer.parse(status_line)

    headers =
      Map.new(fields, fn field ->
        [name, value] = String.split(field, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    body = if headers["transfer-encoding"] == "chunked", do: dechunk(body, ""), else: body
    %{status: status, headers: headers, body: body}
  end

  defp dechunk(data, acc) do
    [size_line, rest] = :binary.split(data, "\r\n")
    {size, _} = Integer.parse(size_line, 16)

    case size do
      0 ->
        acc

      size ->
        dechunk(
          binary_part(rest, size + 2, byte_size(rest) - size - 2),
          acc <> binary_part(rest, 0, size)
        )
    end
  end

  # One HTTP/2 request on the TLS listener, ALPN h2, from `from`.
  defp h2_get(ctx, path, headers, from) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", ReverseSite.tls_port(),
        protocols: [:http2],
        mode: :passive,
        hostname: ctx.host,
        transport_opts: [
          verify: :verify_none,
          ip: from,
          server_name_indication: String.to_charlist(ctx.host)
        ]
      )

    assert Mint.HTTP.protocol(conn) == :http2
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    response = h2_collect(conn, ref, %{status: nil, body: ""})
    response
  end

  defp h2_collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 15_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, acc -> %{acc | status: status}
        {:data, ^ref, data}, acc -> %{acc | body: acc.body <> data}
        {:done, ^ref}, acc -> Map.put(acc, :done, true)
        _other, acc -> acc
      end)

    if Map.get(acc, :done) do
      Mint.HTTP.close(conn)
      acc
    else
      h2_collect(conn, ref, acc)
    end
  end
end

# ── preflight ──────────────────────────────────────────────────────────────

alias AlterneraProxy.SystemTest.ReverseSite

case ReverseSite.available?() do
  :ok ->
    %{failures: failures} = ExUnit.run()
    System.halt(min(failures, 1))

  {:skip, reason} ->
    IO.puts("SKIPPED reverse_client_auth_test: #{reason}")
    System.halt(0)
end
