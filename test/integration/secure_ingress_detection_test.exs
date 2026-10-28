defmodule AlterneraProxy.Integration.SecureIngressDetectionTest do
  @moduledoc """
  T008 — protocol detection matrix on the shared forward-proxy port, per
  `specs/029-secure-forward-proxy/contracts/listener_behavior.md` §1.

  TDD RED: written BEFORE the TLS accept path (T016+) and the plaintext
  policy (T020) exist. Today the listener's TLS branch answers a plain-text
  `HTTP/1.1 400` and closes (`http_proxy_server.ex`
  `handle_protocol_result({:ok, :tls, ...})`), so every
  `{:ok, _} = mtls_client(...)` assertion fails until the TLS path lands,
  and the `plaintext: :deny` cases fail until the policy lands.

  Style (reverse_proxy_tls_test.exs precedent): refusal tests first prove
  the listener is LIVE with a positive case, so a refusal can never be
  satisfied by a dead listener.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers

  alias AlterneraProxy.Test.MtlsFixtures

  @moduletag :integration
  @moduletag :secure_ingress
  @moduletag :use_traffic_repo

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  # Empty client SETTINGS frame: makes the h2c probe a well-formed H2
  # first flight (preface + SETTINGS), not just the bare preface.
  @h2_empty_settings <<0, 0, 0, 0x04, 0, 0, 0, 0, 0>>

  describe "detection matrix under the default (:allow) plaintext policy" do
    test "plain HTTP/1.1 absolute-form proxy request is answered (baseline)" do
      %{port: port} = start_forward_proxy!()

      assert_plain_path_answers(port)
    end

    test "TLS ClientHello enters the TLS accept path: handshake completes, ALPN http/1.1, endpoint cert served" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      # RED today: the TLS branch answers plain-400-and-close, so the
      # client handshake errors instead of completing.
      assert {:ok, sock} = MtlsFixtures.mtls_client(port, identity: :none, alpn: ["http/1.1"])

      assert :ssl.negotiated_protocol(sock) == {:ok, "http/1.1"}

      assert {:ok, peer_der} = :ssl.peercert(sock)

      expected_hash = :crypto.hash(:sha256, MtlsFixtures.fixtures().server.cert_der)
      assert :crypto.hash(:sha256, peer_der) == expected_hash

      :ssl.close(sock)
    end

    test "multi-byte unrecv round-trip: a complete request over the TLS session gets an HTTP response" do
      # Research R1 de-risk: the detector consumed the ClientHello bytes, so
      # the TLS path must push the FULL read buffer back with
      # :gen_tcp.unrecv/2 before :ssl.handshake/3. A completed handshake
      # plus a working request over the session proves no corruption.
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      %{port: port} = start_forward_proxy!()

      assert {:ok, sock} = MtlsFixtures.mtls_client(port, identity: :none, alpn: ["http/1.1"])

      :ok = :ssl.send(sock, plain_request_bytes())
      {_status, response} = read_response(:ssl, sock, 5_000)

      assert response =~ ~r"^HTTP/1\.[01] \d{3}",
             "expected an HTTP response over the TLS session, got: #{inspect(response)}"

      :ssl.close(sock)
    end

    test "h2c prior-knowledge preface follows today's behavior (not summarily closed)" do
      %{port: port} = start_forward_proxy!()

      sock = tcp_connect!(port)
      :ok = :gen_tcp.send(sock, @h2_preface <> @h2_empty_settings)

      # Guards "unchanged": today the preface dispatches into the H2 path.
      # Lenient on purpose — the server may answer (its SETTINGS) or wait
      # for more frames, but it must NOT summarily close the connection.
      result = :gen_tcp.recv(sock, 0, 2_000)

      refute result == {:error, :closed},
             "h2c preface must not be summarily closed under :allow"

      :gen_tcp.close(sock)

      # The acceptor survived.
      assert_plain_path_answers(port)
    end

    test "garbage first bytes never crash the acceptor" do
      %{port: port} = start_forward_proxy!()

      sock = tcp_connect!(port)
      :ok = :gen_tcp.send(sock, <<0xFF, 0x00, "junk-first-bytes">>)
      # Whatever today's behavior is (error response or close), drain it.
      _ = read_until_closed(:gen_tcp, sock, 2_000)
      :gen_tcp.close(sock)

      # Liveness: a well-formed plain request still gets answered.
      assert_plain_path_answers(port)
    end

    test "empty connection (connect-then-close) never crashes the acceptor" do
      %{port: port} = start_forward_proxy!()

      sock = tcp_connect!(port)
      :ok = :gen_tcp.close(sock)

      assert_plain_path_answers(port)
    end
  end

  describe "plaintext policy :deny" do
    test "plain HTTP gets a minimal 400 then close; TLS is unaffected" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      put_secure_ingress_config(plaintext: :deny)
      %{port: port} = start_forward_proxy!()

      # Baseline first: the TLS side of the port must be live and
      # unaffected by :deny (a dead listener cannot satisfy the refusal).
      assert {:ok, tls_sock} = MtlsFixtures.mtls_client(port, identity: :none)
      :ssl.close(tls_sock)

      sock = tcp_connect!(port)
      :ok = :gen_tcp.send(sock, plain_request_bytes())
      {status, data} = read_until_closed(:gen_tcp, sock, 4_000)

      assert data =~ ~r"^HTTP/1\.[01] 400",
             "expected a minimal 400 under plaintext :deny, got: #{inspect(data)}"

      assert status == :closed, "expected the connection to be closed after the 400"
    end

    test "h2c prior-knowledge preface is refused (closed, no HTTP answer)" do
      configure_endpoint_cert!()
      put_boot_feature(:secure_ingress, true)
      put_secure_ingress_config(plaintext: :deny)
      %{port: port} = start_forward_proxy!()

      # Baseline: TLS still handshakes under :deny.
      assert {:ok, tls_sock} = MtlsFixtures.mtls_client(port, identity: :none)
      :ssl.close(tls_sock)

      sock = tcp_connect!(port)
      :ok = :gen_tcp.send(sock, @h2_preface <> @h2_empty_settings)

      # Contract §1 deny column for h2c: log + telemetry + close (no 400,
      # no H2 SETTINGS exchange).
      {status, data} = read_until_closed(:gen_tcp, sock, 4_000)

      assert status == :closed, "expected the h2c connection to be closed under :deny"
      assert data == "", "expected no bytes before close, got: #{inspect(data)}"
    end

    test "plaintext :allow explicitly configured preserves today's plain behavior" do
      put_secure_ingress_config(plaintext: :allow)
      %{port: port} = start_forward_proxy!()

      assert_plain_path_answers(port)
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────

  # Absolute-form proxy request with no credentials. Today's listener
  # answers it (407 for unauthenticated) — callers assert only "an
  # HTTP/1.1 response came back", not the exact status.
  defp plain_request_bytes do
    "GET http://upstream.test.invalid/probe HTTP/1.1\r\n" <>
      "Host: upstream.test.invalid\r\n\r\n"
  end

  defp assert_plain_path_answers(port) do
    sock = tcp_connect!(port)
    :ok = :gen_tcp.send(sock, plain_request_bytes())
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
