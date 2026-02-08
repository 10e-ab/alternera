defmodule ReactiveProxy.Proxy.CertificateErrorTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.CertificateError

  describe "classify_ssl_error/1" do
    test "classifies TLS alert for unknown CA" do
      assert {:alert_unknown_ca, message} =
               CertificateError.classify_ssl_error({:tls_alert, {:unknown_ca, "details"}})

      assert message =~ "does not trust"
    end

    test "classifies TLS alert for bad certificate" do
      assert {:alert_bad_certificate, message} =
               CertificateError.classify_ssl_error({:tls_alert, {:bad_certificate, "details"}})

      assert message =~ "rejected"
    end

    test "classifies TLS alert for expired certificate" do
      assert {:alert_certificate_expired, message} =
               CertificateError.classify_ssl_error(
                 {:tls_alert, {:certificate_expired, "details"}}
               )

      assert message =~ "expired"
    end

    test "classifies TLS alert for protocol version" do
      assert {:protocol_version, message} =
               CertificateError.classify_ssl_error({:tls_alert, {:protocol_version, "details"}})

      assert message =~ "version mismatch"
    end

    test "classifies handshake failure as cipher mismatch" do
      assert {:cipher_mismatch, message} =
               CertificateError.classify_ssl_error({:tls_alert, {:handshake_failure, "details"}})

      assert message =~ "cipher mismatch"
    end

    test "classifies insufficient security as cipher mismatch" do
      assert {:cipher_mismatch, message} =
               CertificateError.classify_ssl_error(
                 {:tls_alert, {:insufficient_security, "details"}}
               )

      assert message =~ "stronger security"
    end

    test "classifies timeout errors" do
      assert {:handshake_timeout, message} = CertificateError.classify_ssl_error(:timeout)
      assert message =~ "timed out"

      assert {:handshake_timeout, _} = CertificateError.classify_ssl_error({:timeout, "details"})
    end

    test "classifies protocol version errors" do
      assert {:protocol_version, message} =
               CertificateError.classify_ssl_error(:protocol_version)

      assert message =~ "not supported"
    end

    test "classifies connection errors as unknown" do
      assert {:unknown, message} = CertificateError.classify_ssl_error(:closed)
      assert message =~ "closed"

      assert {:unknown, _} = CertificateError.classify_ssl_error({:error, :closed})
      assert {:unknown, _} = CertificateError.classify_ssl_error(:econnreset)
      assert {:unknown, _} = CertificateError.classify_ssl_error(:econnrefused)
    end

    test "classifies unknown TLS alerts" do
      assert {:unknown, message} =
               CertificateError.classify_ssl_error({:tls_alert, {:some_unknown_alert, "details"}})

      assert message =~ "TLS alert"
    end

    test "classifies generic unknown errors" do
      assert {:unknown, message} = CertificateError.classify_ssl_error(:some_random_error)
      assert message =~ "SSL handshake failed"
    end
  end

  describe "certificate error creation" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Test Tenant for SSL Errors #{System.unique_integer([:positive])}"
          },
          authorize?: false
        )

      {:ok, tenant: tenant}
    end

    test "creates upstream certificate error", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        host: "api.example.com",
        port: 443,
        error_direction: :upstream,
        error_type: :unknown_ca,
        error_message: "Certificate verification failed",
        occurred_at: DateTime.utc_now()
      }

      assert {:ok, error} = CertificateError.create(attrs, authorize?: false, tenant: tenant.id)
      assert error.error_direction == :upstream
      assert error.error_type == :unknown_ca
      assert error.host == "api.example.com"
    end

    test "creates client handshake error", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        host: "secure.example.com",
        port: 443,
        error_direction: :client_handshake,
        error_type: :alert_unknown_ca,
        error_message: "Client does not trust the proxy's CA certificate",
        occurred_at: DateTime.utc_now()
      }

      assert {:ok, error} = CertificateError.create(attrs, authorize?: false, tenant: tenant.id)
      assert error.error_direction == :client_handshake
      assert error.error_type == :alert_unknown_ca
      assert error.host == "secure.example.com"
    end

    test "defaults to upstream direction", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        host: "api.example.com",
        port: 443,
        error_type: :expired,
        error_message: "Certificate has expired",
        occurred_at: DateTime.utc_now()
      }

      assert {:ok, error} = CertificateError.create(attrs, authorize?: false, tenant: tenant.id)
      assert error.error_direction == :upstream
    end
  end

  describe "remediation suggestions" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Test Tenant for Remediation #{System.unique_integer([:positive])}"
          },
          authorize?: false
        )

      {:ok, tenant: tenant}
    end

    test "suggests remediation for upstream unknown_ca", %{tenant: tenant} do
      {:ok, error} =
        CertificateError.create(
          %{
            tenant_id: tenant.id,
            host: "api.example.com",
            port: 443,
            error_direction: :upstream,
            error_type: :unknown_ca,
            error_message: "Unknown CA",
            occurred_at: DateTime.utc_now()
          },
          authorize?: false,
          tenant: tenant.id
        )

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "Add the server's CA certificate"
      assert suggestion =~ "api.example.com"
    end

    test "suggests remediation for client handshake alert_unknown_ca", %{tenant: tenant} do
      {:ok, error} =
        CertificateError.create(
          %{
            tenant_id: tenant.id,
            host: "secure.example.com",
            port: 443,
            error_direction: :client_handshake,
            error_type: :alert_unknown_ca,
            error_message: "Client doesn't trust proxy CA",
            occurred_at: DateTime.utc_now()
          },
          authorize?: false,
          tenant: tenant.id
        )

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "Install the proxy's CA certificate"
      assert suggestion =~ "client devices"
      assert suggestion =~ "secure.example.com"
    end

    test "suggests remediation for client handshake timeout", %{tenant: tenant} do
      {:ok, error} =
        CertificateError.create(
          %{
            tenant_id: tenant.id,
            host: "slow.example.com",
            port: 443,
            error_direction: :client_handshake,
            error_type: :handshake_timeout,
            error_message: "SSL handshake timed out",
            occurred_at: DateTime.utc_now()
          },
          authorize?: false,
          tenant: tenant.id
        )

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "network connectivity"
      assert suggestion =~ "client SSL/TLS configuration"
    end

    test "suggests remediation for client handshake protocol version", %{tenant: tenant} do
      {:ok, error} =
        CertificateError.create(
          %{
            tenant_id: tenant.id,
            host: "old-client.example.com",
            port: 443,
            error_direction: :client_handshake,
            error_type: :protocol_version,
            error_message: "Protocol version mismatch",
            occurred_at: DateTime.utc_now()
          },
          authorize?: false,
          tenant: tenant.id
        )

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "Update client SSL/TLS version"
    end
  end

  describe "can_skip_verification calculation" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{
            name: "Test Tenant for Skip Verification #{System.unique_integer([:positive])}"
          },
          authorize?: false
        )

      {:ok, tenant: tenant}
    end

    test "allows skipping verification for upstream errors except revoked", %{tenant: tenant} do
      # Allowed to skip
      for error_type <- [:unknown_ca, :expired, :self_signed] do
        {:ok, error} =
          CertificateError.create(
            %{
              tenant_id: tenant.id,
              host: "test.example.com",
              port: 443,
              error_direction: :upstream,
              error_type: error_type,
              error_message: "Test error",
              occurred_at: DateTime.utc_now()
            },
            authorize?: false,
            tenant: tenant.id
          )

        error = Ash.load!(error, [:can_skip_verification])
        assert error.can_skip_verification == true
      end

      # Not allowed to skip (revoked)
      {:ok, error} =
        CertificateError.create(
          %{
            tenant_id: tenant.id,
            host: "revoked.example.com",
            port: 443,
            error_direction: :upstream,
            error_type: :revoked,
            error_message: "Certificate revoked",
            occurred_at: DateTime.utc_now()
          },
          authorize?: false,
          tenant: tenant.id
        )

      error = Ash.load!(error, [:can_skip_verification])
      refute error.can_skip_verification
    end

    test "does not allow skipping verification for client handshake errors", %{tenant: tenant} do
      for error_type <- [:alert_unknown_ca, :handshake_timeout, :protocol_version] do
        {:ok, error} =
          CertificateError.create(
            %{
              tenant_id: tenant.id,
              host: "client.example.com",
              port: 443,
              error_direction: :client_handshake,
              error_type: error_type,
              error_message: "Client handshake failed",
              occurred_at: DateTime.utc_now()
            },
            authorize?: false,
            tenant: tenant.id
          )

        error = Ash.load!(error, [:can_skip_verification])
        refute error.can_skip_verification
      end
    end
  end
end
