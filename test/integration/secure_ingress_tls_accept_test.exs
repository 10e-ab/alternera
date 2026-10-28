defmodule AlterneraProxy.Integration.SecureIngressTlsAcceptTest do
  @moduledoc """
  T009 — TLS accept path on the shared forward-proxy port, per
  `specs/029-secure-forward-proxy/contracts/listener_behavior.md` §2
  rows 1–4.

  TDD RED: written BEFORE the TLS accept path exists. Today the listener's
  TLS branch answers a plain-text `HTTP/1.1 400` and closes, so every
  `{:ok, _} = mtls_client(...)` assertion fails until T016+ land. The
  refusal rows (no certfile / unlicensed) are paired with a
  licensed-and-configured baseline so a refusal can never be satisfied by
  the TLS path simply not existing.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.RawTlsHello
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo

  describe "row 1: no certfile configured" do
    test "TLS handshake refused; plain traffic and the listener are unaffected" do
      put_secure_ingress_config(certfile: nil, keyfile: nil)
      isolate_generated_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      assert {:error, _reason} = MtlsFixtures.mtls_client(port, identity: :none)

      # Listener still alive and the plain path still answers.
      assert_plain_path_answers(port)
    end
  end

  describe "row 2: :secure_ingress license feature disabled" do
    test "TLS refused even with an endpoint cert configured; plain unaffected" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, false)
      %{port: port} = start_forward_proxy!()

      assert {:error, _reason} = MtlsFixtures.mtls_client(port, identity: :none)

      assert_plain_path_answers(port)
    end

    test "licensed + configured cert: TLS handshake completes (baseline for the refusal rows)" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      # RED today: no TLS accept path exists at all, so this baseline is
      # what distinguishes "refused by policy" from "refused because the
      # feature is missing".
      assert {:ok, sock} = MtlsFixtures.mtls_client(port, identity: :none)
      :ssl.close(sock)
    end
  end

  describe "row 3: handshake stall" do
    test "partial ClientHello is closed within the handshake timeout, without a plaintext HTTP answer" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      sock = tcp_connect!(port)
      # First 3 bytes of a TLS record header — classified :tls, then the
      # client goes silent. Contract: bounded handshake timeout (2s) then
      # close; never blocks the accept loop.
      :ok = :gen_tcp.send(sock, <<0x16, 0x03, 0x01>>)

      # Generous 8s ceiling over the 2s contract timeout to avoid flakes.
      {status, data} = read_until_closed(:gen_tcp, sock, 8_000)

      assert status == :closed,
             "expected the stalled handshake to be closed within the deadline"

      # The TLS path must not answer a TLS-classified connection with a
      # plaintext HTTP response (today's stub does exactly that — RED).
      refute data =~ "HTTP/1.1 400",
             "TLS-classified connection got a plaintext 400: #{inspect(data)}"

      # Accept loop not blocked.
      assert_plain_path_answers(port)
    end
  end

  describe "row 4: handshake completes with no client cert — per-request auth inside the tunnel" do
    setup do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)

      tenant = TestHelpers.create_tenant()
      proxy_user = TestHelpers.create_proxy_user(tenant)
      password = proxy_user.__metadata__[:plaintext_password]

      # Same belt-and-braces other auth tests use: make sure the shared
      # auth cache tables exist before the handler processes hit them.
      :ok = Authenticator.init_cache()

      upstream_port = start_upstream!()
      %{port: port} = start_forward_proxy!()

      %{
        port: port,
        upstream_port: upstream_port,
        proxy_user: proxy_user,
        password: password
      }
    end

    test "valid basic credentials are honored inside the tunnel (non-407, proxied 200)", ctx do
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      credentials = Base.encode64("#{ctx.proxy_user.username}:#{ctx.password}")

      request =
        "GET http://127.0.0.1:#{ctx.upstream_port}/hello HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{ctx.upstream_port}\r\n" <>
          "Proxy-Authorization: Basic #{credentials}\r\n\r\n"

      :ok = :ssl.send(sock, request)
      {_status, response} = read_response(:ssl, sock, 8_000)

      assert response =~ ~r"^HTTP/1\.[01] \d{3}",
             "expected an HTTP response inside the tunnel, got: #{inspect(response)}"

      refute response =~ ~r"^HTTP/1\.[01] 407",
             "valid credentials were rejected inside the tunnel: #{inspect(response)}"

      assert response =~ " 200 ",
             "expected the request to be proxied to the upstream, got: #{inspect(response)}"

      :ssl.close(sock)
    end

    test "missing credentials get a 407 inside the tunnel (auth runs exactly as on plain)", ctx do
      assert {:ok, sock} = MtlsFixtures.mtls_client(ctx.port, identity: :none, alpn: ["http/1.1"])

      request =
        "GET http://127.0.0.1:#{ctx.upstream_port}/hello HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{ctx.upstream_port}\r\n\r\n"

      :ok = :ssl.send(sock, request)
      {_status, response} = read_response(:ssl, sock, 8_000)

      assert response =~ ~r"^HTTP/1\.[01] 407",
             "expected a 407 for a credential-less request inside the tunnel, " <>
               "got: #{inspect(response)}"

      :ssl.close(sock)
    end
  end

  describe "ALPN" do
    test "client offering [h2, http/1.1] negotiates http/1.1 — never h2 on the proxy leg" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      assert {:ok, sock} =
               MtlsFixtures.mtls_client(port, identity: :none, alpn: ["h2", "http/1.1"])

      assert :ssl.negotiated_protocol(sock) == {:ok, "http/1.1"}

      :ssl.close(sock)
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────

  # Minimal in-test plain HTTP upstream: answers every request with a 200
  # and closes. Same spawn-per-connection shape as MtlsFixtures.mtls_server.
  defp start_upstream! do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    acceptor = spawn(fn -> upstream_accept_loop(listen) end)

    ExUnit.Callbacks.on_exit(fn ->
      :gen_tcp.close(listen)
      Process.exit(acceptor, :kill)
    end)

    port
  end

  defp upstream_accept_loop(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        spawn(fn -> upstream_serve(sock, "") end)
        upstream_accept_loop(listen)

      {:error, _closed} ->
        :ok
    end
  end

  defp upstream_serve(sock, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      body = "secure-ingress-upstream-ok"

      _ =
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
        )

      :gen_tcp.close(sock)
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, data} -> upstream_serve(sock, buffer <> data)
        {:error, _timeout_or_closed} -> :gen_tcp.close(sock)
      end
    end
  end

  # Absolute-form proxy request with no credentials: today's listener
  # answers it (407 for unauthenticated) — assert only "an HTTP/1.1
  # response came back".
  defp assert_plain_path_answers(port) do
    sock = tcp_connect!(port)

    :ok =
      :gen_tcp.send(
        sock,
        "GET http://upstream.test.invalid/probe HTTP/1.1\r\n" <>
          "Host: upstream.test.invalid\r\n\r\n"
      )

    {_status, response} = read_response(:gen_tcp, sock, 5_000)
    :gen_tcp.close(sock)

    assert response =~ ~r"^HTTP/1\.[01] \d{3}",
           "expected an HTTP/1.1 response on the plain path, got: #{inspect(response)}"

    response
  end

  # Read until a complete response head ("\r\n\r\n") is buffered, the peer
  # closes, or the deadline passes. `mod` is :gen_tcp or :ssl.
  defp read_response(mod, sock, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_read_response(mod, sock, deadline, "")
  end

  defp do_read_response(mod, sock, deadline, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        {:timeout, acc}
      else
        case mod.recv(sock, 0, remaining) do
          {:ok, data} -> do_read_response(mod, sock, deadline, acc <> data)
          {:error, :closed} -> {:closed, acc}
          {:error, :timeout} -> {:timeout, acc}
          {:error, _reason} -> {:closed, acc}
        end
      end
    end
  end

  describe "TLS 1.2 handshake signatures (F34)" do
    @insufficient_security 71
    @sha1_schemes [:rsa_pkcs1_sha1, :ecdsa_sha1, :rsa_pkcs1_md5]

    # The endpoint fixture's own certificate is SHA-1 signed (pkix_test_data's
    # default digest), and RFC 5246 §7.4.2 applies the client's offer to the
    # served chain as well — so an offer here has to carry `RSA+SHA1` to get
    # past the chain check at all. What is under test is the signature the
    # server then produces for the key exchange.
    @rsa_sha1 {2, 1}

    setup do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      start_forward_proxy!()
    end

    test "SHA-1 is never the handshake signature", ctx do
      # Baseline: with SHA-2 also on offer the door answers, and picks SHA-2.
      assert {:signed_with, scheme} =
               RawTlsHello.signature_scheme(ctx.port, "localhost", [{6, 1}, {4, 1}, @rsa_sha1])

      refute scheme in @sha1_schemes

      # A client whose only usable scheme is SHA-1 is refused outright.
      assert {:alert, 2, @insufficient_security} =
               RawTlsHello.signature_scheme(ctx.port, "localhost", [@rsa_sha1])

      # And the offer testssl is left with at the end of its walk — the one
      # that used to be answered with RSA+SHA1. `signature_algs_cert` is set
      # on this door so SHA-1-signed CLIENT certificates keep authenticating,
      # and before OTP 29.1.1 the handshake signature was picked out of that
      # list too, which left SHA-224 reachable here. OTP 29.1.1 picks it from
      # `signature_algs` alone and refuses the offer, as the reverse listener
      # does. The outcome is asserted rather than tolerated — a permissive
      # `case` here hid the SHA-224 answer until 2026-08-27 — so the next
      # change in OTP's selection fails here too. See
      # TLSConfig.server_signature_algs_cert/0.
      assert {:alert, 2, @insufficient_security} =
               RawTlsHello.signature_scheme(
                 ctx.port,
                 "localhost",
                 RawTlsHello.legacy_only_offer()
               )
    end
  end

  # Drain everything until the peer closes or the deadline passes.
  # Returns {:closed | :timeout, all_bytes}.
  defp read_until_closed(mod, sock, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_read_until_closed(mod, sock, deadline, "")
  end

  defp do_read_until_closed(mod, sock, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:timeout, acc}
    else
      case mod.recv(sock, 0, min(remaining, 500)) do
        {:ok, data} -> do_read_until_closed(mod, sock, deadline, acc <> data)
        {:error, :closed} -> {:closed, acc}
        {:error, :timeout} -> do_read_until_closed(mod, sock, deadline, acc)
        {:error, _reason} -> {:closed, acc}
      end
    end
  end
end
