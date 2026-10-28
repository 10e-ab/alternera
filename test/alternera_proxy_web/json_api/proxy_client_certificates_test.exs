defmodule AlterneraProxyWeb.JsonApi.ProxyClientCertificatesTest do
  @moduledoc """
  T003 — JSON:API contract test for
  `/api/json/tenants/:tenant_id/proxy-client-certificates`
  (specs/029-secure-forward-proxy/contracts/proxy_client_certificates_api.md):

    * POST create — 201 with derived metadata (subject, serial_number,
      fingerprint_sha256 lowercase hex, validity window); the body does NOT
      include `tenant_id` and the create still succeeds (028 gotcha)
    * GET index / GET :id — default_fields only; responses never contain
      `cert_pem` or `tenant_id` by default; nested single-record GET works
      (public-tenant_id 028 gotcha)
    * POST error contract — 422 with exact snake_case `code`:
      `pem_required`, `invalid_pem` (garbage AND multi-cert PEM),
      `certificate_expired`, `fingerprint_already_registered` (same-tenant
      re-register), `certificate_not_registrable` (another tenant's —
      uniqueness is global, and the refusal does not say live or deleted),
      `proxy_user_not_found` (unknown id AND other-tenant proxy user)
    * PATCH update — name/description only; `cert_pem` immutable
    * PATCH :id/activate and :id/deactivate — flip the `active` flag
    * DELETE — removes the certificate
    * Licensing — writes require `:secure_ingress`; unlicensed write 403,
      unlicensed read still 200
    * Role matrix — non-admin member: read 200, mutate 403

  Auth mirrors `AlterneraProxyWeb.JsonApi.UpstreamClientCertificatesTest`
  (the 028 mirror-image resource): bearer API keys resolve to User actors;
  the resource policies (member read / tenant_admin mutate) do the rest.

  Written TDD-first (RED): the `SSL.ProxyClientCertificate` resource and its
  routes do not exist yet, so every request 404s until T00x implements them.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  @default_fields ~w(
    name description subject serial_number fingerprint_sha256
    valid_from valid_until active proxy_user_id inserted_at updated_at
  )

  setup %{conn: conn} do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()
    proxy_user = TestHelpers.create_proxy_user(tenant)

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    # Writes are gated on the :secure_ingress license feature; enable it for
    # this test process so the happy paths are exercised licensed. The
    # unlicensed test below overrides this per-test.
    AlterneraProxy.Licensing.put_test_override(:features, %{secure_ingress: true})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, fx: fx, tenant: tenant, tenant_id: tenant.id, proxy_user_id: proxy_user.id}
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

  # An admin conn scoped to a different tenant, for cross-tenant cases.
  defp other_tenant_admin_conn(tenant) do
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    Phoenix.ConnTest.build_conn()
    |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp certs_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/proxy-client-certificates"
  defp cert_path(tenant_id, id), do: "#{certs_path(tenant_id)}/#{id}"
  defp generate_path(tenant_id), do: "#{certs_path(tenant_id)}/generate"

  # NOTE: no "tenant_id" in the body — multitenancy fills it (028 gotcha:
  # accepting :tenant_id would make it a required body attribute).
  defp cert_params(fx, proxy_user_id, attr_overrides) do
    attributes =
      Map.merge(
        %{
          "name" => "cert-#{System.unique_integer([:positive])}",
          "cert_pem" => fx.client.cert_pem,
          "proxy_user_id" => proxy_user_id
        },
        attr_overrides
      )

    %{"data" => %{"type" => "proxy_client_certificate", "attributes" => attributes}}
  end

  defp create_cert!(conn, tenant_id, fx, proxy_user_id, overrides \\ %{}) do
    conn = post(conn, certs_path(tenant_id), cert_params(fx, proxy_user_id, overrides))
    json_response(conn, 201)
  end

  defp assert_error_code(json, code) do
    errors = json["errors"] || []

    assert Enum.any?(errors, fn error -> error["code"] == code end),
           "expected an error with code #{inspect(code)}, got: #{inspect(errors)}"
  end

  defp assert_create_error(conn, tenant_id, fx, proxy_user_id, overrides, code) do
    conn = post(conn, certs_path(tenant_id), cert_params(fx, proxy_user_id, overrides))

    assert json = json_response(conn, 422)
    assert_error_code(json, code)
    json
  end

  defp refute_private_fields(attributes) when is_map(attributes) do
    refute Map.has_key?(attributes, "cert_pem"),
           "cert_pem must not be in default fields: #{inspect(Map.keys(attributes))}"

    refute Map.has_key?(attributes, "tenant_id"),
           "tenant_id must not be in default fields: #{inspect(Map.keys(attributes))}"
  end

  defp empty_patch(id) do
    %{"data" => %{"type" => "proxy_client_certificate", "id" => id, "attributes" => %{}}}
  end

  # ---------------------------------------------------------------------------
  # POST — create
  # ---------------------------------------------------------------------------

  describe "POST create" do
    test "registers a certificate (no tenant_id in body) and returns derived metadata", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      params = cert_params(fx, proxy_user_id, %{"name" => "partner-a"})

      # The 028 gotcha, made explicit: the request body carries no tenant_id.
      refute Map.has_key?(params["data"]["attributes"], "tenant_id")

      conn = post(conn, certs_path(tenant_id), params)

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]

      assert json["data"]["id"]
      assert attrs["name"] == "partner-a"
      assert attrs["proxy_user_id"] == proxy_user_id
      assert attrs["active"] == true

      # Derived metadata — fingerprint is lowercase hex of the leaf.
      assert attrs["fingerprint_sha256"] == fx.client.fingerprint_sha256
      assert attrs["fingerprint_sha256"] == String.downcase(attrs["fingerprint_sha256"])
      assert is_binary(attrs["subject"]) and attrs["subject"] != ""
      assert is_binary(attrs["serial_number"]) and attrs["serial_number"] != ""

      assert {:ok, valid_from, _} = DateTime.from_iso8601(attrs["valid_from"])
      assert {:ok, valid_until, _} = DateTime.from_iso8601(attrs["valid_until"])
      assert DateTime.compare(valid_from, valid_until) == :lt
      assert DateTime.compare(valid_until, DateTime.utc_now()) == :gt

      refute_private_fields(attrs)
    end

    test "accepts an optional description", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      json =
        create_cert!(conn, tenant_id, fx, proxy_user_id, %{"description" => "partner A leaf"})

      assert json["data"]["attributes"]["description"] == "partner A leaf"
    end
  end

  # ---------------------------------------------------------------------------
  # POST /generate — server-side certificate generation
  # ---------------------------------------------------------------------------

  describe "POST generate" do
    test "generates a certificate server-side and returns the private key exactly once, in meta",
         %{conn: conn, tenant_id: tenant_id, proxy_user_id: proxy_user_id} do
      params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "attributes" => %{
            "name" => "generated-laptop",
            "proxy_user_id" => proxy_user_id,
            "validity_days" => 30
          }
        }
      }

      conn = post(conn, generate_path(tenant_id), params)

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]

      assert json["data"]["id"]
      assert attrs["name"] == "generated-laptop"
      assert attrs["proxy_user_id"] == proxy_user_id
      assert attrs["active"] == true
      assert is_binary(attrs["fingerprint_sha256"]) and attrs["fingerprint_sha256"] != ""
      assert is_binary(attrs["subject"]) and attrs["subject"] =~ "generated-laptop"

      # No cert_pem, no tenant_id — never in default fields, generated or not.
      refute_private_fields(attrs)

      # The private key is delivered exactly once, as top-level response
      # meta — never as a resource attribute (there is no key column).
      assert private_key_pem = json["meta"]["private_key_pem"]
      assert private_key_pem =~ "PRIVATE KEY"
      refute Map.has_key?(attrs, "private_key_pem")
    end

    test "unlicensed: generate is refused with 403", %{
      conn: conn,
      tenant_id: tenant_id,
      proxy_user_id: proxy_user_id
    } do
      AlterneraProxy.Licensing.put_test_override(:features, %{secure_ingress: false})

      params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "attributes" => %{"name" => "nope", "proxy_user_id" => proxy_user_id}
        }
      }

      conn = post(conn, generate_path(tenant_id), params)
      assert conn.status == 403
    end
  end

  describe "POST create — error contract (422 with exact code)" do
    test "missing cert_pem → AshJsonApi 400 required (028 precedent); non-armored blob → pem_required",
         %{
           conn: conn,
           tenant_id: tenant_id,
           fx: fx,
           proxy_user_id: proxy_user_id
         } do
      # An ABSENT required attribute is refused by AshJsonApi itself as
      # 400 code "required" (same as upstream-client-certificates, 028).
      params = cert_params(fx, proxy_user_id, %{})

      params =
        update_in(params, ["data", "attributes"], &Map.delete(&1, "cert_pem"))

      conn2 = post(conn, certs_path(tenant_id), params)
      assert json = json_response(conn2, 400)
      assert_error_code(json, "required")

      # pem_required is the PRESENT-but-not-PEM-armor case (e.g. a bare
      # base64 blob a user pasted without the BEGIN/END lines).
      blob = Base.encode64(:crypto.strong_rand_bytes(64))

      conn3 =
        post(conn, certs_path(tenant_id), cert_params(fx, proxy_user_id, %{"cert_pem" => blob}))

      assert json = json_response(conn3, 422)
      assert_error_code(json, "pem_required")
    end

    test "unparseable PEM → invalid_pem", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      assert_create_error(
        conn,
        tenant_id,
        fx,
        proxy_user_id,
        %{"cert_pem" => "not a certificate"},
        "invalid_pem"
      )
    end

    test "PEM containing multiple certificates → invalid_pem (single leaf only)", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      multi_pem = fx.client.cert_pem <> MtlsFixtures.stranger_client().cert_pem

      assert_create_error(
        conn,
        tenant_id,
        fx,
        proxy_user_id,
        %{"cert_pem" => multi_pem},
        "invalid_pem"
      )
    end

    test "expired certificate → certificate_expired", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      expired = MtlsFixtures.expired_client()

      assert_create_error(
        conn,
        tenant_id,
        fx,
        proxy_user_id,
        %{"cert_pem" => expired.cert_pem},
        "certificate_expired"
      )
    end

    test "registering the same certificate twice → fingerprint_already_registered", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      _first = create_cert!(conn, tenant_id, fx, proxy_user_id)

      assert_create_error(
        conn,
        tenant_id,
        fx,
        proxy_user_id,
        %{},
        "fingerprint_already_registered"
      )
    end

    test "same certificate under ANOTHER tenant → certificate_not_registrable (global uniqueness)",
         %{conn: conn, tenant_id: tenant_id, fx: fx, proxy_user_id: proxy_user_id} do
      _first = create_cert!(conn, tenant_id, fx, proxy_user_id)

      other_tenant = TestHelpers.create_tenant()
      other_proxy_user = TestHelpers.create_proxy_user(other_tenant)
      other_conn = other_tenant_admin_conn(other_tenant)

      other_conn =
        post(
          other_conn,
          certs_path(other_tenant.id),
          cert_params(fx, other_proxy_user.id, %{})
        )

      assert json = json_response(other_conn, 422)
      assert_error_code(json, "certificate_not_registrable")
    end

    test "unknown proxy_user_id → proxy_user_not_found", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      assert_create_error(
        conn,
        tenant_id,
        fx,
        Ecto.UUID.generate(),
        %{},
        "proxy_user_not_found"
      )
    end

    test "proxy user belonging to a different tenant → proxy_user_not_found", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx
    } do
      other_tenant = TestHelpers.create_tenant()
      foreign_proxy_user = TestHelpers.create_proxy_user(other_tenant)

      assert_create_error(
        conn,
        tenant_id,
        fx,
        foreign_proxy_user.id,
        %{},
        "proxy_user_not_found"
      )
    end
  end

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  describe "GET index / GET :id" do
    test "index returns default fields and never cert_pem/tenant_id", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      index_conn = get(conn, certs_path(tenant_id))
      assert index_json = json_response(index_conn, 200)

      listed = Enum.find(index_json["data"], &(&1["id"] == cert_id))
      assert listed, "created certificate missing from index"

      for field <- @default_fields do
        assert Map.has_key?(listed["attributes"], field),
               "expected #{inspect(field)} in index attributes: #{inspect(Map.keys(listed["attributes"]))}"
      end

      refute_private_fields(listed["attributes"])
    end

    test "nested single-record GET /:id works (public tenant_id gotcha)", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert get_json = json_response(get_conn, 200)

      assert get_json["data"]["id"] == cert_id
      assert get_json["data"]["attributes"]["fingerprint_sha256"] == fx.client.fingerprint_sha256
      refute_private_fields(get_json["data"]["attributes"])
    end
  end

  # ---------------------------------------------------------------------------
  # PATCH — update, activate, deactivate
  # ---------------------------------------------------------------------------

  describe "PATCH update" do
    test "updates name and description", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "id" => cert_id,
          "attributes" => %{"name" => "renamed", "description" => "d"}
        }
      }

      conn = patch(conn, cert_path(tenant_id, cert_id), params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "renamed"
      assert json["data"]["attributes"]["description"] == "d"

      # Material untouched.
      assert json["data"]["attributes"]["fingerprint_sha256"] ==
               created["data"]["attributes"]["fingerprint_sha256"]
    end

    test "cannot alter certificate material (cert_pem immutable after create)", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "id" => cert_id,
          "attributes" => %{"cert_pem" => MtlsFixtures.stranger_client().cert_pem}
        }
      }

      patch_conn = patch(conn, cert_path(tenant_id, cert_id), params)
      assert patch_conn.status in [400, 422]

      # Stored material unchanged (verified over HTTP).
      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert get_json = json_response(get_conn, 200)

      assert get_json["data"]["attributes"]["fingerprint_sha256"] ==
               fx.client.fingerprint_sha256
    end
  end

  describe "PATCH activate / deactivate" do
    test "deactivate then activate flips the active flag", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]
      assert created["data"]["attributes"]["active"] == true

      deact_conn =
        patch(conn, "#{cert_path(tenant_id, cert_id)}/deactivate", empty_patch(cert_id))

      assert deact_json = json_response(deact_conn, 200)
      assert deact_json["data"]["attributes"]["active"] == false

      act_conn = patch(conn, "#{cert_path(tenant_id, cert_id)}/activate", empty_patch(cert_id))
      assert act_json = json_response(act_conn, 200)
      assert act_json["data"]["attributes"]["active"] == true
    end
  end

  # ---------------------------------------------------------------------------
  # DELETE
  # ---------------------------------------------------------------------------

  describe "DELETE" do
    test "removes the certificate", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert json_response(delete_conn, 200)

      gone_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(gone_conn, 404)
    end
  end

  # ---------------------------------------------------------------------------
  # Licensing gate
  # ---------------------------------------------------------------------------

  describe "licensing (:secure_ingress)" do
    test "unlicensed: writes 403, reads still 200", %{
      conn: conn,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      # Create while licensed so there is something to read.
      created = create_cert!(conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      AlterneraProxy.Licensing.put_test_override(:features, %{secure_ingress: false})

      # Writes refused.
      create_conn =
        post(
          conn,
          certs_path(tenant_id),
          cert_params(fx, proxy_user_id, %{
            "cert_pem" => MtlsFixtures.stranger_client().cert_pem
          })
        )

      assert create_conn.status == 403

      patch_params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "id" => cert_id,
          "attributes" => %{"name" => "nope"}
        }
      }

      patch_conn = patch(conn, cert_path(tenant_id, cert_id), patch_params)
      assert patch_conn.status == 403

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert delete_conn.status == 403

      # Reads still work unlicensed.
      list_conn = get(conn, certs_path(tenant_id))
      assert json_response(list_conn, 200)

      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(get_conn, 200)
    end
  end

  # ---------------------------------------------------------------------------
  # Role matrix
  # ---------------------------------------------------------------------------

  describe "authorization matrix" do
    test "non-admin member: read 200, mutations 403", %{
      conn: admin_conn,
      tenant: tenant,
      tenant_id: tenant_id,
      fx: fx,
      proxy_user_id: proxy_user_id
    } do
      created = create_cert!(admin_conn, tenant_id, fx, proxy_user_id)
      cert_id = created["data"]["id"]

      conn = viewer_conn(tenant)

      list_conn = get(conn, certs_path(tenant_id))
      assert json_response(list_conn, 200)

      get_conn = get(conn, cert_path(tenant_id, cert_id))
      assert json_response(get_conn, 200)

      # Validation-clean payload (fresh, unregistered leaf): Ash evaluates
      # create policies at the data-layer boundary, AFTER before_action
      # validation — a payload that fails validation would answer 422 before
      # authorization is consulted (same lifecycle as 028). The 403 contract
      # is therefore asserted with a payload that survives validation.
      fresh_pem = MtlsFixtures.deep_client().cert_pem

      create_conn =
        post(
          conn,
          certs_path(tenant_id),
          cert_params(fx, proxy_user_id, %{"name" => "nope", "cert_pem" => fresh_pem})
        )

      assert create_conn.status == 403

      patch_params = %{
        "data" => %{
          "type" => "proxy_client_certificate",
          "id" => cert_id,
          "attributes" => %{"name" => "nope"}
        }
      }

      patch_conn = patch(conn, cert_path(tenant_id, cert_id), patch_params)
      assert patch_conn.status == 403

      deact_conn =
        patch(conn, "#{cert_path(tenant_id, cert_id)}/deactivate", empty_patch(cert_id))

      assert deact_conn.status == 403

      delete_conn = delete(conn, cert_path(tenant_id, cert_id))
      assert delete_conn.status == 403

      # Still there, untouched (verified over HTTP as admin).
      still_conn = get(admin_conn, cert_path(tenant_id, cert_id))
      assert still_json = json_response(still_conn, 200)
      assert still_json["data"]["attributes"]["name"] == created["data"]["attributes"]["name"]
    end
  end
end
