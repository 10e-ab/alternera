defmodule AlterneraProxy.Proxy.ProxyHelpersErrorBodyTest do
  @moduledoc """
  Covers the client-facing text `ProxyHelpers.format_error_reason/1` puts in a
  502 body, with the emphasis on TLS handshake failures: those used to fall
  through to the catch-all, so an expired certificate, a hostname mismatch and
  an unknown CA all reached the operator as one uninformative sentence.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ProxyHelpers

  @generic "An unexpected error occurred while connecting to the upstream server"

  describe "TLS handshake failures carry the certificate reason" do
    test "an expired certificate names the expiry" do
      reason = {:tls_alert, {:certificate_expired, ~c"TLS client: certificate expired"}}

      assert ProxyHelpers.format_error_reason(reason) ==
               "TLS handshake failed - Certificate has expired"
    end

    test "an unknown CA names the authority" do
      reason = {:tls_alert, {:unknown_ca, ~c"TLS client: unknown ca"}}

      assert ProxyHelpers.format_error_reason(reason) ==
               "TLS handshake failed - Certificate signed by unknown authority"
    end

    test "a hostname mismatch is distinguished from a generic bad certificate" do
      reason = {:tls_alert, {:bad_certificate, ~c"hostname_check_failed"}}

      assert ProxyHelpers.format_error_reason(reason) ==
               "TLS handshake failed - Certificate does not match the requested hostname"
    end

    test "a self-signed peer is named" do
      reason = {:tls_alert, {:handshake_failure, ~c"selfsigned_peer"}}

      assert ProxyHelpers.format_error_reason(reason) ==
               "TLS handshake failed - Self-signed certificate rejected"
    end

    test "no TLS alert reaches the catch-all" do
      alerts = [
        {:tls_alert, {:certificate_expired, ~c"expired"}},
        {:tls_alert, {:unknown_ca, ~c"unknown ca"}},
        {:tls_alert, {:bad_certificate, ~c"selfsigned_peer"}},
        {:tls_alert, {:handshake_failure, ~c"unknown_ca"}}
      ]

      for alert <- alerts do
        refute ProxyHelpers.format_error_reason(alert) == @generic
      end
    end
  end

  describe "dial wrappers are unwrapped" do
    test "a reason still wrapped by the dial path is described, not generic" do
      # `connect.ex` unwraps `{:connect_failed, reason}` before formatting, but
      # the wrapper reaching here must not degrade to the catch-all.
      wrapped = {:connect_failed, {:tls_alert, {:certificate_expired, ~c"expired"}}}

      assert ProxyHelpers.format_error_reason(wrapped) ==
               "TLS handshake failed - Certificate has expired"
    end

    test "a TLS-specific wrapper is described too" do
      wrapped = {:tls_connect_failed, {:tls_alert, {:unknown_ca, ~c"unknown ca"}}}

      assert ProxyHelpers.format_error_reason(wrapped) ==
               "TLS handshake failed - Certificate signed by unknown authority"
    end
  end

  describe "existing transport reasons are unchanged" do
    test "plain atoms keep their established wording" do
      assert ProxyHelpers.format_error_reason(:econnrefused) ==
               "Connection refused - The upstream server is not accepting connections"

      assert ProxyHelpers.format_error_reason(:nxdomain) ==
               "DNS resolution failed - Could not resolve the upstream server hostname"

      assert ProxyHelpers.format_error_reason(:closed) ==
               "Connection closed - The upstream server closed the connection unexpectedly"
    end

    test "an unrecognised reason still falls back to the generic sentence" do
      assert ProxyHelpers.format_error_reason({:something_new, :entirely}) == @generic
    end
  end

  describe "format_error_body/4 renders the reason in each format" do
    test "the JSON body carries the classified TLS reason" do
      reason = {:tls_alert, {:certificate_expired, ~c"expired"}}
      body = ProxyHelpers.format_error_body(502, "Bad Gateway", reason, :json)

      assert %{"error" => "Bad Gateway", "status" => 502, "reason" => rendered} =
               Jason.decode!(body)

      assert rendered == "TLS handshake failed - Certificate has expired"
    end

    test "the text body carries it too" do
      reason = {:tls_alert, {:unknown_ca, ~c"unknown ca"}}
      body = ProxyHelpers.format_error_body(502, "Bad Gateway", reason, :text)

      assert body =~ "Certificate signed by unknown authority"
    end
  end

  # F24: every caller closes the socket after an error answer, so the answer
  # must say so, with a body (a detailed reason) and without one.
  describe "send_error_response/5 says the connection closes" do
    test "a bodyless answer" do
      assert answer_of(&ProxyHelpers.send_error_response(&1, 400, "Bad Request")) =~
               ~r/\AHTTP\/1\.1 400 Bad Request\r\n.*Connection: close\r\n\r\n\z/s
    end

    test "an answer with a detailed body" do
      answer =
        answer_of(&ProxyHelpers.send_error_response(&1, 502, "Bad Gateway", [], :econnrefused))

      assert answer =~ "HTTP/1.1 502 Bad Gateway\r\n"
      assert answer =~ "Connection: close\r\n"
      refute answer =~ "keep-alive"
    end
  end

  describe "refuse_inbound_protocol/1" do
    test "is a 403 naming the refusal, with Connection: close" do
      answer = answer_of(&ProxyHelpers.refuse_inbound_protocol/1)

      assert answer =~ ~r/\AHTTP\/1\.1 403 Forbidden\r\n/
      assert answer =~ "Connection: close\r\n"

      assert answer =~
               ~r/\r\n\r\nInbound protocol not allowed for this tenant \(inbound_protocol_not_allowed\)\z/
    end
  end

  defp answer_of(send) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listener)

    send.(server)
    :ok = :gen_tcp.close(server)
    :ok = :gen_tcp.close(listener)

    answer = read_all(client, "")
    :gen_tcp.close(client)
    answer
  end

  defp read_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, data} -> read_all(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
