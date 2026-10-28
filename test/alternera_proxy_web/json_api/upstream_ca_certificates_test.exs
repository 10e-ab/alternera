defmodule AlterneraProxyWeb.JsonApi.UpstreamCaCertificatesTest do
  @moduledoc """
  Regression test for the UpstreamCaCertificate JSON:API single-record
  routes under `/api/json/tenants/:tenant_id/upstream-ca-certificates`.

  Bug: the nested route scopes single-record fetches (GET /:id, PATCH,
  DELETE) on a `%{id, tenant_id}` path filter, and
  `Ash.Filter.parse_input` rejects non-public fields — with `tenant_id`
  only auto-defined (private) by `belongs_to :tenant`, these routes
  returned 400 `something_went_wrong` (raw CaseClauseError inside
  AshJsonApi.Controllers.Helpers) instead of working. Same defect was
  found and fixed on `UpstreamClientCertificate`; `ServerCertificate`
  carries the original precedent (explicit public `tenant_id`
  attribute, see its comment).

  Auth mirrors `AlterneraProxyWeb.ServerCertificatesApiTest` (super-admin
  bearer key): the resource's write policy predates the current
  membership role names, so member-role write coverage is out of scope
  here — this file pins the ROUTES, not the policy matrix.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.SSL.UpstreamCaCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    admin =
      TestHelpers.create_user(%{is_super_admin: true, current_tenant_id: tenant.id})

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          name: "ca api test key",
          role: :super_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, fx: fx, tenant_id: tenant.id}
  end

  defp certs_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/upstream-ca-certificates"
  defp cert_path(tenant_id, id), do: "#{certs_path(tenant_id)}/#{id}"

  # The create action derives nothing — callers (LiveView/MCP) parse the
  # PEM and pass the metadata, so this helper does too.
  defp create_ca_cert!(tenant_id, fx) do
    now = DateTime.utc_now(:second)

    UpstreamCaCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        name: "ca-#{System.unique_integer([:positive])}",
        description: "regression fixture",
        cert_pem: fx.client.root_pem,
        subject: "CN=Test Root CA",
        issuer: "CN=Test Root CA",
        valid_from: now,
        valid_until: DateTime.add(now, 365, :day),
        fingerprint_sha256:
          :crypto.hash(:sha256, fx.client.root_der) |> Base.encode16(case: :lower),
        serial_number: "01",
        key_type: "RSA",
        key_size: 2048
      },
      tenant: tenant_id,
      authorize?: false
    )
    |> Ash.create!()
  end

  test "GET /:id returns the certificate (not 400 something_went_wrong)", %{
    conn: conn,
    tenant_id: tenant_id,
    fx: fx
  } do
    cert = create_ca_cert!(tenant_id, fx)

    conn = get(conn, cert_path(tenant_id, cert.id))

    assert json = json_response(conn, 200)
    assert json["data"]["id"] == cert.id
    assert json["data"]["attributes"]["name"] == cert.name
    assert json["data"]["attributes"]["fingerprint_sha256"] == cert.fingerprint_sha256
  end

  test "PATCH /:id updates name/description", %{conn: conn, tenant_id: tenant_id, fx: fx} do
    cert = create_ca_cert!(tenant_id, fx)

    params = %{
      "data" => %{
        "type" => "upstream_ca_certificate",
        "id" => cert.id,
        "attributes" => %{"name" => "renamed-ca", "description" => "updated"}
      }
    }

    conn = patch(conn, cert_path(tenant_id, cert.id), params)

    assert json = json_response(conn, 200)
    assert json["data"]["attributes"]["name"] == "renamed-ca"
    assert json["data"]["attributes"]["description"] == "updated"
  end

  test "DELETE /:id removes the certificate", %{conn: conn, tenant_id: tenant_id, fx: fx} do
    cert = create_ca_cert!(tenant_id, fx)

    delete_conn = delete(conn, cert_path(tenant_id, cert.id))
    assert json_response(delete_conn, 200)

    assert {:ok, nil} =
             Ash.get(UpstreamCaCertificate, cert.id,
               tenant: tenant_id,
               authorize?: false,
               error?: false
             )

    gone_conn = get(conn, cert_path(tenant_id, cert.id))
    assert json_response(gone_conn, 404)
  end

  test "GET index still lists (guard: collection route unaffected)", %{
    conn: conn,
    tenant_id: tenant_id,
    fx: fx
  } do
    cert = create_ca_cert!(tenant_id, fx)

    conn = get(conn, certs_path(tenant_id))

    assert json = json_response(conn, 200)
    assert Enum.any?(json["data"], &(&1["id"] == cert.id))
  end
end
