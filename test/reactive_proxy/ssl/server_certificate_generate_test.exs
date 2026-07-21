defmodule ReactiveProxy.SSL.ServerCertificateGenerateTest do
  @moduledoc """
  Tests for `ServerCertificate.:generate_from_tenant_ca` — minting a
  reverse-proxy server certificate from the tenant's own CA instead of
  uploading external material.

  Covers the Ash action end to end (row shape, metadata derivation, Vault
  encryption, site referencing, error taxonomy, licensing gate) plus the
  JSON:API route that exposes it.

  ## CA fixture

  The tenant-create hook (`Accounts.Changes.GenerateTenantCa`) is
  deliberately skipped under the SQL sandbox, so a factory tenant starts with
  **no CA at all** — every test here provisions one explicitly with
  `TenantCaProvisioner.provision_default_ca/2` (generate + persist +
  activate). That call shells out to `openssl` for a real RSA-2048 CA and
  writes files under `priv/ssl/tenants/<tenant_id>/`, which the setup removes
  on exit.
  """
  # async: false — the licensing test mutates the global :features
  # application env (same pattern as server_certificates_api_test.exs).
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.ReverseSite
  alias ReactiveProxy.SSL.ServerCertificate
  alias ReactiveProxy.SSL.ServerCertificateValidation
  alias ReactiveProxy.SSL.TenantCaProvisioner
  alias ReactiveProxy.SSL.TenantCertificate

  @max_validity_days 398

  setup do
    tenant = create_tenant()

    on_exit(fn -> File.rm_rf(Path.join("priv/ssl/tenants", tenant.id)) end)

    {:ok, ca} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)

    admin =
      create_user(%{
        is_super_admin: true,
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, ca: ca, admin: admin}
  end

  describe "generate_from_tenant_ca" do
    test "mints a certificate signed by the tenant CA with derived metadata", %{
      tenant: tenant,
      ca: ca
    } do
      cert =
        generate!(tenant, %{
          name: "Minted API Cert",
          subjects: ["api.acme.example", "*.acme.example"]
        })

      assert cert.source == :tenant_ca
      assert cert.name == "Minted API Cert"
      assert cert.subjects == ["api.acme.example", "*.acme.example"]

      # The CA certificate is served as the chain so clients get the full path.
      assert cert.chain_pem == ca.ca_cert_pem
      assert cert.cert_pem =~ "BEGIN CERTIFICATE"

      # Metadata is derived by the same code the upload path uses.
      assert is_binary(cert.fingerprint_sha256)
      assert cert.fingerprint_sha256 =~ ":"
      assert DateTime.compare(cert.not_after, DateTime.utc_now()) == :gt
      assert DateTime.compare(cert.not_before, cert.not_after) == :lt

      # Capped at the 398-day ceiling.
      assert DateTime.diff(cert.not_after, DateTime.utc_now(), :day) <= @max_validity_days

      # The key is Vault-encrypted, never plaintext, and still matches the leaf.
      assert is_binary(cert.key_pem_encrypted)
      refute cert.key_pem_encrypted =~ "PRIVATE KEY"
      assert {:ok, key_pem} = ReactiveProxy.Vault.safe_decrypt(cert.key_pem_encrypted)
      assert key_pem =~ "PRIVATE KEY"

      assert {:ok, meta} =
               ServerCertificateValidation.validate(cert.cert_pem, cert.chain_pem, key_pem)

      assert meta.subjects == cert.subjects
      assert meta.fingerprint_sha256 == cert.fingerprint_sha256
    end

    test "honours a shorter requested validity", %{tenant: tenant} do
      cert =
        generate!(tenant, %{
          name: "Short Cert",
          subjects: ["short.acme.example"],
          validity_days: 30
        })

      assert DateTime.diff(cert.not_after, cert.not_before, :day) == 30
    end

    test "the minted certificate can be referenced by a reverse site", %{tenant: tenant} do
      cert =
        generate!(tenant, %{
          name: "Site Cert",
          subjects: ["site.acme.example"]
        })

      site =
        ReverseSite
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Generated Cert Site",
            hostnames: ["site.acme.example"],
            upstream_scheme: :http,
            upstream_host: "10.0.0.12",
            upstream_port: 8080,
            server_certificate_id: cert.id
          },
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert site.server_certificate_id == cert.id
    end

    test "refuses an invalid subject with InvalidSubject", %{tenant: tenant} do
      assert {:error, error} =
               generate(tenant, %{
                 name: "Bad Subject Cert",
                 subjects: ["api.acme.example", "not a hostname"]
               })

      assert %ReactiveProxy.SSL.Errors.InvalidSubject{subject: "not a hostname"} =
               find_error(error, ReactiveProxy.SSL.Errors.InvalidSubject)
    end

    test "refuses an empty subject list", %{tenant: tenant} do
      assert {:error, error} = generate(tenant, %{name: "No Subjects", subjects: []})

      assert find_error(error, ReactiveProxy.SSL.Errors.InvalidSubject)
    end

    test "refuses with TenantCaUnavailable when the tenant has no active CA", %{
      tenant: tenant,
      ca: ca
    } do
      {:ok, _deactivated} =
        TenantCertificate.deactivate(ca,
          actor: ReactiveProxy.SystemActor.new(),
          tenant: tenant.id
        )

      assert {:error, error} =
               generate(tenant, %{name: "No CA Cert", subjects: ["nocA.acme.example"]})

      assert %ReactiveProxy.SSL.Errors.TenantCaUnavailable{reason: :no_active_ca} =
               find_error(error, ReactiveProxy.SSL.Errors.TenantCaUnavailable)
    end

    test "is refused when the :reverse_proxy feature is not licensed", %{
      tenant: tenant,
      admin: admin
    } do
      # The licensing policy is declared before the super-admin bypass, so it
      # applies to every actor — including this super admin.
      put_reverse_proxy_feature(false)

      assert {:error, error} =
               ServerCertificate
               |> Ash.Changeset.for_create(
                 :generate_from_tenant_ca,
                 %{name: "Unlicensed Cert", subjects: ["unlicensed.acme.example"]},
                 actor: admin,
                 tenant: tenant.id
               )
               |> Ash.create(actor: admin, tenant: tenant.id)

      assert %Ash.Error.Forbidden{} = error
    end
  end

  describe "POST /api/json/tenants/:tenant_id/server-certificates/generate" do
    setup %{conn: conn, admin: admin} do
      {:ok, api_key} =
        ReactiveProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: admin.id,
            name: "Test API Key",
            role: :super_admin,
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, conn: conn}
    end

    test "returns 201 with metadata and no key material", %{conn: conn, tenant: tenant} do
      conn =
        post(conn, generate_path(tenant.id), %{
          "data" => %{
            "type" => "server_certificate",
            "attributes" => %{
              "name" => "generated-via-api",
              "subjects" => ["api.acme.example", "*.acme.example"],
              "validity_days" => 90
            }
          }
        })

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]

      assert json["data"]["id"]
      assert attrs["name"] == "generated-via-api"
      assert attrs["source"] == "tenant_ca"
      assert attrs["subjects"] == ["api.acme.example", "*.acme.example"]
      assert is_binary(attrs["fingerprint_sha256"])

      assert {:ok, not_before, _} = DateTime.from_iso8601(attrs["not_before"])
      assert {:ok, not_after, _} = DateTime.from_iso8601(attrs["not_after"])
      assert DateTime.diff(not_after, not_before, :day) == 90

      # No key material — in any shape — leaves the API.
      body = response(conn, 201)
      refute body =~ "PRIVATE KEY"
      refute Map.has_key?(attrs, "key_pem")
      refute Map.has_key?(attrs, "key_pem_encrypted")
    end

    test "returns 422 invalid_subject for a junk subject", %{conn: conn, tenant: tenant} do
      conn =
        post(conn, generate_path(tenant.id), %{
          "data" => %{
            "type" => "server_certificate",
            "attributes" => %{
              "name" => "bad-subject",
              "subjects" => ["not a hostname"]
            }
          }
        })

      assert json = json_response(conn, 422)
      assert_error_code(json, "invalid_subject")
    end

    test "returns 422 tenant_ca_unavailable when the tenant has no active CA", %{
      conn: conn,
      tenant: tenant,
      ca: ca
    } do
      {:ok, _deactivated} =
        TenantCertificate.deactivate(ca,
          actor: ReactiveProxy.SystemActor.new(),
          tenant: tenant.id
        )

      conn =
        post(conn, generate_path(tenant.id), %{
          "data" => %{
            "type" => "server_certificate",
            "attributes" => %{
              "name" => "no-ca",
              "subjects" => ["no-ca.acme.example"]
            }
          }
        })

      assert json = json_response(conn, 422)
      assert_error_code(json, "tenant_ca_unavailable")
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp generate_path(tenant_id),
    do: "/api/json/tenants/#{tenant_id}/server-certificates/generate"

  defp generate(tenant, params) do
    ServerCertificate
    |> Ash.Changeset.for_create(:generate_from_tenant_ca, params, tenant: tenant.id)
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp generate!(tenant, params) do
    {:ok, cert} = generate(tenant, params)
    cert
  end

  defp find_error(%{errors: errors}, module) do
    Enum.find(errors, fn error -> is_struct(error, module) end) ||
      flunk("expected a #{inspect(module)} error, got: #{inspect(errors)}")
  end

  defp assert_error_code(json, code) do
    errors = json["errors"] || []

    assert Enum.any?(errors, fn error -> error["code"] == code end),
           "expected an error with code #{inspect(code)}, got: #{inspect(errors)}"
  end

  defp put_reverse_proxy_feature(enabled) do
    original = Application.get_env(:reactive_proxy, :features)

    Application.put_env(
      :reactive_proxy,
      :features,
      Map.put(original || %{}, :reverse_proxy, enabled)
    )

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:reactive_proxy, :features)
        value -> Application.put_env(:reactive_proxy, :features, value)
      end
    end)
  end
end
