defmodule AlterneraProxy.Proxy.CertificateErrorTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Proxy.CertificateError
  alias AlterneraProxy.Proxy.UpstreamFailure
  alias Ash.Resource.Info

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

    # Alert texts below are verbatim OTP 29.1.1 output for the MITM leg.

    test "certificate_unknown received from the client (Java) is a Client: Unknown CA" do
      reason =
        {:tls_alert,
         {:certificate_unknown,
          ~c"TLS server: In state wait_finished received CLIENT ALERT: Fatal - Certificate Unknown"}}

      assert {:alert_unknown_ca, message} = CertificateError.classify_ssl_error(reason)
      assert message =~ "certificate_unknown"
      assert message =~ "does not trust the proxy's CA certificate"
    end

    test "certificate_unknown raised by the proxy itself is not blamed on the client's trust" do
      reason =
        {:tls_alert,
         {:certificate_unknown,
          ~c"TLS server: In state certify at ssl_handshake.erl:2100 generated SERVER ALERT: Fatal - Certificate Unknown\n"}}

      assert {:unknown, "TLS alert raised by the proxy: :certificate_unknown"} =
               CertificateError.classify_ssl_error(reason)
    end

    test "TLS 1.3 bad_record_mac on a plaintext alert in wait_finished (curl) is a Client: Unknown CA" do
      reason =
        {:tls_alert,
         {:bad_record_mac,
          ~c"TLS server: In state wait_finished at tls_record_1_3.erl:223 generated SERVER ALERT: Fatal - Bad Record MAC\n {record_type_mismatch,21}"}}

      assert {:alert_unknown_ca, message} = CertificateError.classify_ssl_error(reason)
      assert message =~ "TLS 1.3"
      assert message =~ "could not be read (bad_record_mac)"
      assert message =~ "does not trust the proxy's CA certificate"
    end

    test "bad_record_mac without the plaintext-alert marker stays unknown" do
      reason =
        {:tls_alert,
         {:bad_record_mac,
          ~c"TLS server: In state wait_finished at tls_record_1_3.erl:200 generated SERVER ALERT: Fatal - Bad Record MAC\n decryption_failed"}}

      assert {:unknown, "TLS alert raised by the proxy: :bad_record_mac"} =
               CertificateError.classify_ssl_error(reason)
    end

    test "bad_record_mac outside wait_finished stays unknown" do
      reason =
        {:tls_alert,
         {:bad_record_mac,
          ~c"TLS server: In state connection at tls_record_1_3.erl:223 generated SERVER ALERT: Fatal - Bad Record MAC\n {record_type_mismatch,21}"}}

      assert {:unknown, _} = CertificateError.classify_ssl_error(reason)
    end

    test "unrecognised alerts name the side that raised them" do
      received =
        {:tls_alert,
         {:decode_error,
          ~c"TLS server: In state hello received CLIENT ALERT: Fatal - Decode Error\n"}}

      assert {:unknown, "TLS alert received from the client: :decode_error"} =
               CertificateError.classify_ssl_error(received)

      assert {:unknown, "TLS alert: :some_unknown_alert"} =
               CertificateError.classify_ssl_error({:tls_alert, {:some_unknown_alert, "details"}})
    end

    test "alert text that is not valid chardata stays unknown instead of raising" do
      for text <- [[{:not, :chardata}], [0xD800], [-1]] do
        assert {:unknown, "TLS alert: :certificate_unknown"} =
                 CertificateError.classify_ssl_error({:tls_alert, {:certificate_unknown, text}})

        assert {:unknown, "TLS alert: :bad_record_mac"} =
                 CertificateError.classify_ssl_error({:tls_alert, {:bad_record_mac, text}})
      end
    end

    test "a close with no alert stays unknown" do
      assert {:unknown, "Connection closed during SSL handshake"} =
               CertificateError.classify_ssl_error(:closed)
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

      assert {:ok, error} =
               CertificateError
               |> Ash.Changeset.for_create(:create, attrs, authorize?: false, tenant: tenant.id)
               |> Ash.create()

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

      assert {:ok, error} =
               CertificateError
               |> Ash.Changeset.for_create(:create, attrs, authorize?: false, tenant: tenant.id)
               |> Ash.create()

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

      assert {:ok, error} =
               CertificateError
               |> Ash.Changeset.for_create(:create, attrs, authorize?: false, tenant: tenant.id)
               |> Ash.create()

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
        CertificateError
        |> Ash.Changeset.for_create(
          :create,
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
        |> Ash.create()

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "Add the server's CA certificate"
      assert suggestion =~ "api.example.com"
    end

    test "suggests remediation for client handshake alert_unknown_ca", %{tenant: tenant} do
      {:ok, error} =
        CertificateError
        |> Ash.Changeset.for_create(
          :create,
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
        |> Ash.create()

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "Install the proxy's CA certificate"
      assert suggestion =~ "client devices"
      assert suggestion =~ "secure.example.com"
    end

    test "suggests remediation for client handshake timeout", %{tenant: tenant} do
      {:ok, error} =
        CertificateError
        |> Ash.Changeset.for_create(
          :create,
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
        |> Ash.create()

      error = Ash.load!(error, [:remediation_suggestion])
      suggestion = error.remediation_suggestion

      assert suggestion =~ "network connectivity"
      assert suggestion =~ "client SSL/TLS configuration"
    end

    test "suggests remediation for client handshake protocol version", %{tenant: tenant} do
      {:ok, error} =
        CertificateError
        |> Ash.Changeset.for_create(
          :create,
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
        |> Ash.create()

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
          CertificateError
          |> Ash.Changeset.for_create(
            :create,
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
          |> Ash.create()

        error = Ash.load!(error, [:can_skip_verification])
        assert error.can_skip_verification == true
      end

      # Not allowed to skip (revoked)
      {:ok, error} =
        CertificateError
        |> Ash.Changeset.for_create(
          :create,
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
        |> Ash.create()

      error = Ash.load!(error, [:can_skip_verification])
      refute error.can_skip_verification
    end

    test "does not allow skipping verification for client handshake errors", %{tenant: tenant} do
      for error_type <- [:alert_unknown_ca, :handshake_timeout, :protocol_version] do
        {:ok, error} =
          CertificateError
          |> Ash.Changeset.for_create(
            :create,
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
          |> Ash.create()

        error = Ash.load!(error, [:can_skip_verification])
        refute error.can_skip_verification
      end
    end
  end

  # The recorders write `certificate_errors` rows through raw
  # `TrafficRepo.insert_all` (CertificateErrorRecorder), which bypasses Ash
  # validation entirely. Nothing at write time notices an error_type that the
  # resource never declared, so the constraint list silently drifts away from
  # the vocabulary the proxy actually produces. These tests are the missing
  # write-side check: every value the codebase can write must be declared.
  describe "error_type vocabulary" do
    test "every error_type literal written in lib/ is inside the one_of constraint" do
      allowed = allowed_error_types()

      written =
        "lib/**/*.ex"
        |> Path.wildcard()
        |> Enum.flat_map(fn path ->
          ~r/error_type:\s*:([a-z_0-9]+)/
          |> Regex.scan(File.read!(path), capture: :all_but_first)
          |> Enum.map(fn [name] -> {path, String.to_atom(name)} end)
        end)

      # Guard against the scan silently matching nothing (e.g. a refactor that
      # renames the key) and passing vacuously.
      assert written != []

      undeclared = Enum.reject(written, fn {_path, type} -> type in allowed end)

      assert undeclared == [],
             "these error_type values are written in lib/ but are not in the " <>
               "CertificateError one_of constraint: #{inspect(undeclared)}"
    end

    test "every literal attribute in a certificate-error attrs map satisfies its constraint" do
      allowed = allowed_error_types()
      {min_port, max_port} = allowed_port_range()

      maps = certificate_error_attrs_maps()

      # The scan keys off the :error_direction + :error_type key pair, so a
      # rename would silently find nothing and pass vacuously.
      assert maps != []

      violations =
        Enum.flat_map(maps, fn {path, pairs} ->
          Enum.flat_map(pairs, fn
            {:error_type, type} when is_atom(type) ->
              if type in allowed, do: [], else: [{path, :error_type, type}]

            {:port, port} when is_integer(port) ->
              if port >= min_port and port <= max_port,
                do: [],
                else: [{path, :port, port}]

            _ ->
              []
          end)
        end)

      assert violations == [],
             "these literal values are written into certificate_errors but are " <>
               "outside the attribute constraints declared on CertificateError: " <>
               inspect(violations)
    end

    test "every classify_ssl_error/1 outcome is inside the one_of constraint" do
      allowed = allowed_error_types()

      reasons = [
        {:tls_alert, {:unknown_ca, "details"}},
        {:tls_alert, {:bad_certificate, "details"}},
        {:tls_alert, {:certificate_expired, "details"}},
        {:tls_alert, {:protocol_version, "details"}},
        {:tls_alert, {:handshake_failure, "details"}},
        {:tls_alert, {:insufficient_security, "details"}},
        {:tls_alert, {:some_future_alert, "details"}},
        {:tls_alert,
         {:certificate_unknown, ~c"received CLIENT ALERT: Fatal - Certificate Unknown"}},
        {:tls_alert, {:certificate_unknown, ~c"generated SERVER ALERT"}},
        {:tls_alert,
         {:bad_record_mac,
          ~c"In state wait_finished generated SERVER ALERT {record_type_mismatch,21}"}},
        {:tls_alert, {:bad_record_mac, "details"}},
        :timeout,
        {:timeout, "details"},
        :protocol_version,
        {:protocol_version, "details"},
        :closed,
        {:error, :closed},
        :econnreset,
        :econnrefused,
        :some_unclassified_reason
      ]

      for reason <- reasons do
        {type, _message} = CertificateError.classify_ssl_error(reason)

        assert type in allowed,
               "classify_ssl_error(#{inspect(reason)}) returned #{inspect(type)}, " <>
                 "which is not in the error_type one_of constraint"
      end
    end

    test "every classify_tls_error/1 outcome is inside the one_of constraint" do
      allowed = allowed_error_types()

      reasons = [
        {:tls_alert, {:unknown_ca, "details"}},
        {:tls_alert, {:bad_certificate, "hostname_check_failed"}},
        {:tls_alert, {:bad_certificate, "selfsigned_peer"}},
        {:tls_alert, {:bad_certificate, "unknown_ca"}},
        {:tls_alert, {:bad_certificate, "something else"}},
        {:tls_alert, {:certificate_expired, "details"}},
        {:tls_alert, {:handshake_failure, "selfsigned_peer"}},
        {:tls_alert, {:handshake_failure, "unknown_ca"}},
        {:tls_alert, {:handshake_failure, "something else"}},
        {:tls_alert, {:some_future_alert, "details"}},
        :econnrefused,
        :some_unclassified_reason
      ]

      for reason <- reasons do
        {type, _message} = UpstreamFailure.classify_tls_error(reason)

        assert type in allowed,
               "classify_tls_error(#{inspect(reason)}) returned #{inspect(type)}, " <>
                 "which is not in the error_type one_of constraint"
      end
    end
  end

  # SecureIngress records a refused client certificate with
  # `error_type: :proxy_client_cert_rejected`. The write goes in raw, so the
  # only thing that proves the value is usable is reading it back the way the
  # monitor UI and JSON:API do.
  describe "proxy_client_cert_rejected round trip" do
    setup do
      {:ok, tenant} =
        Tenant.create(
          %{name: "Test Tenant for Cert Refusals #{System.unique_integer([:positive])}"},
          authorize?: false
        )

      {:ok, tenant: tenant}
    end

    test "a raw recorder-shaped insert reads back through Ash", %{tenant: tenant} do
      id = Uniq.UUID.uuid7()
      now = DateTime.utc_now()

      # Mirrors CertificateErrorRecorder.attrs_to_db_record/3: atoms dumped to
      # strings, straight into the table with no Ash validation in the way.
      {1, _} =
        Repo.insert_all("certificate_errors", [
          %{
            id: Ecto.UUID.dump!(id),
            tenant_id: Ecto.UUID.dump!(tenant.id),
            host: "203.0.113.7",
            port: 443,
            error_direction: "client_handshake",
            error_type: "proxy_client_cert_rejected",
            error_message: "client certificate AA:BB refused at the proxy TLS endpoint: inactive",
            server_certificate_pem: nil,
            server_certificate_chain: [],
            occurred_at: now,
            inserted_at: now,
            updated_at: now,
            instance_id: InstanceIdentity.id()
          }
        ])

      assert {:ok, error} =
               Ash.get(CertificateError, id, authorize?: false, tenant: tenant.id)

      assert error.error_type == :proxy_client_cert_rejected
      assert error.error_direction == :client_handshake

      # The primary read the monitor and JSON:API use must return it too.
      assert [^id] =
               CertificateError
               |> Ash.read!(authorize?: false, tenant: tenant.id)
               |> Enum.map(& &1.id)

      error = Ash.load!(error, [:remediation_suggestion, :can_skip_verification])

      # The value-specific clause fired, not the "Review error details for ..."
      # catch-all that swallowed it before it was declared.
      refute error.remediation_suggestion =~ "Review error details"
      assert error.remediation_suggestion =~ "registration"
      assert error.remediation_suggestion =~ "203.0.113.7"
      refute error.can_skip_verification
    end
  end

  defp allowed_error_types do
    CertificateError
    |> Info.attribute(:error_type)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
  end

  defp allowed_port_range do
    constraints =
      CertificateError
      |> Info.attribute(:port)
      |> Map.fetch!(:constraints)

    {Keyword.fetch!(constraints, :min), Keyword.fetch!(constraints, :max)}
  end

  # The recording sites build their attrs in two shapes - inline in the
  # `CertificateErrorRecorder.create/1` call, or bound to a variable first
  # (SecureIngress does the latter). Keying off the `:error_direction` +
  # `:error_type` key pair finds both, and finds a third shape nobody has
  # written yet. Returns `{path, [{key, literal_value}]}` per map.
  defp certificate_error_attrs_maps do
    "lib/**/*.ex"
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      path
      |> File.read!()
      |> Code.string_to_quoted!()
      |> Macro.prewalker()
      |> Enum.filter(&certificate_error_attrs_map?/1)
      |> Enum.map(fn {:%{}, _meta, pairs} -> {path, literal_pairs(pairs)} end)
    end)
  end

  defp certificate_error_attrs_map?({:%{}, _meta, pairs}) when is_list(pairs) do
    keys = for {key, _value} <- pairs, is_atom(key), do: key
    :error_direction in keys and :error_type in keys
  end

  defp certificate_error_attrs_map?(_node), do: false

  # Only values the AST carries as literals can be checked here; the upstream
  # sites pass `error_type` and `parsed.port` as variables, and those are
  # covered by the classifier tests above.
  defp literal_pairs(pairs) do
    Enum.flat_map(pairs, fn
      {key, value} when is_atom(key) ->
        case literal(value) do
          {:ok, literal} -> [{key, literal}]
          :skip -> []
        end

      _pair ->
        []
    end)
  end

  # A negative number is not a literal in the AST - `-1` parses as a call to
  # unary minus - so matching only on `is_integer/1` would wave through the
  # one out-of-range port a typo is most likely to produce.
  defp literal({:-, _meta, [value]}) when is_integer(value), do: {:ok, -value}
  defp literal(value) when is_atom(value) or is_integer(value), do: {:ok, value}
  defp literal(_value), do: :skip
end
