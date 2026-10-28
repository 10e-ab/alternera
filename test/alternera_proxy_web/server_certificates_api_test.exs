defmodule AlterneraProxyWeb.ServerCertificatesApiTest do
  @moduledoc """
  Contract tests for the ServerCertificate JSON:API.

  Verifies the API contract from
  specs/026-reverse-proxy-support/contracts/server_certificates_api.md (T005):

    * POST /api/json/tenants/:tenant_id/server-certificates with
      cert_pem/chain_pem/key_pem — 201 returns derived subjects, not_before,
      not_after, fingerprint_sha256 and NEVER echoes key material
    * 422 `invalid_pem` (garbage PEM, naming which part)
    * 422 `key_mismatch` (key from a different certificate)
    * 422 `certificate_expired` (already-expired certificate)
    * DELETE refused with 409 `certificate_in_use` while a reverse site
      references the certificate
    * reads (index/get) return metadata only
    * 403 `feature_not_licensed` when :reverse_proxy is not licensed

  Certificate material is generated in setup_all with :public_key
  (`pkix_test_data/1`), no external fixtures.

  These tests are written TDD-first: they fail (404 on unregistered routes)
  until the ServerCertificate resource and its JSON:API routes are implemented.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  setup_all do
    valid = generate_cert_suite(hostnames: ["api.acme.example", "www.acme.example"])
    other = generate_cert_suite(hostnames: ["other.acme.example"])
    expired = generate_expired_cert_suite(hostnames: ["expired.acme.example"])

    {:ok, valid_suite: valid, other_suite: other, expired_suite: expired}
  end

  setup %{conn: conn} do
    enable_reverse_proxy_feature()

    tenant = AlterneraProxy.TestHelpers.create_tenant()

    admin_user =
      AlterneraProxy.TestHelpers.create_user(%{
        is_super_admin: true,
        current_tenant_id: tenant.id
      })

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin_user.id,
          name: "Test API Key",
          role: :super_admin,
          expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    plaintext_key = api_key.__metadata__[:plaintext_api_key]

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{plaintext_key}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, tenant_id: tenant.id}
  end

  describe "POST /api/json/tenants/:tenant_id/server-certificates" do
    test "uploads a certificate and returns derived metadata without key material", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      conn =
        post(
          conn,
          certs_path(tenant_id),
          cert_params(suite, %{"name" => "api-acme-2026"})
        )

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]

      assert json["data"]["id"]
      assert attrs["name"] == "api-acme-2026"
      assert attrs["source"] == "uploaded"

      # Derived subjects include the SAN hostnames.
      assert is_list(attrs["subjects"])
      assert "api.acme.example" in attrs["subjects"]
      assert "www.acme.example" in attrs["subjects"]

      # Derived validity window; not_after is in the future for a fresh cert.
      assert {:ok, not_before, _} = DateTime.from_iso8601(attrs["not_before"])
      assert {:ok, not_after, _} = DateTime.from_iso8601(attrs["not_after"])
      assert DateTime.compare(not_after, DateTime.utc_now()) == :gt
      assert DateTime.compare(not_before, not_after) == :lt

      # Derived fingerprint.
      assert is_binary(attrs["fingerprint_sha256"])
      assert byte_size(attrs["fingerprint_sha256"]) >= 32

      # Key material is NEVER echoed.
      refute_key_material(conn, attrs)
    end

    test "returns 422 invalid_pem for an unparsable leaf certificate", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      params =
        cert_params(suite, %{"cert_pem" => "this is definitely not a certificate PEM"})

      conn = post(conn, certs_path(tenant_id), params)

      assert json = json_response(conn, 422)
      assert_error_code(json, "invalid_pem")
    end

    test "returns 422 invalid_pem for an unparsable private key", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      params = cert_params(suite, %{"key_pem" => "garbage key material"})

      conn = post(conn, certs_path(tenant_id), params)

      assert json = json_response(conn, 422)
      assert_error_code(json, "invalid_pem")
    end

    test "returns 422 key_mismatch when the key belongs to a different certificate", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite,
      other_suite: other
    } do
      params = cert_params(suite, %{"key_pem" => other.key_pem})

      conn = post(conn, certs_path(tenant_id), params)

      assert json = json_response(conn, 422)
      assert_error_code(json, "key_mismatch")
    end

    test "returns 422 certificate_expired for an already-expired certificate", %{
      conn: conn,
      tenant_id: tenant_id,
      expired_suite: expired
    } do
      conn = post(conn, certs_path(tenant_id), cert_params(expired, %{}))

      assert json = json_response(conn, 422)
      assert_error_code(json, "certificate_expired")
    end

    test "returns 403 feature_not_licensed when :reverse_proxy is not licensed", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      put_features(%{reverse_proxy: false})

      conn = post(conn, certs_path(tenant_id), cert_params(suite, %{}))

      assert json = json_response(conn, 403)
      assert_error_code(json, "feature_not_licensed")
    end
  end

  describe "GET index and get (metadata only)" do
    test "reads return metadata and never key material or PEM bodies", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      created = create_cert!(conn, tenant_id, suite)
      cert_id = created["data"]["id"]

      index_conn = get(conn, certs_path(tenant_id))
      assert index_json = json_response(index_conn, 200)
      listed = Enum.find(index_json["data"], &(&1["id"] == cert_id))
      assert listed, "uploaded certificate missing from index"
      assert listed["attributes"]["not_after"]
      refute_key_material(index_conn, listed["attributes"])

      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert get_json = json_response(get_conn, 200)
      attrs = get_json["data"]["attributes"]
      assert get_json["data"]["id"] == cert_id
      assert is_binary(attrs["fingerprint_sha256"])
      refute_key_material(get_conn, attrs)

      # cert_pem is not echoed by default (only via explicit field request).
      refute Map.has_key?(listed["attributes"], "cert_pem")
      refute Map.has_key?(attrs, "cert_pem")
    end
  end

  describe "PATCH /api/json/tenants/:tenant_id/server-certificates/:id" do
    test "updates the name only", %{conn: conn, tenant_id: tenant_id, valid_suite: suite} do
      created = create_cert!(conn, tenant_id, suite)
      cert_id = created["data"]["id"]

      params = %{
        "data" => %{
          "type" => "server_certificate",
          "id" => cert_id,
          "attributes" => %{"name" => "renamed-cert"}
        }
      }

      conn = patch(conn, cert_path(tenant_id, cert_id), params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "renamed-cert"

      # Cert material is immutable — derived identity is unchanged.
      assert json["data"]["attributes"]["fingerprint_sha256"] ==
               created["data"]["attributes"]["fingerprint_sha256"]
    end
  end

  describe "DELETE /api/json/tenants/:tenant_id/server-certificates/:id" do
    test "returns 409 certificate_in_use while referenced by a reverse site", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      created = create_cert!(conn, tenant_id, suite)
      cert_id = created["data"]["id"]
      site_id = create_site_with_cert!(conn, tenant_id, cert_id)

      in_use_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert in_use_json = json_response(in_use_conn, 409)
      assert_error_code(in_use_json, "certificate_in_use")

      # Certificate still exists.
      still_there_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(still_there_conn, 200)

      # After the referencing site is removed, deletion succeeds.
      site_delete_conn =
        delete(conn, "/api/json/tenants/#{tenant_id}/reverse-sites/#{site_id}")

      assert json_response(site_delete_conn, 200)

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert deleted = json_response(delete_conn, 200)
      assert deleted["data"]["id"] == cert_id

      gone_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(gone_conn, 404)
    end

    test "stays allowed when :reverse_proxy is not licensed (revert to free tier)", %{
      conn: conn,
      tenant_id: tenant_id,
      valid_suite: suite
    } do
      created = create_cert!(conn, tenant_id, suite)
      cert_id = created["data"]["id"]

      put_features(%{reverse_proxy: false})

      # Deleting a certificate moves the tenant back toward the free-tier
      # default (no server certificates), unlike create/update above, so it
      # must stay possible after a licence lapse.
      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert deleted = json_response(delete_conn, 200)
      assert deleted["data"]["id"] == cert_id
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp certs_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/server-certificates"
  defp cert_path(tenant_id, id), do: "#{certs_path(tenant_id)}/#{id}"

  defp cert_params(suite, attr_overrides) do
    attributes =
      Map.merge(
        %{
          "name" => "cert-#{System.unique_integer([:positive])}",
          "cert_pem" => suite.cert_pem,
          "chain_pem" => suite.chain_pem,
          "key_pem" => suite.key_pem
        },
        attr_overrides
      )

    %{"data" => %{"type" => "server_certificate", "attributes" => attributes}}
  end

  defp create_cert!(conn, tenant_id, suite) do
    conn = post(conn, certs_path(tenant_id), cert_params(suite, %{}))
    json_response(conn, 201)
  end

  defp create_site_with_cert!(conn, tenant_id, cert_id) do
    params = %{
      "data" => %{
        "type" => "reverse_site",
        "attributes" => %{
          "name" => "site-#{System.unique_integer([:positive])}",
          "hostnames" => ["site-#{System.unique_integer([:positive])}.acme.example"],
          "upstream_scheme" => "http",
          "upstream_host" => "origin.example",
          "upstream_port" => 8080,
          "server_certificate_id" => cert_id
        }
      }
    }

    conn = post(conn, "/api/json/tenants/#{tenant_id}/reverse-sites", params)
    json = json_response(conn, 201)
    json["data"]["id"]
  end

  # Asserts a response carries no private-key material in any shape.
  defp refute_key_material(conn, attrs) do
    body = response(conn, conn.status)
    refute body =~ "PRIVATE KEY"
    refute Map.has_key?(attrs, "key_pem")
    refute Map.has_key?(attrs, "key_pem_encrypted")
  end

  defp assert_error_code(json, code) do
    errors = json["errors"] || []

    assert Enum.any?(errors, fn error -> error["code"] == code end),
           "expected an error with code #{inspect(code)}, got: #{inspect(errors)}"
  end

  defp generate_cert_suite(opts) do
    today = Date.utc_today()
    # Start YESTERDAY, not today: `pkix_test_data` stamps a bare date tuple at
    # 13:00:00 UTC, so a window opening "today" leaves the certificate
    # not-yet-valid for every run before 13:00 UTC — and the create action
    # refuses one of those. Same trap `MtlsFixtures.stranger_client/0`
    # documents.
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, 365))}
    do_generate_cert_suite(validity, Keyword.fetch!(opts, :hostnames))
  end

  defp generate_expired_cert_suite(opts) do
    today = Date.utc_today()
    validity = {Date.to_erl(Date.add(today, -30)), Date.to_erl(Date.add(today, -1))}
    do_generate_cert_suite(validity, Keyword.fetch!(opts, :hostnames))
  end

  defp do_generate_cert_suite(validity, hostnames) do
    san = Enum.map(hostnames, fn hostname -> {:dNSName, String.to_charlist(hostname)} end)

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [
          {:key, {:rsa, 2048, 65_537}},
          {:validity, validity},
          {:extensions, [{:Extension, {2, 5, 29, 17}, false, san}]}
        ]
      })

    {key_type, key_der} = suite[:key]

    %{
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      chain_pem:
        suite[:cacerts]
        |> Enum.map(fn der -> {:Certificate, der, :not_encrypted} end)
        |> :public_key.pem_encode(),
      key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
    }
  end

  defp enable_reverse_proxy_feature do
    put_features(%{reverse_proxy: true})
  end

  # Scoped to this test process rather than the global app env, so the module
  # can stay async. Dies with the test process.
  defp put_features(features) do
    AlterneraProxy.Licensing.put_test_override(:features, features)
  end
end
