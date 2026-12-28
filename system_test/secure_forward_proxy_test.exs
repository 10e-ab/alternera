# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()

# Client-identity fixtures (mtls_client/2, stranger_client/0). Not compiled
# in dev env, so loaded explicitly here (028 precedent).
Code.require_file("test/support/mtls_fixtures.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.SecureForwardProxyTest do
  @moduledoc """
  T030 — end-to-end validation of the secure forward-proxy listener against
  the LIVE proxy (specs/029-secure-forward-proxy/quickstart.md §§1–6, 8–9;
  §7 plaintext-deny lives in integration tests only — never flip it on the
  shared dev server).

  ADAPTIVE: a pre-run probe checks whether the live server terminates TLS
  on the proxy port. With `SECURE_INGRESS_CERTFILE/KEYFILE` configured the
  full §§2–6, 9 suite runs; without them the `:tls` tests are excluded and
  the `:no_tls` test asserts quickstart §8 instead (plain unchanged, TLS
  refused). §1 runs either way.

  Registrations and clients go through the live MCP endpoint on
  purpose: the write hooks then run in the PROXY's BEAM, so its
  ProxyClientCertStore refreshes synchronously (028 precedent). The §9
  expiry check runs `CertificateExpiryChecker.perform/1` in THIS node —
  the worker is pure DB, which both nodes share.

  TLS connections bind source 127.0.0.3 (the System Test tenant's alias,
  like the rest of the suite). Cert-authenticated connections ignore the
  source IP; the §2 no-cert equivalence deliberately leans on the seeded
  IP-auth user to prove "exactly as plain" (FR-010) — the basic-auth
  variant is covered by test/integration/secure_ingress_tls_accept_test.exs.

  Run with:
      ./system_test/run_system_test.sh system_test/secure_forward_proxy_test.exs
  Requires: proxy on :8888, Phoenix on :4000 (dev defaults) — see
  quickstart §0 for the env vars.
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias Alternera.SystemTest.SystemTestHelper
  alias Alternera.Test.MtlsFixtures
  alias Alternera.Workers.CertificateExpiryChecker

  @phoenix_port System.get_env("PHOENIX_PORT", "4000")
  @mcp_url "http://localhost:#{@phoenix_port}/mcp"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @bind_ip {127, 0, 0, 3}

  # Name prefix carried by every access cert this file registers, and the only
  # thing cleanup is allowed to delete — see delete_suite_access_certs/1.
  @suite_cert_prefix "sys-"

  setup_all do
    # §9 runs CertificateExpiryChecker.perform/1 IN THIS runner process;
    # the checker's DateTime math consults the configured time-zone database
    # (`:tz`), which the partial bootstrap does not start — the live server
    # always has it running.
    {:ok, _} = Application.ensure_all_started(:tz)

    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port #{@proxy_port} for system tests"
    end

    unless phoenix_running do
      raise "Phoenix must be running on port #{@phoenix_port} for the MCP steps"
    end

    {:ok, fx: MtlsFixtures.fixtures()}
  end

  setup %{fx: fx} do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    on_exit(fn -> delete_suite_access_certs(api_key) end)

    %{tenant: tenant, api_key: api_key, fx: fx}
  end

  # ---------------------------------------------------------------------------
  # MCP helpers (pattern: system_test/upstream_mtls_test.exs)
  # ---------------------------------------------------------------------------

  defp mcp_call(tool_name, arguments, api_key) do
    case Req.post(@mcp_url,
           json: %{
             jsonrpc: "2.0",
             id: System.unique_integer([:positive]),
             method: "tools/call",
             params: %{name: tool_name, arguments: %{input: arguments}}
           },
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, resp} -> resp
      {:error, reason} -> raise "MCP request failed: #{inspect(reason)}"
    end
  end

  defp assert_mcp_success(resp) do
    assert resp.status == 200, "Expected 200, got #{resp.status}: #{inspect(resp.body)}"
    result = resp.body["result"]
    assert is_map(result), "Expected result map, got: #{inspect(resp.body)}"
    [%{"text" => text} | _] = result["content"]
    refute result["isError"] == true, "Expected MCP success, got error: #{text}"
    Jason.decode!(text)
  end

  defp create_cert_user!(api_key, opts \\ []) do
    # A name is unique in its tenant, and a client that served traffic is
    # kept when the test deletes it, so every run needs names of its own.
    name = Keyword.get(opts, :display_name, "Secure ingress user")

    args = %{
      display_name: "#{name} #{Ecto.UUID.generate()}",
      auth_methods: Keyword.get(opts, :auth_methods, ["password", "client_cert"]),
      auth_match: Keyword.get(opts, :auth_match, "any")
    }

    user = assert_mcp_success(mcp_call("create_client", args, api_key))
    on_exit(fn -> mcp_call("delete_client", %{client_id: user["id"]}, api_key) end)
    user
  end

  defp register_cert!(api_key, cert_pem, client_id) do
    assert_mcp_success(
      mcp_call(
        "create_proxy_client_cert",
        %{
          name: "#{@suite_cert_prefix}access-#{System.unique_integer([:positive])}",
          cert_pem: cert_pem,
          client_id: client_id
        },
        api_key
      )
    )
  end

  # Every cert this file registers is named with the @suite_cert_prefix
  # ("sys-access-…" from register_cert!/3, "sys-expiring" from the §9 generate
  # step). Cleanup deletes ONLY those: the tenant also holds long-lived access
  # certs that belong to nobody here — the secure-relay instances register one
  # per tenant — and a blanket delete revokes them mid-suite, after which every
  # later request through a relay is refused at the handshake and the rest of
  # the run collapses. Matching on the prefix (rather than tracking ids) still
  # sweeps up certs left behind by a run that crashed before its on_exit.
  defp delete_suite_access_certs(api_key) do
    case mcp_call("list_proxy_client_certs", %{}, api_key) do
      %{status: 200, body: %{"result" => %{"content" => [%{"text" => text} | _]} = result}} ->
        unless result["isError"] == true do
          for %{"id" => id, "name" => name} <-
                Jason.decode!(text)["proxy_client_certificates"] || [],
              String.starts_with?(name, @suite_cert_prefix) do
            mcp_call("delete_proxy_client_cert", %{certificate_id: id}, api_key)
          end
        end

      _other ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # TLS leg client helpers (raw HTTP/1.1 over :ssl; integration-test pattern)
  # ---------------------------------------------------------------------------

  defp tls_connect(opts \\ []) do
    identity = Keyword.get(opts, :identity, :none)
    extra = Keyword.get(opts, :ssl_opts, [])

    MtlsFixtures.mtls_client(@proxy_port,
      identity: identity,
      alpn: ["http/1.1"],
      ssl_opts: [ip: @bind_ip] ++ extra
    )
  end

  defp absolute_get(upstream_port, path, extra_headers \\ [], connection \\ "close") do
    headers =
      ["Host: 127.0.0.1:#{upstream_port}" | extra_headers] ++ ["Connection: #{connection}"]

    "GET http://127.0.0.1:#{upstream_port}#{path} HTTP/1.1\r\n" <>
      Enum.map_join(headers, "\r\n", & &1) <> "\r\n\r\n"
  end

  defp basic_auth_header(username, password) do
    "Proxy-Authorization: Basic " <> Base.encode64("#{username}:#{password}")
  end

  defp try_request(sock, request) do
    case :ssl.send(sock, request) do
      :ok -> recv_response(sock)
      {:error, reason} -> {:error, reason}
    end
  end

  defp request!(sock, request) do
    case try_request(sock, request) do
      {:ok, response} -> response
      {:error, reason} -> flunk("proxied request failed: #{inspect(reason)}")
    end
  end

  defp recv_response(sock, acc \\ <<>>) do
    if response_complete?(acc) do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, 15_000) do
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

  # ---------------------------------------------------------------------------
  # In-test plain HTTP upstream (keep-alive capable)
  # ---------------------------------------------------------------------------

  defp start_plain_upstream!(body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    spawn(fn -> upstream_accept_loop(listener, body) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
    %{port: port, body: body}
  end

  defp upstream_accept_loop(listener, body) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handler =
          spawn(fn ->
            receive do
              {:go, s} -> upstream_serve_loop(s, body)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        upstream_accept_loop(listener, body)

      {:error, _} ->
        :ok
    end
  end

  defp upstream_serve_loop(sock, body) do
    case read_upstream_head(sock, <<>>) do
      :closed ->
        :ok

      :ok ->
        resp =
          "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\nConnection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        upstream_serve_loop(sock, body)
    end
  end

  defp read_upstream_head(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {_, 4} ->
        :ok

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_upstream_head(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end

  # ---------------------------------------------------------------------------
  # §1 plain traffic unchanged — runs regardless of TLS availability
  # ---------------------------------------------------------------------------

  test "§1 plain proxying is byte-for-byte business as usual" do
    # Local in-test upstream — no external network dependency (httpbin
    # timeouts made this flaky).
    upstream = start_plain_upstream!("secure-ingress-s1")

    assert {:ok, response, _test_id} =
             SystemTestHelper.make_proxy_request_bounded(
               [to: "http://127.0.0.1:#{upstream.port}/s1", method: :get],
               30_000
             )

    assert response.status == 200,
           "plain path must behave as before the feature, got #{response.status}"
  end

  # ---------------------------------------------------------------------------
  # §8 — only when the live server has NO endpoint cert (probe excluded :tls)
  # ---------------------------------------------------------------------------

  @tag :no_tls
  test "§8 without an endpoint cert: TLS refused, plain unaffected" do
    assert {:error, _reason} = tls_connect(),
           "with no SECURE_INGRESS_CERTFILE the TLS handshake must be refused"

    # Plain traffic on the same port keeps working (§1 already proved the
    # full round trip; this asserts the refusal did not wedge the acceptor).
    upstream = start_plain_upstream!("secure-ingress-s8")

    assert {:ok, %{status: 200}, _} =
             SystemTestHelper.make_proxy_request_bounded(
               [to: "http://127.0.0.1:#{upstream.port}/s8", method: :get],
               30_000
             )
  end

  # ---------------------------------------------------------------------------
  # §2 TLS, no client cert: per-request auth exactly as plain (FR-010)
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§2 TLS-to-proxy without a client cert authenticates exactly as plain" do
    upstream = start_plain_upstream!("secure-ingress-s2")

    assert {:ok, sock} = tls_connect()

    # Source 127.0.0.3 is the System Test tenant's IP-authed user — the
    # request needs no credentials, exactly as it wouldn't on the plain
    # leg from this source.
    response = request!(sock, absolute_get(upstream.port, "/s2"))
    assert String.starts_with?(response, "HTTP/1.1 200"), "got: #{inspect(response)}"
    assert response =~ upstream.body
    :ssl.close(sock)
  end

  # ---------------------------------------------------------------------------
  # §3 registered cert authenticates by itself; http:// stays plain upstream
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§3 a registered cert authenticates the connection with no credentials", %{
    api_key: api_key,
    fx: fx
  } do
    user = create_cert_user!(api_key)
    created = register_cert!(api_key, fx.client.cert_pem, user["id"])
    assert created["fingerprint_sha256"] == fx.client.fingerprint_sha256

    upstream = start_plain_upstream!("secure-ingress-s3")

    assert {:ok, sock} = tls_connect(identity: :client)

    # Absolute-form http:// through the TLS leg: upstream dialed PLAIN
    # (scheme rule R6) — the in-test upstream is plain TCP, so a 200 body
    # match proves both the cert auth and the scheme rule at once.
    response = request!(sock, absolute_get(upstream.port, "/s3"))
    assert String.starts_with?(response, "HTTP/1.1 200"), "got: #{inspect(response)}"
    assert response =~ upstream.body
    :ssl.close(sock)
  end

  # ---------------------------------------------------------------------------
  # §4 unknown cert refused post-handshake, never anonymous
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§4 an unregistered cert is refused and never downgraded to anonymous", %{
    api_key: api_key,
    fx: fx
  } do
    # Baseline first: the registered cert works, so the refusal below can
    # only mean refusal (not a dead TLS path).
    user = create_cert_user!(api_key)
    register_cert!(api_key, fx.client.cert_pem, user["id"])
    upstream = start_plain_upstream!("secure-ingress-s4")

    assert {:ok, ok_sock} = tls_connect(identity: :client)
    assert request!(ok_sock, absolute_get(upstream.port, "/s4-baseline")) =~ "HTTP/1.1 200"
    :ssl.close(ok_sock)

    # The stranger identity is never registered.
    case tls_connect(identity: :stranger) do
      {:error, _refused_in_handshake} ->
        :ok

      {:ok, sock} ->
        # TLS 1.3 can complete before the server evaluates the cert — the
        # connection must then be closed, never served (FR-009).
        result = try_request(sock, absolute_get(upstream.port, "/s4-must-not-serve"))
        :ssl.close(sock)
        assert match?({:error, _}, result), "unmatched cert was served: #{inspect(result)}"
    end
  end

  # ---------------------------------------------------------------------------
  # §5 deactivation refuses NEW connections only (FR-011)
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§5 deactivate: open connection keeps serving, new dial refused, activate resumes", %{
    api_key: api_key,
    fx: fx
  } do
    user = create_cert_user!(api_key)
    created = register_cert!(api_key, fx.client.cert_pem, user["id"])
    upstream = start_plain_upstream!("secure-ingress-s5")

    assert {:ok, sock} = tls_connect(identity: :client)
    assert request!(sock, absolute_get(upstream.port, "/s5-1", [], "keep-alive")) =~ "200"

    deactivated =
      assert_mcp_success(
        mcp_call("deactivate_proxy_client_cert", %{certificate_id: created["id"]}, api_key)
      )

    assert deactivated["active"] == false

    # FR-011: the OPEN connection is untouched...
    assert request!(sock, absolute_get(upstream.port, "/s5-2", [], "keep-alive")) =~ "200"
    :ssl.close(sock)

    # ...while a NEW dial with the same cert is refused.
    case tls_connect(identity: :client) do
      {:error, _} ->
        :ok

      {:ok, refused_sock} ->
        result = try_request(refused_sock, absolute_get(upstream.port, "/s5-3"))
        :ssl.close(refused_sock)
        assert match?({:error, _}, result), "deactivated cert was served: #{inspect(result)}"
    end

    # Activate: service resumes on a fresh dial.
    assert_mcp_success(
      mcp_call("activate_proxy_client_cert", %{certificate_id: created["id"]}, api_key)
    )

    assert {:ok, sock2} = tls_connect(identity: :client)
    assert request!(sock2, absolute_get(upstream.port, "/s5-4")) =~ "200"
    :ssl.close(sock2)
  end

  # ---------------------------------------------------------------------------
  # §6 auth_match :all over [password, client_cert] (require-both)
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§6 :all requires same-user credentials on the opening request", %{
    api_key: api_key,
    fx: fx
  } do
    user = create_cert_user!(api_key)
    password = user["password"]
    assert is_binary(password), "create_client must return the minted password"

    register_cert!(api_key, fx.client.cert_pem, user["id"])

    other = create_cert_user!(api_key, display_name: "Other user", auth_methods: ["password"])
    other_password = other["password"]

    upstream = start_plain_upstream!("secure-ingress-s6")

    # Flip to require-both.
    updated =
      assert_mcp_success(
        mcp_call(
          "update_client",
          %{
            client_id: user["id"],
            auth_methods: ["password", "client_cert"],
            auth_match: "all"
          },
          api_key
        )
      )

    assert updated["auth_match"] == "all"

    # Cert alone → 407 (connection closes).
    assert {:ok, sock1} = tls_connect(identity: :client)
    assert request!(sock1, absolute_get(upstream.port, "/s6-1")) =~ "HTTP/1.1 407"
    :ssl.close(sock1)

    # Cert + SAME-user credentials → 200, and a different user's → 407.
    assert {:ok, sock2} = tls_connect(identity: :client)

    assert request!(
             sock2,
             absolute_get(upstream.port, "/s6-2", [
               basic_auth_header(user["username"], password)
             ])
           ) =~ "HTTP/1.1 200"

    :ssl.close(sock2)

    assert {:ok, sock3} = tls_connect(identity: :client)

    assert request!(
             sock3,
             absolute_get(upstream.port, "/s6-3", [
               basic_auth_header(other["username"], other_password)
             ])
           ) =~ "HTTP/1.1 407"

    :ssl.close(sock3)

    # Back to :any — cert alone suffices again.
    assert_mcp_success(
      mcp_call(
        "update_client",
        %{
          client_id: user["id"],
          auth_methods: ["password", "client_cert"],
          auth_match: "any"
        },
        api_key
      )
    )

    assert {:ok, sock4} = tls_connect(identity: :client)
    assert request!(sock4, absolute_get(upstream.port, "/s6-4")) =~ "HTTP/1.1 200"
    :ssl.close(sock4)
  end

  # ---------------------------------------------------------------------------
  # §9 expiry warnings — exercised through the GENERATE tool (validity 10d)
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§9 a soon-expiring generated cert produces an expiry notification", %{
    api_key: api_key
  } do
    user = create_cert_user!(api_key, display_name: "Expiring cert user")

    generated =
      assert_mcp_success(
        mcp_call(
          "generate_proxy_client_cert",
          %{
            name: "#{@suite_cert_prefix}expiring",
            client_id: user["id"],
            validity_days: 10
          },
          api_key
        )
      )

    assert generated["private_key_pem"] =~ "PRIVATE KEY"

    # The expiry checker is pure DB work on the shared database — running
    # it in THIS node is equivalent to the live server's daily job.
    assert :ok = CertificateExpiryChecker.perform(%Oban.Job{args: %{}})

    notifications =
      assert_mcp_success(mcp_call("list_notifications", %{}, api_key))["notifications"] || []

    # The MCP notification formatter does not expose reference_id — match on
    # the metadata the checker stamps instead.
    expiry =
      Enum.find(notifications, fn n ->
        get_in(n, ["metadata", "cert_id"]) == generated["id"] and
          get_in(n, ["metadata", "cert_type"]) == "proxy_client_cert"
      end)

    assert expiry, "expected an expiry notification, got: #{inspect(notifications)}"
    assert expiry["link"] =~ "tenants_tab=clients"
  end
end

# Probe the live listener: does it terminate TLS on the proxy port?
# Excludes the :tls suite (runs §8's :no_tls instead) when it does not —
# see the moduledoc. The probe presents no client cert, so a completed (or
# post-handshake-closed) TLS session still counts as "TLS on".
tls_on? =
  case :ssl.connect(
         ~c"127.0.0.1",
         String.to_integer(System.get_env("PROXY_PORT", "8888")),
         [verify: :verify_none, active: false, mode: :binary],
         4_000
       ) do
    {:ok, sock} ->
      :ssl.close(sock)
      true

    {:error, _} ->
      false
  end

IO.puts("Secure ingress TLS on the live proxy: #{if tls_on?, do: "ENABLED", else: "DISABLED"}")

exclusions = if tls_on?, do: [:no_tls], else: [:tls]
ExUnit.configure(exclude: exclusions)

# Run the tests and exit with proper code (MANDATORY trailing runner — a
# file without it is marked PASSED with 0 tests).
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
