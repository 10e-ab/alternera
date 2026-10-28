defmodule AlterneraProxyWeb.JsonApi.UpstreamClientCertificatesTest do
  @moduledoc """
  T018 — JSON:API contract test for
  `/api/json/tenants/:tenant_id/upstream-client-certificates`
  (specs/028-upstream-mtls-client/contracts/client_certificates_api.md):

    * POST create — 201 with derived metadata; each create-error row →
      422 with the exact error code; nothing persisted on error
    * GET index (paginated api_read) / GET :id — metadata only; the RAW
      response body never contains `key_pem`, `key_pem_encrypted`, or
      `key_password` (asserted on the raw JSON string, not decoded maps)
    * PATCH update — name/description/host_patterns only; certificate/key
      material immutable
    * PATCH :id/activate and :id/deactivate — flip the `active` flag
    * DELETE — removes the certificate
    * 403 matrix — non-admin member: read 200, mutate 403; key material
      and passwords never reflected in any response

  Auth mirrors `AlterneraProxyWeb.ServerCertificatesApiTest`: bearer API
  keys resolve to User actors; the resource policies (member read /
  tenant_admin mutate) do the rest.

  Written TDD-first: the activate/deactivate routes 404 until T020 adds
  them to the resource's json_api routes.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  @metadata_fields ~w(
    name description subject fingerprint_sha256 serial_number key_type
    host_patterns active valid_from valid_until inserted_at updated_at
  )

  setup %{conn: conn} do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, fx: fx, tenant: tenant, tenant_id: tenant.id}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp mint_api_key(user, role) do
    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end

  # A member with a non-admin role, with their own authenticated conn.
  defp viewer_conn(tenant) do
    viewer = TestHelpers.create_user()
    TestHelpers.create_membership(viewer, tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    Phoenix.ConnTest.build_conn()
    |> put_req_header("authorization", "Bearer #{mint_api_key(viewer, :log_viewer)}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp certs_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/upstream-client-certificates"
  defp cert_path(tenant_id, id), do: "#{certs_path(tenant_id)}/#{id}"

  defp cert_params(fx, attr_overrides) do
    attributes =
      Map.merge(
        %{
          "name" => "cert-#{System.unique_integer([:positive])}",
          "cert_pem" => fx.client.cert_pem,
          "chain_pem" => fx.client.chain_pem,
          "key_pem" => fx.client.key_pem_plain,
          "host_patterns" => ["eu1.ingest.example.com", "*.ingest.example.com"]
        },
        attr_overrides
      )

    %{"data" => %{"type" => "upstream_client_certificate", "attributes" => attributes}}
  end

  defp create_cert!(conn, tenant_id, fx, overrides \\ %{}) do
    conn = post(conn, certs_path(tenant_id), cert_params(fx, overrides))
    json_response(conn, 201)
  end

  # The contract's raw-JSON assertion: no response body ever contains the
  # key field names or key material. "key_pem" as a substring also covers
  # "key_pem_encrypted".
  defp refute_key_material_raw(conn) do
    body = response(conn, conn.status)
    refute body =~ "key_pem"
    refute body =~ "key_password"
    refute body =~ "PRIVATE KEY"
  end

  defp assert_error_code(json, code) do
    errors = json["errors"] || []

    assert Enum.any?(errors, fn error -> error["code"] == code end),
           "expected an error with code #{inspect(code)}, got: #{inspect(errors)}"
  end

  defp assert_create_error(conn, tenant_id, fx, overrides, code) do
    conn = post(conn, certs_path(tenant_id), cert_params(fx, overrides))

    assert json = json_response(conn, 422)
    assert_error_code(json, code)

    # Key material / passwords never reflected in error responses.
    body = response(conn, 422)
    refute body =~ "PRIVATE KEY"

    body
  end

  # ---------------------------------------------------------------------------
  # POST — create
  # ---------------------------------------------------------------------------

  describe "POST create" do
    test "uploads an identity and returns derived metadata without key material", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      conn =
        post(conn, certs_path(tenant_id), cert_params(fx, %{"name" => "acme-ingest"}))

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]

      assert json["data"]["id"]
      assert attrs["name"] == "acme-ingest"
      assert attrs["fingerprint_sha256"] == fx.client.fingerprint_sha256
      assert attrs["key_type"] =~ ~r/rsa/i
      assert is_binary(attrs["serial_number"])
      assert attrs["active"] == true
      assert attrs["host_patterns"] == ["eu1.ingest.example.com", "*.ingest.example.com"]

      assert {:ok, valid_from, _} = DateTime.from_iso8601(attrs["valid_from"])
      assert {:ok, valid_until, _} = DateTime.from_iso8601(attrs["valid_until"])
      assert DateTime.compare(valid_from, valid_until) == :lt
      assert DateTime.compare(valid_until, DateTime.utc_now()) == :gt

      refute_key_material_raw(conn)
    end

    test "accepts an encrypted key with its password", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      conn =
        post(
          conn,
          certs_path(tenant_id),
          cert_params(fx, %{
            "key_pem" => fx.client.key_pem_traditional_encrypted,
            "key_password" => MtlsFixtures.password()
          })
        )

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["fingerprint_sha256"] == fx.client.fingerprint_sha256
      refute_key_material_raw(conn)
    end
  end

  describe "POST create — error contract (422 with exact code)" do
    test "unparseable leaf PEM → invalid_pem", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      assert_create_error(
        conn,
        tenant_id,
        fx,
        %{"cert_pem" => "not a certificate"},
        "invalid_pem"
      )
    end

    test "PKCS12-style non-PEM input → pem_required with conversion guidance", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      p12ish = Base.encode64(:crypto.strong_rand_bytes(600))

      body = assert_create_error(conn, tenant_id, fx, %{"cert_pem" => p12ish}, "pem_required")
      assert body =~ "openssl pkcs12"
    end

    test "encrypted key without password → password_required", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      assert_create_error(
        conn,
        tenant_id,
        fx,
        %{"key_pem" => fx.client.key_pem_traditional_encrypted},
        "password_required"
      )
    end

    test "encrypted key with wrong password → wrong_password, password never echoed", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      body =
        assert_create_error(
          conn,
          tenant_id,
          fx,
          %{
            "key_pem" => fx.client.key_pem_traditional_encrypted,
            "key_password" => "definitely-wrong-hunter2"
          },
          "wrong_password"
        )

      refute body =~ "definitely-wrong-hunter2"
    end

    test "scrypt-encrypted key → unsupported_key_encryption with conversion guidance", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      body =
        assert_create_error(
          conn,
          tenant_id,
          fx,
          %{
            "key_pem" => MtlsFixtures.scrypt_key_pem(),
            "key_password" => MtlsFixtures.password()
          },
          "unsupported_key_encryption"
        )

      assert body =~ "openssl pkcs8"
    end

    test "key from a different certificate → key_mismatch", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      {key_type, key_der} = fx.server.key
      key_entity = :public_key.der_decode(key_type, key_der)

      other_key_pem =
        :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])

      assert_create_error(conn, tenant_id, fx, %{"key_pem" => other_key_pem}, "key_mismatch")
    end

    test "expired leaf → certificate_expired", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      expired = MtlsFixtures.expired_client()

      assert_create_error(
        conn,
        tenant_id,
        fx,
        %{"cert_pem" => expired.cert_pem, "chain_pem" => nil, "key_pem" => expired.key_pem},
        "certificate_expired"
      )
    end

    test "chain that cannot be linked to the leaf → broken_chain", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      unrelated_chain =
        :public_key.pem_encode([{:Certificate, fx.server.cert_der, :not_encrypted}])

      assert_create_error(conn, tenant_id, fx, %{"chain_pem" => unrelated_chain}, "broken_chain")
    end

    test "invalid host patterns → invalid_host_pattern", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      assert_create_error(
        conn,
        tenant_id,
        fx,
        %{"host_patterns" => ["*."]},
        "invalid_host_pattern"
      )
    end

    test "nothing is persisted on a failed create", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      conn = post(conn, certs_path(tenant_id), cert_params(fx, %{"cert_pem" => "junk"}))
      assert json_response(conn, 422)

      assert {:ok, []} =
               Ash.read(UpstreamClientCertificate, tenant: tenant_id, authorize?: false)
    end
  end

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  describe "GET index / GET :id" do
    test "return metadata only; raw body never contains key fields", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      created = create_cert!(conn, tenant_id, fx)
      cert_id = created["data"]["id"]

      index_conn = get(conn, certs_path(tenant_id))
      assert index_json = json_response(index_conn, 200)
      listed = Enum.find(index_json["data"], &(&1["id"] == cert_id))
      assert listed, "created certificate missing from index"

      for field <- @metadata_fields do
        assert Map.has_key?(listed["attributes"], field),
               "expected #{inspect(field)} in index attributes: #{inspect(Map.keys(listed["attributes"]))}"
      end

      refute_key_material_raw(index_conn)

      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert get_json = json_response(get_conn, 200)
      assert get_json["data"]["id"] == cert_id
      assert get_json["data"]["attributes"]["fingerprint_sha256"] == fx.client.fingerprint_sha256
      refute_key_material_raw(get_conn)

      # cert_pem is public material but not part of default reads.
      refute Map.has_key?(listed["attributes"], "cert_pem")
      refute Map.has_key?(get_json["data"]["attributes"], "cert_pem")
    end

    test "index is offset-paginated", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      _a = create_cert!(conn, tenant_id, fx, %{"name" => "page-a"})
      _b = create_cert!(conn, tenant_id, fx, %{"name" => "page-b"})

      conn = get(conn, "#{certs_path(tenant_id)}?page[limit]=1")
      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
    end
  end

  # ---------------------------------------------------------------------------
  # PATCH — update, activate, deactivate
  # ---------------------------------------------------------------------------

  describe "PATCH update" do
    test "updates name/description/host_patterns", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      created = create_cert!(conn, tenant_id, fx)
      cert_id = created["data"]["id"]

      params = %{
        "data" => %{
          "type" => "upstream_client_certificate",
          "id" => cert_id,
          "attributes" => %{
            "name" => "renamed",
            "description" => "d",
            "host_patterns" => ["only.example.com"]
          }
        }
      }

      conn = patch(conn, cert_path(tenant_id, cert_id), params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "renamed"
      assert json["data"]["attributes"]["host_patterns"] == ["only.example.com"]

      # Material untouched.
      assert json["data"]["attributes"]["fingerprint_sha256"] ==
               created["data"]["attributes"]["fingerprint_sha256"]

      refute_key_material_raw(conn)
    end

    test "cannot alter certificate material (immutable after create)", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      created = create_cert!(conn, tenant_id, fx)
      cert_id = created["data"]["id"]
      deep = MtlsFixtures.deep_client()

      params = %{
        "data" => %{
          "type" => "upstream_client_certificate",
          "id" => cert_id,
          "attributes" => %{"cert_pem" => deep.cert_pem}
        }
      }

      conn = patch(conn, cert_path(tenant_id, cert_id), params)
      assert conn.status in [400, 422]

      # Stored material unchanged.
      assert {:ok, cert} =
               Ash.get(UpstreamClientCertificate, cert_id, tenant: tenant_id, authorize?: false)

      assert cert.fingerprint_sha256 == fx.client.fingerprint_sha256
    end
  end

  describe "PATCH activate / deactivate" do
    test "deactivate then activate flips the active flag", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      created = create_cert!(conn, tenant_id, fx)
      cert_id = created["data"]["id"]
      assert created["data"]["attributes"]["active"] == true

      empty_patch = %{
        "data" => %{
          "type" => "upstream_client_certificate",
          "id" => cert_id,
          "attributes" => %{}
        }
      }

      deact_conn = patch(conn, "#{cert_path(tenant_id, cert_id)}/deactivate", empty_patch)
      assert deact_json = json_response(deact_conn, 200)
      assert deact_json["data"]["attributes"]["active"] == false
      refute_key_material_raw(deact_conn)

      act_conn = patch(conn, "#{cert_path(tenant_id, cert_id)}/activate", empty_patch)
      assert act_json = json_response(act_conn, 200)
      assert act_json["data"]["attributes"]["active"] == true
      refute_key_material_raw(act_conn)
    end
  end

  # ---------------------------------------------------------------------------
  # DELETE
  # ---------------------------------------------------------------------------

  describe "DELETE" do
    test "removes the certificate", %{conn: conn, tenant_id: tenant_id, fx: fx} do
      created = create_cert!(conn, tenant_id, fx)
      cert_id = created["data"]["id"]

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert json_response(delete_conn, 200)

      gone_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(gone_conn, 404)
    end
  end

  # ---------------------------------------------------------------------------
  # 403 matrix
  # ---------------------------------------------------------------------------

  describe "authorization matrix" do
    test "non-admin member: list 200, mutations 403", %{
      conn: admin_conn,
      tenant: tenant,
      tenant_id: tenant_id,
      fx: fx
    } do
      created = create_cert!(admin_conn, tenant_id, fx)
      cert_id = created["data"]["id"]

      conn = viewer_conn(tenant)

      list_conn = get(conn, certs_path(tenant_id))
      assert json_response(list_conn, 200)
      refute_key_material_raw(list_conn)

      create_conn = post(conn, certs_path(tenant_id), cert_params(fx, %{"name" => "nope"}))
      assert create_conn.status == 403

      patch_params = %{
        "data" => %{
          "type" => "upstream_client_certificate",
          "id" => cert_id,
          "attributes" => %{"name" => "nope"}
        }
      }

      patch_conn = patch(conn, cert_path(tenant_id, cert_id), patch_params)
      assert patch_conn.status == 403

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert delete_conn.status == 403

      # Still there, untouched.
      assert {:ok, cert} =
               Ash.get(UpstreamClientCertificate, cert_id, tenant: tenant_id, authorize?: false)

      assert cert.name == created["data"]["attributes"]["name"]
    end

    test "admin of another tenant is rejected by the tenant boundary", %{
      conn: admin_conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      created = create_cert!(admin_conn, tenant_id, fx)
      cert_id = created["data"]["id"]

      other_tenant = TestHelpers.create_tenant()
      other_admin = TestHelpers.create_user(%{current_tenant_id: other_tenant.id})

      other_conn =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("authorization", "Bearer #{mint_api_key(other_admin, :tenant_admin)}")
        |> put_req_header("content-type", "application/vnd.api+json")

      list_conn = get(other_conn, certs_path(tenant_id))
      assert list_conn.status == 403

      delete_conn = delete(other_conn, cert_path(tenant_id, cert_id))
      assert delete_conn.status == 403

      assert {:ok, _still_there} =
               Ash.get(UpstreamClientCertificate, cert_id, tenant: tenant_id, authorize?: false)
    end
  end
end
