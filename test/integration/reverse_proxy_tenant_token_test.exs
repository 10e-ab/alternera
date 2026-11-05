defmodule AlterneraProxy.Integration.ReverseProxyTenantTokenTest do
  @moduledoc """
  A tenant's token endpoint (`TokenController`, `Proxy.AccessToken`) and
  sign-in at a reverse site with its tokens (`tenant_token`) over HTTP/1.1:
  client authentication, scopes, the audience a token is for, and what
  stops a token (another site, a revoked key, an assertion presented as
  one, the licence).
  """

  # async: false — shared reverse listeners, the global :features env and named sign-in caches.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Phoenix.ConnTest
  import Plug.Conn, only: [put_req_header: 3, get_resp_header: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1, create_proxy_user: 2]

  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.AccessToken
  alias AlterneraProxy.Proxy.ApiKeySignIn
  alias AlterneraProxy.Proxy.CallerAssertion
  alias AlterneraProxy.Proxy.JwtSignIn
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.TrafficRepo

  @endpoint AlterneraProxyWeb.Endpoint

  setup do
    put_client_auth_feature(true)

    on_exit(fn ->
      ApiKeySignIn.clear()
      JwtSignIn.clear()
      CallerAssertion.clear()
    end)

    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    upstream = start_upstream!(body: "upstream-ok", keep_alive: true)
    host = unique_hostname("token")

    site =
      tenant
      |> create_reverse_site!(hostname: host, upstream_port: upstream.port)
      |> update_reverse_site!(%{sign_in: :required, sign_in_methods: [:tenant_token]})

    user =
      create_proxy_user(tenant, %{
        auth_methods: [:api_key],
        reverse_site_ids: [site.id],
        token_scopes: ["orders:read", "orders:write"]
      })

    key = create_key!(user, tenant, admin)

    %{
      http_port: listeners.http_port,
      tenant: tenant,
      admin: admin,
      upstream: upstream,
      host: host,
      site: site,
      user: user,
      key_record: key,
      key: key.__metadata__.plaintext_key
    }
  end

  defp create_key!(user, tenant, actor) do
    ProxyUserApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{proxy_user_id: user.id, tenant_id: tenant.id, name: "client"},
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.create!(actor: actor, tenant: tenant.id)
  end

  defp put_client_auth_feature(enabled?) do
    original = Application.fetch_env(:alternera_proxy, :features)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:alternera_proxy, :features, value)
        :error -> Application.delete_env(:alternera_proxy, :features)
      end
    end)

    features = Map.new(Application.get_env(:alternera_proxy, :features, %{}))
    Application.put_env(:alternera_proxy, :features, Map.put(features, :client_auth, enabled?))
  end

  defp token_request(tenant_id, form, headers \\ []) do
    conn =
      Enum.reduce(
        headers,
        put_req_header(build_conn(), "content-type", "application/x-www-form-urlencoded"),
        fn {name, value}, conn -> put_req_header(conn, name, value) end
      )

    conn = post(conn, "/oauth/#{tenant_id}/token", URI.encode_query(form))
    {conn, Jason.decode!(conn.resp_body)}
  end

  defp basic(id, secret),
    do: [{"authorization", "Basic " <> Base.encode64("#{id}:#{secret}")}]

  defp issue!(ctx, form \\ %{}) do
    {conn, body} =
      token_request(
        ctx.tenant.id,
        Map.merge(%{"grant_type" => "client_credentials"}, form),
        basic(ctx.user.id, ctx.key)
      )

    assert conn.status == 200, inspect(body)
    body
  end

  defp claims(token) do
    {:ok, _header, claims} = JwtSignIn.peek(token)
    claims
  end

  defp header(token) do
    {:ok, header, _claims} = JwtSignIn.peek(token)
    header
  end

  defp site_request(ctx, path, token, host \\ nil) do
    h1_request(ctx.http_port, "GET", path, [
      {"Host", host || ctx.host},
      {"Authorization", "Bearer " <> token}
    ])
  end

  describe "the token endpoint" do
    test "trades Basic credentials for an at+jwt token for the site", ctx do
      body = issue!(ctx)

      assert body["token_type"] == "Bearer"
      assert body["expires_in"] == 600
      assert body["scope"] == "orders:read orders:write"

      token = body["access_token"]
      assert header(token)["typ"] == "at+jwt"
      assert header(token)["alg"] == "ES256"

      claims = claims(token)
      assert claims["iss"] == CallerAssertion.issuer(ctx.tenant.id)
      assert claims["sub"] == ctx.user.id
      assert claims["client_id"] == ctx.user.id
      assert claims["aud"] == "https://" <> ctx.host
      assert claims["alternera_key_id"] == ctx.key_record.id
      assert claims["exp"] - claims["iat"] == 600
    end

    test "answers no-store, takes the credentials from the body too", ctx do
      {conn, body} =
        token_request(ctx.tenant.id, %{
          "grant_type" => "client_credentials",
          "client_id" => ctx.user.id,
          "client_secret" => ctx.key,
          "scope" => "orders:read"
        })

      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert body["scope"] == "orders:read"
      assert claims(body["access_token"])["scope"] == "orders:read"
    end

    test "refuses a scope the client is not granted", ctx do
      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials", "scope" => "orders:read admin"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "invalid_scope"
      assert body["error_description"] =~ "admin"
    end

    test "refuses a wrong secret or client id with 401 and a challenge", ctx do
      for {id, secret} <- [
            {ctx.user.id, ctx.key <> "x"},
            {Ecto.UUID.generate(), ctx.key}
          ] do
        {conn, body} =
          token_request(ctx.tenant.id, %{"grant_type" => "client_credentials"}, basic(id, secret))

        assert conn.status == 401
        assert body["error"] == "invalid_client"
        assert get_resp_header(conn, "www-authenticate") == [~s(Basic realm="token")]
        assert get_resp_header(conn, "cache-control") == ["no-store"]
      end
    end

    test "refuses another grant type, and credentials sent two ways", ctx do
      {conn, body} =
        token_request(ctx.tenant.id, %{"grant_type" => "password"}, basic(ctx.user.id, ctx.key))

      assert conn.status == 400
      assert body["error"] == "unsupported_grant_type"

      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials", "client_secret" => ctx.key},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "invalid_request"
    end

    test "a key of another tenant is no client of this one", ctx do
      other = create_reverse_tenant!()

      {conn, body} =
        token_request(
          other.id,
          %{"grant_type" => "client_credentials"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 401
      assert body["error"] == "invalid_client"
    end

    test "resource picks the site; one that does not accept tenant tokens is refused", ctx do
      host = unique_hostname("token-b")

      other =
        ctx.tenant
        |> create_reverse_site!(hostname: host, upstream_port: ctx.upstream.port)
        |> update_reverse_site!(%{sign_in: :required, sign_in_methods: [:api_key]})

      update_user!(ctx, %{reverse_site_ids: [ctx.site.id, other.id]})

      body = issue!(ctx, %{"resource" => "https://#{ctx.host}/orders?x=1"})
      assert claims(body["access_token"])["aud"] == "https://" <> ctx.host

      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials", "resource" => "https://#{host}/"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "invalid_target"

      {_conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials", "resource" => "https://nowhere.example/"},
          basic(ctx.user.id, ctx.key)
        )

      assert body["error"] == "invalid_target"
    end

    test "without resource, needs exactly one site the client may get a token for", ctx do
      host = unique_hostname("token-c")

      other =
        ctx.tenant
        |> create_reverse_site!(hostname: host, upstream_port: ctx.upstream.port)
        |> update_reverse_site!(%{sign_in: :required, sign_in_methods: [:tenant_token]})

      update_user!(ctx, %{reverse_site_ids: [ctx.site.id, other.id]})

      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "invalid_target"
      assert body["error_description"] =~ "resource"
    end

    test "refuses a client outside its allowed networks with 403, not counted", ctx do
      ctx.user
      |> Ash.Changeset.for_update(:update, %{allowed_networks: ["198.51.100.0/24"]})
      |> Ash.update!(authorize?: false)

      form = %{"grant_type" => "client_credentials"}

      for _ <- 1..11 do
        {conn, body} = token_request(ctx.tenant.id, form, basic(ctx.user.id, ctx.key))
        assert conn.status == 403
        assert body["error"] == "access_denied"
        assert get_resp_header(conn, "cache-control") == ["no-store"]
      end

      ctx.user
      |> Ash.Changeset.for_update(:update, %{allowed_networks: ["127.0.0.0/8"]})
      |> Ash.update!(authorize?: false)

      assert %{"access_token" => _} = issue!(ctx)
    end

    test "issues nothing to a client whose user does not sign in with keys", ctx do
      ctx.user
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:password]})
      |> Ash.update!(authorize?: false)

      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "unauthorized_client"
    end

    test "uses the tenant's lifetime", ctx do
      ctx.tenant
      |> Ash.Changeset.for_update(:update_reverse_proxy, %{access_token_lifetime_s: 120},
        actor: ctx.admin
      )
      |> Ash.update!()

      assert issue!(ctx)["expires_in"] == 120
    end

    test "without the licence issues nothing", ctx do
      put_client_auth_feature(false)

      {conn, body} =
        token_request(
          ctx.tenant.id,
          %{"grant_type" => "client_credentials"},
          basic(ctx.user.id, ctx.key)
        )

      assert conn.status == 400
      assert body["error"] == "unauthorized_client"
    end
  end

  describe "a site that accepts tenant tokens" do
    test "signs the caller in as its proxy user; the upstream never sees the token", ctx do
      token = issue!(ctx)["access_token"]

      assert {:ok, %{status: 200, body: "upstream-ok"}} = site_request(ctx, "/tt-1", token)

      for forwarded <- upstream_requests(ctx.upstream) do
        refute forwarded =~ token
      end

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "tenant_token", ^user_id, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/tt-1",
                   "status_code, auth_method, proxy_user_id::text, request_headers::text"
                 )

        refute headers =~ token
      end)
    end

    test "a pipeline's access block reads the token's scopes", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders writes",
        host_pattern: ctx.host,
        enabled: true,
        priority: 10,
        access_scopes: ["orders:write"],
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "written", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      write = issue!(ctx)["access_token"]
      read = issue!(ctx, %{"scope" => "orders:read"})["access_token"]

      assert {:ok, %{status: 200, body: "written"}} = site_request(ctx, "/tt-w", write)
      assert {:ok, %{status: 403}} = site_request(ctx, "/tt-r", read)
    end

    test "refuses a token minted for another site", ctx do
      host = unique_hostname("token-d")

      other =
        ctx.tenant
        |> create_reverse_site!(hostname: host, upstream_port: ctx.upstream.port)
        |> update_reverse_site!(%{sign_in: :required, sign_in_methods: [:tenant_token]})

      update_user!(ctx, %{reverse_site_ids: [ctx.site.id, other.id]})
      token = issue!(ctx, %{"resource" => "https://#{host}"})["access_token"]

      assert {:ok, %{status: 200}} = site_request(ctx, "/tt-other-ok", token, host)
      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-other", token)
    end

    test "stops a token when its key is turned off", ctx do
      token = issue!(ctx)["access_token"]
      assert {:ok, %{status: 200}} = site_request(ctx, "/tt-before", token)

      ctx.key_record
      |> Ash.Changeset.for_update(:update, %{active: false},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.update!(actor: ctx.admin, tenant: ctx.tenant.id)

      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-after", token)
    end

    test "stops a token when its user stops signing in with keys", ctx do
      token = issue!(ctx)["access_token"]

      ctx.user
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:password]})
      |> Ash.update!(authorize?: false)

      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-keys-off", token)
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "refuses a token used from outside its user's allowed networks", ctx do
      token = issue!(ctx)["access_token"]

      ctx.user
      |> Ash.Changeset.for_update(:update, %{allowed_networks: ["198.51.100.0/24"]})
      |> Ash.update!(authorize?: false)

      assert {:ok, %{status: 403}} = site_request(ctx, "/tt-outside", token)
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "refuses a caller assertion of the same tenant presented as a token", ctx do
      claims =
        CallerAssertion.claims(
          %{method: :api_key, proxy_user_id: ctx.user.id},
          ctx.tenant.id,
          "https://" <> ctx.host,
          60
        )

      {:ok, assertion} = CallerAssertion.sign(ctx.tenant.id, claims)

      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-assertion", assertion)
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "refuses its tokens without the licence", ctx do
      token = issue!(ctx)["access_token"]
      put_client_auth_feature(false)

      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-unlicensed", token)
    end

    test "a token signs in only at a site that lists the method", ctx do
      token = issue!(ctx)["access_token"]
      update_reverse_site!(ctx.site, %{sign_in_methods: [:api_key]})

      assert {:ok, %{status: 401}} = site_request(ctx, "/tt-no-method", token)
    end
  end

  test "the endpoint URL is on the web endpoint", ctx do
    assert AccessToken.endpoint_url(ctx.tenant.id) =~ "/oauth/#{ctx.tenant.id}/token"
  end

  defp update_user!(ctx, attrs) do
    ctx.user
    |> Ash.Changeset.for_update(:update, attrs, actor: ctx.admin, tenant: ctx.tenant.id)
    |> Ash.update!(actor: ctx.admin, tenant: ctx.tenant.id)
  end

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment]) do
      {:ok, %{rows: rows}} -> rows
      {:error, _} -> []
    end
  end
end
