defmodule AlterneraProxy.Proxy.UpstreamFailureTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.UpstreamFailure

  describe "classify_tls_error/1" do
    test "hostname mismatch gets its own error_type" do
      alert =
        {:tls_alert,
         {:bad_certificate,
          ~c"... {bad_cert, {hostname_check_failed, {requested,\"a\"}, {received, []}}}"}}

      assert {:hostname_mismatch, msg} = UpstreamFailure.classify_tls_error(alert)
      assert msg =~ "does not match the requested hostname"
    end

    test "self-signed / unknown CA / expired keep their types" do
      assert {:self_signed, _} =
               UpstreamFailure.classify_tls_error(
                 {:tls_alert, {:bad_certificate, ~c"{bad_cert, selfsigned_peer}"}}
               )

      assert {:unknown_ca, _} =
               UpstreamFailure.classify_tls_error({:tls_alert, {:unknown_ca, ~c"..."}})

      assert {:expired, _} =
               UpstreamFailure.classify_tls_error({:tls_alert, {:certificate_expired, ~c"..."}})
    end
  end

  describe "describe/1" do
    test "names common transport failures" do
      assert UpstreamFailure.describe(:econnrefused) == "connection refused"
      assert UpstreamFailure.describe(:nxdomain) == "DNS name not found"
      assert UpstreamFailure.describe(:etimedout) == "connection timed out"
      assert UpstreamFailure.describe(:settings_timeout) =~ "SETTINGS"
    end

    test "names an origin that answered the h2c preface with HTTP/1.1, cached or fresh" do
      words = UpstreamFailure.describe(:h2c_answered_http1)
      assert words =~ "h2c"
      refute words =~ "unreachable"
      assert UpstreamFailure.describe({:alpn_no_h2_cached, :h2c_answered_http1}) == words
    end

    test "unwraps the connect-path wrapper tuples" do
      assert UpstreamFailure.describe({:tls_connect_failed, {:connect_failed, :econnrefused}}) ==
               "connection refused"

      assert UpstreamFailure.describe({:pool_acquire, :nxdomain}) == "DNS name not found"
    end

    test "names policy/config failures instead of calling them unreachable" do
      assert UpstreamFailure.describe({:ssrf_blocked, :private_ip}) =~ "SSRF"

      # A host SSRF protection could not resolve is a DNS failure to the
      # client, not a policy block
      assert UpstreamFailure.describe({:ssrf_blocked, :dns_resolution_failed}) ==
               "DNS resolution failed"

      assert UpstreamFailure.describe({:tls_verification_failed, :db_down}) =~ "TLS verification"
      assert UpstreamFailure.describe({:tls_opts_unavailable, :db_down}) =~ "TLS verification"
    end

    test "unknown internal terms never leak via inspect" do
      assert UpstreamFailure.describe({:weird, %{secret: "x"}}) == "upstream unreachable"
    end
  end

  describe "dial_failure_body/3" do
    test "TLS failures carry the classified certificate reason" do
      alert = {:tls_alert, {:certificate_expired, ~c"..."}}

      assert UpstreamFailure.dial_failure_body("api.example.com", 443, alert) ==
               "TLS handshake failed for api.example.com:443 - Certificate has expired"
    end

    test "transport failures carry the concrete cause, unwrapping wrappers" do
      assert UpstreamFailure.dial_failure_body("h", 80, {:tls_connect_failed, :econnrefused}) ==
               "Upstream connect failed for h:80 - connection refused"
    end

    test "an origin that answered the h2c preface with HTTP/1.1 did not fail to connect" do
      for reason <- [
            :h2c_answered_http1,
            {:holder_acquire_failed, {:alpn_no_h2_cached, :h2c_answered_http1}}
          ] do
        body = UpstreamFailure.dial_failure_body("h", 80, reason)
        assert body =~ "Upstream h:80 speaks HTTP/1.1 only"
        refute body =~ "connect failed"
      end
    end
  end
end
