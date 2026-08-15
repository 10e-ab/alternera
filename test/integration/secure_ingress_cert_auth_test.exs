defmodule ReactiveProxy.Integration.SecureIngressCertAuthTest do
  @moduledoc """
  T010 — cert-authenticated connections on the shared forward-proxy port, per
  `specs/029-secure-forward-proxy/contracts/listener_behavior.md` §2 rows 5–6,
  §3 (connection-scoped identity + the unified auth model's `auth_match :all`
  password enforcement) and §4 (revocation refuses NEW connections only).

  Unified auth model (Phase 3.5b amendment): cert-capable users carry
  `:client_cert` in `auth_methods`; "require both" is expressed as
  `auth_match: :all` over `[:password, :client_cert]`.

  TDD (RED, Phase 3.2): written BEFORE `SSL.ProxyClientCertificate`,
  `SSL.ProxyClientCertStore` and the TLS accept path exist. Setup fails at
  runtime on the missing Ash resource — the expected failing state until
  T013+/T017–T021 land. No struct literals of the missing modules are used
  (runtime calls only), so the file compiles today.

  Every refusal test baselines the happy path FIRST so `{:error, _}` for the
  refused dial can never be satisfied by a dead or cert-less listener.
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.SecureIngressTestHelpers
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.SSL.ProxyClientCertificate
  alias ReactiveProxy.SSL.ProxyClientCertStore
  alias ReactiveProxy.SSL.X509
  alias ReactiveProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag timeout: 120_000

  setup do
    configure_endpoint_cert!()
    put_boot_feature(:secure_ingress, true)

    # Earlier secure-ingress files deliberately provoke 407s, each of which
    # records an auth failure for 127.0.0.1 — enough of them and the
    # AuthRateLimiter answers 429 instead of the 407 these tests assert.
    AuthRateLimiter.clear_all()

    upstream = start_plain_upstream!("cert-auth-upstream-ok")

    tenant = create_tenant()

    # :client_cert must be among the methods or the store excludes the
    # registration from handshake matching; :password rides along so the
    # auth_match :all tests below have a real password to present.
    proxy_user =
      create_proxy_user(tenant, %{auth_methods: [:password, :client_cert], auth_match: :any})

    password = proxy_user.__metadata__[:plaintext_password]

    registration = register_cert!(tenant, proxy_user)
    refresh_cert_store!()

    %{port: port} = start_forward_proxy!()

    %{
      port: port,
      upstream: upstream,
      tenant: tenant,
      proxy_user: proxy_user,
      password: password,
      registration: registration
    }
  end

  describe "matched client certificate (LB §2 row 5, §3)" do
    test "absolute-form request WITHOUT Proxy-Authorization is proxied and answered", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      response = request!(sock, absolute_get(ctx.upstream.port, "/cert-happy"))

      assert String.starts_with?(response, "HTTP/1.1 200"),
             "a matched cert must authenticate the connection (no 407), got: #{inspect(response)}"

      assert response =~ ctx.upstream.body
      :ssl.close(sock)
    end
  end

  describe "server-GENERATED access certificate (amendment 2, T041)" do
    test "a generated cert + returned key authenticate end-to-end on the TLS leg", ctx do
      gen_user =
        create_proxy_user(ctx.tenant, %{
          auth_methods: [:client_cert],
          auth_match: :any,
          display_name: "Generated-cert user"
        })

      generated =
        ProxyClientCertificate.generate!(
          %{name: "e2e-generated", proxy_user_id: gen_user.id, validity_days: 30},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      key_pem = generated.__metadata__[:private_key_pem]
      assert is_binary(key_pem) and key_pem =~ "PRIVATE KEY"

      refresh_cert_store!()

      [cert_der] = X509.certificate_ders(generated.cert_pem)
      [{key_type, key_der, :not_encrypted}] = :public_key.pem_decode(key_pem)

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port,
                 identity: :none,
                 alpn: ["http/1.1"],
                 ssl_opts: [certs_keys: [%{cert: cert_der, key: {key_type, key_der}}]]
               )

      response = request!(sock, absolute_get(ctx.upstream.port, "/generated-cert"))

      assert String.starts_with?(response, "HTTP/1.1 200"),
             "a generated cert must authenticate like an uploaded one, got: #{inspect(response)}"

      assert response =~ ctx.upstream.body
      :ssl.close(sock)
    end
  end

  describe "unmatched certificates are refused, never anonymous (FR-009, LB §2 row 6)" do
    test "a stranger cert (never registered) is refused", ctx do
      assert_happy_baseline(ctx)
      assert_cert_refused(ctx, identity: :stranger)
    end

    test "a DEACTIVATED registration is refused", ctx do
      assert_happy_baseline(ctx)
      deactivate_registration!(ctx.registration, ctx.tenant)
      assert_cert_refused(ctx, identity: :client)
    end

    test "a registration whose proxy user is deactivated is refused", ctx do
      assert_happy_baseline(ctx)
      deactivate_proxy_user!(ctx.proxy_user, ctx.tenant)
      assert_cert_refused(ctx, identity: :client)
    end

    test "a registration whose user does NOT select the client_cert method is refused", ctx do
      # Unified auth model: certs only participate in handshake matching
      # while their user has :client_cert among auth_methods (contract §3
      # second amendment) — otherwise refused like any unknown cert.
      assert_happy_baseline(ctx)

      password_only_user =
        create_proxy_user(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      _registration =
        register_cert!(ctx.tenant, password_only_user,
          cert_pem: MtlsFixtures.stranger_client().cert_pem
        )

      refresh_cert_store!()

      assert_cert_refused(ctx, identity: :stranger)
    end

    test "an EXPIRED cert cannot become a registration (create refuses it)", ctx do
      # DEVIATION from the task wording ("expired cert registered"): data-model.md
      # §1 mandates create-time rejection of expired certs (`certificate_expired`),
      # so an expired cert can never BE a registration and the store's handshake
      # `:expired` outcome is unreachable without clock manipulation. The
      # connection-level refusals are covered by the three cases above; here we
      # assert the create refusal that closes the expiry hole.
      expired = MtlsFixtures.expired_client()

      assert {:error, _invalid} =
               ProxyClientCertificate
               |> Ash.Changeset.for_create(:create, %{
                 name: "expired cert #{System.unique_integer([:positive])}",
                 cert_pem: expired.cert_pem,
                 proxy_user_id: ctx.proxy_user.id
               })
               |> Ash.create(authorize?: false, tenant: ctx.tenant.id)
    end
  end

  describe "revocation refuses NEW connections only (FR-011, LB §4)" do
    test "an open cert connection keeps serving after deactivation; a new dial is refused", ctx do
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp1 = request!(sock, absolute_get(ctx.upstream.port, "/revoke-1", [], "keep-alive"))
      assert String.starts_with?(resp1, "HTTP/1.1 200")

      deactivate_registration!(ctx.registration, ctx.tenant)

      # Open connections are NEVER terminated by registration changes: the
      # existing connection must still serve.
      resp2 = request!(sock, absolute_get(ctx.upstream.port, "/revoke-2", [], "keep-alive"))

      assert String.starts_with?(resp2, "HTTP/1.1 200"),
             "an EXISTING connection must survive revocation (FR-011), got: #{inspect(resp2)}"

      :ssl.close(sock)

      # ...but a NEW connection with the now-deactivated cert is refused.
      assert_cert_refused(ctx, identity: :client)
    end
  end

  describe "auth_match :all over [password, client_cert] (LB §3)" do
    setup ctx do
      other_user =
        create_proxy_user(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          display_name: "Other"
        })

      %{other_user: other_user, other_password: other_user.__metadata__[:plaintext_password]}
    end

    test ":all: cert-only 407s, same-user basic succeeds, different-user 407s",
         ctx do
      # Enforcement is CONNECTION-scoped (the request head that opens the
      # connection's traffic), matching the streaming path's auth model —
      # a 407 closes the connection, exactly as it does for plain-path
      # unauthenticated requests. Each attempt therefore uses a fresh
      # TLS connection.
      require_all_methods!(ctx.proxy_user, ctx.tenant)

      # 1. cert alone is no longer sufficient → 407 (connection then closes)
      assert {:ok, sock1} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp = request!(sock1, absolute_get(ctx.upstream.port, "/require-1", [], "close"))
      assert resp =~ "HTTP/1.1 407", "cert-only request must get 407, got: #{inspect(resp)}"
      :ssl.close(sock1)

      # 2. fresh connection, correct same-user credentials → success
      assert {:ok, sock2} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock2,
          absolute_get(
            ctx.upstream.port,
            "/require-2",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)],
            "close"
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "cert + SAME-user credentials must succeed, got: #{inspect(resp)}"

      :ssl.close(sock2)

      # 3. fresh connection, credentials resolving to a DIFFERENT proxy user → 407
      assert {:ok, sock3} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock3,
          absolute_get(
            ctx.upstream.port,
            "/require-3",
            [basic_auth_header(ctx.other_user.username, ctx.other_password)],
            "close"
          )
        )

      assert resp =~ "HTTP/1.1 407",
             "credentials of a different proxy user must get 407, got: #{inspect(resp)}"

      :ssl.close(sock3)

      # 4. the refusals were per-connection, not sticky: a fresh correct
      # connection still works.
      assert {:ok, sock4} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock4,
          absolute_get(
            ctx.upstream.port,
            "/require-4",
            [basic_auth_header(ctx.proxy_user.username, ctx.password)],
            "close"
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "a fresh correct connection must succeed after refusals, got: #{inspect(resp)}"

      :ssl.close(sock4)
    end

    test ":any: a Proxy-Authorization header does not displace the cert identity", ctx do
      # Under auth_match :any the cert identity is authoritative and the
      # header is NOT consulted for identity, so even another user's
      # credentials must not cause a 407.
      assert {:ok, sock} =
               MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"])

      resp =
        request!(
          sock,
          absolute_get(
            ctx.upstream.port,
            "/flag-off",
            [basic_auth_header(ctx.other_user.username, ctx.other_password)]
          )
        )

      assert String.starts_with?(resp, "HTTP/1.1 200"),
             "with the flag false the cert identity is authoritative, got: #{inspect(resp)}"

      :ssl.close(sock)
    end
  end

  # ── registration / store helpers (RED: modules do not exist yet) ─────────

  defp register_cert!(tenant, proxy_user, opts \\ []) do
    cert_pem = Keyword.get(opts, :cert_pem, MtlsFixtures.fixtures().client.cert_pem)

    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, %{
      name: "access cert #{System.unique_integer([:positive])}",
      cert_pem: cert_pem,
      proxy_user_id: proxy_user.id
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp refresh_cert_store! do
    :ok = ProxyClientCertStore.refresh()
  end

  defp deactivate_registration!(registration, tenant) do
    registration
    |> Ash.Changeset.for_update(:deactivate, %{})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  defp deactivate_proxy_user!(proxy_user, tenant) do
    proxy_user
    |> Ash.Changeset.for_update(:update, %{active: false})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  defp require_all_methods!(proxy_user, tenant) do
    proxy_user
    |> Ash.Changeset.for_update(:update, %{
      auth_methods: [:password, :client_cert],
      auth_match: :all
    })
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    refresh_cert_store!()
  end

  # ── refusal assertions ───────────────────────────────────────────────────

  defp assert_happy_baseline(ctx) do
    assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :client, alpn: ["http/1.1"]),
           "baseline: the TLS listener must serve the registered cert before " <>
             "a refusal can mean anything"

    resp = request!(sock, absolute_get(ctx.upstream.port, "/baseline"))
    assert String.starts_with?(resp, "HTTP/1.1 200")
    :ssl.close(sock)
  end

  defp assert_cert_refused(ctx, client_opts) do
    hits_before = :counters.get(ctx.upstream.hits, 1)

    case MtlsFixtures.mtls_client(ctx.port, Keyword.put(client_opts, :alpn, ["http/1.1"])) do
      {:error, reason} ->
        # Refused during the handshake — acceptable, as long as it is not a
        # dead listener.
        refute reason == :econnrefused

      {:ok, sock} ->
        # TLS 1.3 may complete the handshake before the server evaluates the
        # client cert — the contract then requires a close, never anonymous
        # service (FR-009).
        result = try_request(sock, absolute_get(ctx.upstream.port, "/must-not-serve"))
        :ssl.close(sock)

        assert match?({:error, _}, result),
               "an unmatched cert must never receive service (FR-009), got: #{inspect(result)}"
    end

    assert :counters.get(ctx.upstream.hits, 1) == hits_before,
           "a refused connection must never contact the upstream"
  end

  # ── raw HTTP-over-TLS client helpers ─────────────────────────────────────

  defp absolute_get(upstream_port, path, extra_headers \\ [], connection \\ "close") do
    headers =
      ["Host: 127.0.0.1:#{upstream_port}" | extra_headers] ++ ["Connection: #{connection}"]

    "GET http://127.0.0.1:#{upstream_port}#{path} HTTP/1.1\r\n" <>
      Enum.map_join(headers, "\r\n", & &1) <> "\r\n\r\n"
  end

  defp basic_auth_header(username, password) do
    "Proxy-Authorization: Basic " <> Base.encode64("#{username}:#{password}")
  end

  defp request!(sock, request) do
    case try_request(sock, request) do
      {:ok, response} -> response
      {:error, reason} -> flunk("proxied request failed: #{inspect(reason)}")
    end
  end

  defp try_request(sock, request) do
    case :ssl.send(sock, request) do
      :ok -> recv_response(sock)
      {:error, reason} -> {:error, reason}
    end
  end

  # Read one HTTP/1.1 response (head + Content-Length body), keep-alive safe.
  defp recv_response(sock, acc \\ <<>>) do
    if response_complete?(acc) do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, 5_000) do
        {:ok, bytes} -> recv_response(sock, acc <> bytes)
        {:error, :closed} when acc != <<>> -> {:ok, acc}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp response_complete?(<<>>), do: false

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        if bytes =~ ~r/transfer-encoding:\s*chunked/i do
          String.contains?(body, "0\r\n\r\n")
        else
          byte_size(body) >= content_length_of(head)
        end

      _ ->
        false
    end
  end

  defp content_length_of(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  # ── raw plain-HTTP upstream (also the FR-009 connect spy) ────────────────

  defp start_plain_upstream!(body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> h1_accept_loop(listener, hits, body) end)

    ExUnit.Callbacks.on_exit(fn -> :gen_tcp.close(listener) end)

    %{listener: listener, port: port, hits: hits, body: body}
  end

  defp h1_accept_loop(listener, hits, body) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> h1_serve_loop(s, body)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        h1_accept_loop(listener, hits, body)

      {:error, _} ->
        :ok
    end
  end

  defp h1_serve_loop(sock, body) do
    case read_h1_request(sock, <<>>) do
      :closed ->
        :ok

      {:ok, _head} ->
        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, body)
    end
  end

  defp read_h1_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        {:ok, head}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_request(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end
end
