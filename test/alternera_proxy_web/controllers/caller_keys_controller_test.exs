defmodule AlterneraProxyWeb.CallerKeysControllerTest do
  @moduledoc """
  The published caller-assertion key set
  (`GET /.well-known/alternera/:tenant_id/jwks.json`): public keys only,
  no session, any `Accept`, and the same empty answer for a tenant that has
  never signed as for an id that names none.

  `async: false`: the signing key cache is a named ETS table.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  alias AlterneraProxy.Proxy.CallerAssertion

  setup do
    CallerAssertion.clear()
    on_exit(fn -> CallerAssertion.clear() end)
    {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
  end

  test "publishes the tenant's public key, cacheable, without a session", %{
    conn: conn,
    tenant: tenant
  } do
    {:ok, key} = CallerAssertion.rotate(tenant.id)

    conn =
      conn
      |> put_req_header("accept", "application/jwk-set+json")
      |> get("/.well-known/alternera/#{tenant.id}/jwks.json")

    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["public, max-age=300"]
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "application/jwk-set+json"

    assert %{"keys" => [public]} = Jason.decode!(conn.resp_body)
    assert public["kid"] == key.kid
    refute Map.has_key?(public, "d")
  end

  test "a tenant with no key and an unknown tenant look the same", %{conn: conn, tenant: tenant} do
    for id <- [tenant.id, Ecto.UUID.generate()] do
      conn = get(conn, "/.well-known/alternera/#{id}/jwks.json")
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"keys" => []}
    end
  end

  test "a malformed tenant id is not found", %{conn: conn} do
    assert get(conn, "/.well-known/alternera/not-a-uuid/jwks.json").status == 404
  end
end
