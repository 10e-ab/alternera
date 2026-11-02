defmodule AlterneraProxy.Testing.AuthTokenFetcherTest do
  @moduledoc """
  Contract tests for `AuthTokenFetcher` (025 FR-012 / FR-014).

  The proxy dial is substituted by `AlterneraProxy.Test.StubInternalHttpClient`,
  so these tests assert the *shape* of the outgoing request — grant params,
  client-auth style, `{{VAR}}` resolution — plus expiry defaulting, normalized
  errors (secret-free), and the static-token branch. That the request really
  crosses the proxy over Mint is covered end-to-end by
  `system_test/probe_host_auth_test.exs`, not here.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenFetcher
  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.Variable

  setup do
    Stub.install()

    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp create_profile(tenant_id, attrs) do
    base = %{name: "P-#{System.unique_integer([:positive])}", host_pattern: "idp.example.com"}

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), tenant: tenant_id)
    |> Ash.create!(tenant: tenant_id, authorize?: false)
  end

  test "the token request is recorded in the trace it was given", %{tenant_id: tenant_id} do
    trace_id = Uniq.UUID.uuid7()

    Stub.stub(fn req ->
      assert req.opts[:trace_id] == trace_id
      Stub.json(%{"access_token" => "tok", "expires_in" => 60})
    end)

    profile =
      create_profile(tenant_id, %{
        grant_type: :oauth2_client_credentials,
        token_url: "http://idp.example.com/token",
        client_id: "demo",
        client_secret: "s3cret"
      })

    assert {:ok, %{token: "tok"}} =
             AuthTokenFetcher.fetch(profile, tenant_id, nil, trace_id: trace_id)
  end

  test "the token request names the fetch it is", %{tenant_id: tenant_id} do
    test_pid = self()

    Stub.stub(fn req ->
      send(test_pid, {:token_fetch, req.opts[:token_fetch]})
      Stub.json(%{"access_token" => "tok", "expires_in" => 60})
    end)

    profile =
      create_profile(tenant_id, %{
        grant_type: :oauth2_client_credentials,
        token_url: "http://idp.example.com/token",
        client_id: "demo",
        client_secret: "s3cret"
      })

    assert {:ok, %{token: "tok"}} = AuthTokenFetcher.fetch(profile, tenant_id, nil)

    profile_id = profile.id
    assert_received {:token_fetch, %{profile_id: ^profile_id, environment_id: nil}}
  end

  describe "oauth2_client_credentials" do
    test "sends client credentials in the body (:body) and returns the token", %{
      tenant_id: tenant_id
    } do
      Stub.stub(fn req ->
        params = Stub.form_params(req)
        assert req.method == "POST"
        assert Stub.header(req, "content-type") == "application/x-www-form-urlencoded"
        assert params["grant_type"] == "client_credentials"
        assert params["client_id"] == "demo"
        assert params["client_secret"] == "s3cret"
        assert params["scope"] == "openid"
        # Recorded, with the credentials it carries redacted.
        assert req.opts[:record_exchange] == true
        assert req.opts[:redact_credentials] == true
        Stub.json(%{"access_token" => "tok-1", "expires_in" => 60})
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
      Stub.stub(fn req ->
        params = Stub.form_params(req)
        refute Map.has_key?(params, "client_secret")
        "Basic " <> b64 = Stub.header(req, "authorization")
        assert Base.decode64!(b64) == "demo:s3cret"
        Stub.json(%{"access_token" => "tok-basic"})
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
      Stub.stub(fn req ->
        params = Stub.form_params(req)
        assert params["grant_type"] == "password"
        assert params["username"] == "alice"
        assert params["password"] == "hunter2"
        Stub.json(%{"access_token" => "tok-pw", "expires_in" => 30})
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
      Stub.stub(fn req ->
        params = Stub.form_params(req)
        assert params["grant_type"] == "refresh_token"
        assert params["refresh_token"] == "rt-long-lived"
        Stub.json(%{"access_token" => "tok-rt", "expires_in" => 30})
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
      Stub.stub(fn req ->
        params = Stub.form_params(req)
        assert params["refresh_token"] == "rt-original"

        Stub.json(%{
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

    test "a stale profile still presents the stored refresh token", %{tenant_id: tenant_id} do
      stale =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-spent"
        })

      {:ok, _} =
        stale
        |> Ash.Changeset.for_update(:rotate_refresh_token, %{refresh_token: "rt-current"},
          tenant: tenant_id,
          authorize?: false
        )
        |> Ash.update(authorize?: false)

      Stub.stub(fn req ->
        assert URI.decode_query(IO.iodata_to_binary(req.body))["refresh_token"] == "rt-current"
        Stub.json(200, %{"access_token" => "at", "expires_in" => 3600})
      end)

      assert {:ok, %{token: "at"}} = AuthTokenFetcher.fetch(stale, tenant_id, nil)
    end

    test "the cluster hears of a rotation, and only of a rotation", %{tenant_id: tenant_id} do
      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-first"
        })

      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "auth_profiles:changes")

      fetch = fn ->
        Task.await(Task.async(fn -> AuthTokenFetcher.fetch(profile, tenant_id, nil) end))
      end

      Stub.stub(fn _req -> Stub.json(%{"access_token" => "at", "expires_in" => 3600}) end)
      assert {:ok, _} = fetch.()
      refute_received {:auth_profile_rotated, ^tenant_id}

      Stub.stub(fn _req ->
        Stub.json(%{"access_token" => "at", "expires_in" => 3600, "refresh_token" => "rt-second"})
      end)

      assert {:ok, _} = fetch.()
      assert_received {:auth_profile_rotated, ^tenant_id}
    end

    test "concurrent fetches on one profile never present a token twice", %{
      tenant_id: tenant_id
    } do
      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_refresh_token,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          refresh_token: "rt-0"
        })

      {:ok, seen} = Agent.start_link(fn -> [] end)

      Stub.stub(fn req ->
        presented = URI.decode_query(IO.iodata_to_binary(req.body))["refresh_token"]

        number =
          Agent.get_and_update(seen, fn tokens ->
            {length(tokens) + 1, [presented | tokens]}
          end)

        Process.sleep(20)

        Stub.json(200, %{
          "access_token" => "at-#{number}",
          "refresh_token" => "rt-#{number}",
          "expires_in" => 3600
        })
      end)

      1..4
      |> Enum.map(fn _ ->
        Task.async(fn -> AuthTokenFetcher.fetch(profile, tenant_id, nil) end)
      end)
      |> Task.await_many(10_000)
      |> Enum.each(&assert {:ok, _} = &1)

      presented = Agent.get(seen, & &1)
      assert length(presented) == 4
      assert presented == Enum.uniq(presented)
    end

    test "does not rewrite the refresh token when the IdP returns the same one", %{
      tenant_id: tenant_id
    } do
      Stub.stub(fn _req ->
        Stub.json(%{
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

      Stub.stub(fn req ->
        params = Stub.form_params(req)
        assert Stub.uri(req).host == "idp.example.com"
        assert params["client_id"] == "resolved-client"
        assert params["scope"] == "api.read"
        Stub.json(%{"access_token" => "tok-var"})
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

      Stub.stub(fn _req ->
        send(test_pid, :http_called)
        Stub.json(%{"access_token" => "should-not-happen"})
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
      Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-noexp"}) end)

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
      Stub.stub(fn _req -> Stub.text(401, "unauthorized") end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "401"
      refute detail =~ "s3cret"
    end

    test "non-2xx surfaces the RFC 6749 error body", %{tenant_id: tenant_id, profile: profile} do
      Stub.stub(fn _req ->
        Stub.json(401, %{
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
      Stub.stub(fn _req -> Stub.text(200, "<html>not json</html>") end)

      assert {:error, %{type: :auth_token_fetch_failed}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)
    end

    test "missing access_token", %{tenant_id: tenant_id, profile: profile} do
      Stub.stub(fn _req -> Stub.json(%{"token_type" => "Bearer"}) end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "access_token"
    end

    test "connection refused", %{tenant_id: tenant_id, profile: profile} do
      Stub.stub(fn _req -> {:error, {:unreachable, :econnrefused}} end)

      assert {:error, %{type: :auth_token_fetch_failed, detail: detail}} =
               AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert detail =~ "unreachable"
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
          [:alternera_proxy, :auth_profile, :token_fetch, :start],
          [:alternera_proxy, :auth_profile, :token_fetch, :stop]
        ],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Stub.stub(fn _req -> Stub.json(%{"access_token" => "tok-tel"}) end)

      profile =
        create_profile(tenant_id, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret"
        })

      assert {:ok, _} = AuthTokenFetcher.fetch(profile, tenant_id, nil)

      assert_received {:telemetry, [:alternera_proxy, :auth_profile, :token_fetch, :start], meta}
      assert meta.grant_type == :oauth2_client_credentials
      assert meta.tenant_id == tenant_id
      assert meta.profile_id == profile.id
      refute Map.has_key?(meta, :client_secret)
      assert_received {:telemetry, [:alternera_proxy, :auth_profile, :token_fetch, :stop], _meta}
    end
  end
end
