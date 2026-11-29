defmodule AlterneraProxyWeb.Plugs.ApiSessionAuthTest do
  @moduledoc """
  The JSON:API at /api/json answers the signed-in browser session (the
  Swagger UI's "Try it out") when the call carries the session's CSRF token,
  on reads as well as writes; a bearer token still wins, and the gates after
  the plug still apply to a session caller.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, admin: admin}
  end

  defp base(tenant), do: "/api/json/tenants/#{tenant.id}/resources/finance/currency"

  defp json_api(conn) do
    conn
    |> put_req_header("accept", "application/vnd.api+json")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  # Phoenix.ConnTest skips CSRF checks unless told otherwise.
  defp checked(conn), do: put_private(conn, :plug_skip_csrf_protection, false)

  # Signs `user` in and opens the Swagger UI page, as a browser would:
  # returns the conn holding the session cookie and the token the page sends.
  defp swagger_session(user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn =
      build_conn()
      |> checked()
      |> init_test_session(%{"user_token" => token})
      |> get("/api/json/swaggerui")

    [_, csrf] =
      Regex.run(~r/request\.headers\["x-csrf-token"\] = "([^"]+)"/, html_response(conn, 200))

    {conn, csrf}
  end

  defp next(conn, csrf) do
    conn = conn |> recycle() |> checked() |> json_api()
    if csrf, do: put_req_header(conn, "x-csrf-token", csrf), else: conn
  end

  defp payload(code),
    do: %{
      "data" => %{"type" => "finance.currency", "attributes" => %{"code" => code, "name" => code}}
    }

  test "the Swagger UI page loads Swagger UI from our own origin under the CSP" do
    conn = build_conn() |> get("/api/json/swaggerui")
    html = html_response(conn, 200)

    assert html =~ ~s(src="/assets/swagger-ui/swagger-ui-bundle.js")
    refute html =~ "cdnjs"
    [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "script-src 'self' 'nonce-"
    assert html =~ ~s(<script nonce=")
  end

  test "a read with the page's token is answered for the session's user", %{
    tenant: tenant,
    admin: admin
  } do
    {conn, csrf} = swagger_session(admin)
    assert %{"data" => []} = conn |> next(csrf) |> get(base(tenant)) |> json_response(200)
  end

  test "a session read without the token is refused with 403", %{tenant: tenant, admin: admin} do
    {conn, _csrf} = swagger_session(admin)

    assert %{"error" => "Invalid CSRF token"} =
             conn |> next(nil) |> get(base(tenant)) |> json_response(403)
  end

  test "a token from another session is refused", %{tenant: tenant, admin: admin} do
    {conn, _csrf} = swagger_session(admin)
    {_other_conn, other_csrf} = swagger_session(admin)

    assert conn |> next(other_csrf) |> get(base(tenant)) |> json_response(403)
  end

  test "a session write without the token is refused, with it goes through", %{
    tenant: tenant,
    admin: admin
  } do
    {conn, csrf} = swagger_session(admin)

    assert conn |> next(nil) |> post(base(tenant), payload("SEK")) |> json_response(403)

    body = conn |> next(csrf) |> post(base(tenant), payload("SEK")) |> json_response(201)
    assert body["data"]["attributes"]["code"] == "SEK"
  end

  test "without a session or a key the API still answers 401", %{tenant: tenant} do
    assert build_conn() |> checked() |> json_api() |> get(base(tenant)) |> json_response(401)
  end

  test "the session is not accepted on /api outside /api/json", %{tenant: tenant, admin: admin} do
    {conn, csrf} = swagger_session(admin)

    assert conn
           |> next(csrf)
           |> get("/api/tenants/#{tenant.id}/resources/finance/currency")
           |> json_response(401)
  end

  test "a session user who must change their password is refused with 403", %{
    tenant: tenant,
    admin: admin
  } do
    {conn, csrf} = swagger_session(admin)
    Ash.Seed.update!(admin, %{must_change_password: true})

    assert %{"error" => "Password change required"} =
             conn |> next(csrf) |> get(base(tenant)) |> json_response(403)
  end

  test "a session user gets nothing in a tenant they do not belong to", %{admin: admin} do
    other_tenant = create_tenant()
    {conn, csrf} = swagger_session(admin)

    response = conn |> next(csrf) |> get(base(other_tenant))
    assert response.status in [403, 404]
  end

  test "a bearer key wins over the session and needs no CSRF token", %{
    tenant: tenant,
    admin: admin
  } do
    key = create_api_key(admin, tenant, %{role: :tenant_admin}).__metadata__[:plaintext_api_key]
    {conn, _csrf} = swagger_session(admin)

    assert conn
           |> next(nil)
           |> put_req_header("authorization", "Bearer #{key}")
           |> post(base(tenant), payload("EUR"))
           |> json_response(201)
  end
end
