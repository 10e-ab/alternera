defmodule ReactiveProxy.Testing.AuthTokenFetcherTest do
  @moduledoc """
  Contract tests for `AuthTokenFetcher` (025 FR-012 / FR-014).

  The token endpoint is stubbed in-process via `Req.Test` (the `:body` egress
  through the real proxy is covered by the integration test). These tests
  assert the request shape per grant, client-auth style, `{{VAR}}` resolution,
  expiry defaulting, normalized errors (secret-free), and the static-token
  branch.
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenFetcher
  alias ReactiveProxy.Testing.Environment
  alias ReactiveProxy.Testing.Variable

  setup do
    Application.put_env(:reactive_proxy, :auth_token_fetcher_req_options,
      plug: {Req.Test, AuthTokenFetcherTest}
    )

    on_exit(fn -> Application.delete_env(:reactive_proxy, :auth_token_fetcher_req_options) end)

    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp create_profile(tenant_id, attrs) do
    base = %{name: "P-#{System.unique_integer([:positive])}", host_pattern: "idp.example.com"}

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), tenant: tenant_id)
    |> Ash.create!(tenant: tenant_id, authorize?: false)
  end

  defp read_form(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {URI.decode_query(body), conn}
  end

  describe "oauth2_client_credentials" do
    test "sends client credentials in the body (:body) and returns the token", %{
      tenant_id: tenant_id
    } do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        assert conn.method == "POST"
        assert params["grant_type"] == "client_credentials"
        assert params["client_id"] == "demo"
        assert params["client_secret"] == "s3cret"
        assert params["scope"] == "openid"
        Req.Test.json(conn, %{"access_token" => "tok-1", "expires_in" => 60})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret",
          scope: "openid",
          client_auth_method: :body
        })

      assert {:ok, %{token: "tok-1", expires_at: %DateTime{} = exp, header_prefix: "Bearer"}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert DateTime.compare(exp, DateTime.utc_now()) == :gt
    end

    test "sends client credentials as a Basic header (:basic_header), not in the body", %{
      tenant_id: tenant_id
    } do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        refute Map.has_key?(params, "client_secret")
        {"authorization", "Basic " <> b64} = List.keyfind(conn.req_headers, "authorization", 0)
        assert Base.decode64!(b64) == "demo:s3cret"
        Req.Test.json(conn, %{"access_token" => "tok-basic"})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret",
          client_auth_method: :basic_header
        })

      assert {:ok, %{token: "tok-basic"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end
  end

  describe "password + refresh_token grants" do
    test "password grant sends username + password", %{tenant_id: tenant_id} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        assert params["grant_type"] == "password"
        assert params["username"] == "alice"
        assert params["password"] == "hunter2"
        Req.Test.json(conn, %{"access_token" => "tok-pw", "expires_in" => 30})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_password,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          username: "alice",
          password: "hunter2"
        })

      assert {:ok, %{token: "tok-pw"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end

    test "refresh_token grant sends the refresh token", %{tenant_id: tenant_id} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        assert params["grant_type"] == "refresh_token"
        assert params["refresh_token"] == "rt-long-lived"
        Req.Test.json(conn, %{"access_token" => "tok-rt", "expires_in" => 30})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-long-lived"
        })

      assert {:ok, %{token: "tok-rt"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end

    test "persists a rotated refresh token returned by the IdP", %{tenant_id: tenant_id} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        assert params["refresh_token"] == "rt-original"

        Req.Test.json(conn, %{
          "access_token" => "tok-rt",
          "refresh_token" => "rt-rotated",
          "expires_in" => 30
        })
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-original"
        })

      assert {:ok, %{token: "tok-rt"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)

      reloaded = Ash.get!(AuthProfile, profile.id, tenant: tenant_id, authorize?: false)
      assert {:ok, "rt-rotated"} = AuthProfile.get_decrypted_refresh_token(reloaded)
    end

    test "does not rewrite the refresh token when the IdP returns the same one", %{
      tenant_id: tenant_id
    } do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {_params, conn} = read_form(conn)

        Req.Test.json(conn, %{
          "access_token" => "tok-rt",
          "refresh_token" => "rt-original",
          "expires_in" => 30
        })
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-original"
        })

      updated_before = profile.updated_at

      assert {:ok, %{token: "tok-rt"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)

      reloaded = Ash.get!(AuthProfile, profile.id, tenant: tenant_id, authorize?: false)
      assert reloaded.updated_at == updated_before
    end
  end

  describe "variable resolution" do
    test "resolves {{VARS}} in token_url/client_id/scope per environment", %{tenant_id: tenant_id} do
      {:ok, env} =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Prod"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      for {k, v} <- [
            {"IDP", "idp.example.com"},
            {"CID", "resolved-client"},
            {"SCOPE", "api.read"}
          ] do
        Variable
        |> Ash.Changeset.for_create(:create, %{key: k, value: v, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id, authorize?: false)
      end

      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        {params, conn} = read_form(conn)
        assert conn.host == "idp.example.com"
        assert params["client_id"] == "resolved-client"
        assert params["scope"] == "api.read"
        Req.Test.json(conn, %{"access_token" => "tok-var"})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://{{IDP}}/token",
          client_id: "{{CID}}",
          client_secret: "s",
          scope: "{{SCOPE}}"
        })

      assert {:ok, %{token: "tok-var"}} = AuthTokenFetcher.fetch(profile, tenant_id, env.id)
    end

    test "unresolvable placeholder errors WITHOUT any HTTP call", %{tenant_id: tenant_id} do
      test_pid = self()

      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        send(test_pid, :http_called)
        Req.Test.json(conn, %{"access_token" => "should-not-happen"})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://{{MISSING}}/token",
          client_id: "demo",
          client_secret: "s"
        })

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "MISSING"
      refute_received :http_called
    end
  end

  describe "expiry defaulting" do
    test "missing expires_in defaults to +300s", %{tenant_id: tenant_id} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Req.Test.json(conn, %{"access_token" => "tok-noexp"})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s"
        })

      before = DateTime.add(DateTime.utc_now(), 290, :second)
      after_ = DateTime.add(DateTime.utc_now(), 310, :second)

      assert {:ok, %{expires_at: exp}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)
      assert DateTime.compare(exp, before) == :gt
      assert DateTime.compare(exp, after_) == :lt
    end
  end

  describe "error normalization (no secrets in detail)" do
    setup %{tenant_id: tenant_id} do
      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret-do-not-leak"
        })

      {:ok, profile: profile}
    end

    test "non-2xx", %{tenant_id: tenant_id, profile: profile} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Plug.Conn.send_resp(conn, 401, "unauthorized")
      end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "401"
      refute detail =~ "s3cret"
    end

    test "non-2xx surfaces the RFC 6749 error body", %{tenant_id: tenant_id, profile: profile} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{
          "error" => "unauthorized_client",
          "error_description" => "Invalid client or Invalid client credentials"
        })
      end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "401"
      assert detail =~ "unauthorized_client: Invalid client or Invalid client credentials"
      refute detail =~ "s3cret"
    end

    test "non-JSON 2xx", %{tenant_id: tenant_id, profile: profile} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Plug.Conn.send_resp(conn, 200, "<html>not json</html>")
      end)

      assert {:error, %{type: :auth_token_fetch_failed}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end

    test "missing access_token", %{tenant_id: tenant_id, profile: profile} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Req.Test.json(conn, %{"token_type" => "Bearer"})
      end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "access_token"
    end

    test "connection refused", %{tenant_id: tenant_id, profile: profile} do
      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      refute detail =~ "s3cret"
    end
  end

  describe "static_token grant" do
    test "returns the decrypted token; nil expiry never expires", %{tenant_id: tenant_id} do
      profile =
        create_profile(tenant_id, %{grant_type: :static_token, static_token: "tok-static"})

      assert {:ok, %{token: "tok-static", expires_at: nil, header_prefix: "Bearer"}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end

    test "errors when static_token_expires_at is in the past", %{tenant_id: tenant_id} do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      profile =
        create_profile(tenant_id, %{
          grant_type: :static_token,
          static_token: "tok-static",
          static_token_expires_at: past
        })

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "expired"
    end
  end

  describe "telemetry" do
    test "emits token_fetch events with credential-free metadata", %{tenant_id: tenant_id} do
      test_pid = self()
      handler_id = "auth-token-fetcher-test-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        [
          [:reactive_proxy, :auth_profile, :token_fetch, :start],
          [:reactive_proxy, :auth_profile, :token_fetch, :stop]
        ],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(AuthTokenFetcherTest, fn conn ->
        Req.Test.json(conn, %{"access_token" => "tok-tel"})
      end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret"
        })

      assert {:ok, _} = AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert_received {:telemetry, [:reactive_proxy, :auth_profile, :token_fetch, :start], meta}
      assert meta.grant_type == :oauth2_client_credentials
      assert meta.tenant_id == tenant_id
      assert meta.profile_id == profile.id
      refute Map.has_key?(meta, :client_secret)
      assert_received {:telemetry, [:reactive_proxy, :auth_profile, :token_fetch, :stop], _meta}
    end
  end
end
