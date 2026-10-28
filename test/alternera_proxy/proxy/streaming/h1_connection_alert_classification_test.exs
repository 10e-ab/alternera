defmodule AlterneraProxy.Proxy.Streaming.H1ConnectionAlertClassificationTest do
  @moduledoc """
  `H1Connection.client_cert_rejection_alert?/1` — the discriminator that
  decides whether a TLS alert may be blamed on OUR client certificate.

  Why it exists (PR #85 review): both directions of failure surface as
  `{:tls_alert, {description, message}}` and SHARE descriptions —
  `certificate_expired` / `unknown_ca` describe either side's certificate.
  Classifying on the description alone reported "upstream rejected client
  certificate <fp>" when the truth was "WE could not verify the upstream's
  own server certificate", misdirecting whoever debugs the 502.

  The direction lives in OTP's alert text (verified on OTP 29):

    * we RECEIVED it  → "TLS client: In state connection received SERVER ALERT: …"
    * we GENERATED it → "TLS client: In state wait_cert_cr at … generated CLIENT ALERT: …"

  These tests use the exact strings OTP produced in live probes, so a
  future OTP wording change fails HERE (loudly) rather than silently
  degrading attribution in production.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H1Connection

  # Verbatim from an OTP 29 probe: server demands a client cert, we have none.
  @received_cert_required ~c"TLS client: In state connection received SERVER ALERT: Fatal - Certificate Required\n"

  # Verbatim from an OTP 29 probe: OUR verify_peer of the upstream's server
  # certificate failed against an empty trust store.
  @generated_unknown_ca ~c"TLS client: In state wait_cert_cr at ssl_handshake.erl:2249 generated CLIENT ALERT: Fatal - Unknown CA\n"

  describe "alerts the server sent us about a certificate" do
    test "certificate_required received from the server is a client-cert rejection" do
      assert H1Connection.client_cert_rejection_alert?(
               {:tls_alert, {:certificate_required, @received_cert_required}}
             )
    end

    test "other certificate descriptions received from the server also qualify" do
      for description <- [
            :bad_certificate,
            :unsupported_certificate,
            :certificate_revoked,
            :certificate_expired,
            :certificate_unknown,
            :unknown_ca,
            :access_denied,
            :decrypt_error
          ] do
        message = ~c"TLS client: In state connection received SERVER ALERT: Fatal - Whatever\n"

        assert H1Connection.client_cert_rejection_alert?({:tls_alert, {description, message}}),
               "expected #{inspect(description)} received from the server to qualify"
      end
    end
  end

  describe "alerts WE generated (our verification of THEIR certificate)" do
    test "unknown_ca we generated is NOT blamed on the client certificate" do
      refute H1Connection.client_cert_rejection_alert?(
               {:tls_alert, {:unknown_ca, @generated_unknown_ca}}
             )
    end

    test "certificate_expired we generated is NOT blamed on the client certificate" do
      # The sharpest case: same description as a genuine rejection, opposite
      # meaning — the UPSTREAM's certificate is expired, ours is fine.
      message =
        ~c"TLS client: In state wait_cert_cr at ssl_handshake.erl:2249 generated CLIENT ALERT: Fatal - Certificate Expired\n"

      refute H1Connection.client_cert_rejection_alert?(
               {:tls_alert, {:certificate_expired, message}}
             )
    end
  end

  describe "everything else" do
    test "non-certificate descriptions do not qualify even when server-sent" do
      message =
        ~c"TLS client: In state connection received SERVER ALERT: Fatal - Handshake Failure\n"

      refute H1Connection.client_cert_rejection_alert?(
               {:tls_alert, {:handshake_failure, message}}
             )

      refute H1Connection.client_cert_rejection_alert?({:tls_alert, {:protocol_version, message}})
    end

    test "non-alert reasons do not qualify" do
      refute H1Connection.client_cert_rejection_alert?(:closed)
      refute H1Connection.client_cert_rejection_alert?(:timeout)
      refute H1Connection.client_cert_rejection_alert?({:tls_connect_failed, :econnrefused})
    end

    test "binary (already-stringified) alert messages are handled" do
      assert H1Connection.client_cert_rejection_alert?(
               {:tls_alert, {:certificate_required, to_string(@received_cert_required)}}
             )
    end
  end
end
