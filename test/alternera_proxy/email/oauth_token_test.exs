defmodule AlterneraProxy.Email.OAuthTokenTest do
  @moduledoc """
  Covers `AlterneraProxy.Email.OAuthToken`: caching (one HTTP call serves two
  fetches with the same settings), refresh near expiry, a settings change
  fetching fresh, non-2xx and transport-error handling (with retry on
  transport errors only), and tolerating `expires_in` arriving as a string
  or missing entirely.

  `async: false`: `StubOAuthTokenRequester.install/0` points the real,
  application-supervised `OAuthToken` GenServer at a global
  `Application.put_env/3` seam (the GenServer's own fetch does not run in
  this test's process tree, so a process-scoped seam would be invisible to
  it — see the stub's moduledoc).
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Email.OAuthToken
  alias AlterneraProxy.Test.StubOAuthTokenRequester

  setup do
    StubOAuthTokenRequester.install()
    :ok
  end

  defp settings(overrides \\ %{}) do
    Map.merge(
      %{
        oauth_token_url:
          "https://login.example.com/oauth2/token/#{System.unique_integer([:positive])}",
        oauth_client_id: "client-id",
        oauth_scope: "scope",
        oauth_client_secret: "secret"
      },
      overrides
    )
  end

  test "fetches and returns the access token" do
    StubOAuthTokenRequester.stub(fn _url, _params ->
      StubOAuthTokenRequester.json(%{"access_token" => "tok-1", "expires_in" => 300})
    end)

    assert {:ok, "tok-1"} = OAuthToken.fetch(settings())
  end

  test "sends the client-credentials grant, client id/secret and scope in the form body" do
    settings = settings(%{oauth_client_id: "cid-123", oauth_scope: "scope-x"})

    test_pid = self()

    StubOAuthTokenRequester.stub(fn url, params ->
      send(test_pid, {:request, url, params})
      StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 300})
    end)

    assert {:ok, "tok"} = OAuthToken.fetch(settings)

    assert_received {:request, url, params}
    assert url == settings.oauth_token_url
    assert {"grant_type", "client_credentials"} in params
    assert {"client_id", "cid-123"} in params
    assert {"client_secret", "secret"} in params
    assert {"scope", "scope-x"} in params
  end

  test "caches: two fetches with the same settings make exactly one HTTP call" do
    settings = settings()
    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, _params ->
      send(test_pid, :called)
      StubOAuthTokenRequester.json(%{"access_token" => "tok-cached", "expires_in" => 300})
    end)

    assert {:ok, "tok-cached"} = OAuthToken.fetch(settings)
    assert {:ok, "tok-cached"} = OAuthToken.fetch(settings)

    assert_received :called
    refute_received :called
  end

  test "a settings change (different client_secret) fetches fresh instead of reusing the cache" do
    settings = settings()
    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, params ->
      secret = params |> Map.new() |> Map.get("client_secret")
      send(test_pid, {:called, secret})
      StubOAuthTokenRequester.json(%{"access_token" => "tok-for-#{secret}", "expires_in" => 300})
    end)

    assert {:ok, "tok-for-secret"} = OAuthToken.fetch(settings)
    assert_received {:called, "secret"}

    changed = %{settings | oauth_client_secret: "rotated-secret"}
    assert {:ok, "tok-for-rotated-secret"} = OAuthToken.fetch(changed)
    assert_received {:called, "rotated-secret"}
  end

  test "refreshes once the cached token is within 60s of its deadline" do
    settings = settings()
    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, _params ->
      send(test_pid, :called)
      # 30s lifetime is inside the 60s refresh margin: every fetch must refetch.
      StubOAuthTokenRequester.json(%{"access_token" => "short-lived", "expires_in" => 30})
    end)

    assert {:ok, "short-lived"} = OAuthToken.fetch(settings)
    assert_received :called

    assert {:ok, "short-lived"} = OAuthToken.fetch(settings)
    assert_received :called
  end

  test "does not refresh while comfortably inside the expiry margin" do
    settings = settings()
    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, _params ->
      send(test_pid, :called)
      StubOAuthTokenRequester.json(%{"access_token" => "long-lived", "expires_in" => 3600})
    end)

    assert {:ok, "long-lived"} = OAuthToken.fetch(settings)
    assert_received :called

    assert {:ok, "long-lived"} = OAuthToken.fetch(settings)
    refute_received :called
  end

  test "invalidate/0 clears the cache, forcing the next fetch to refetch" do
    settings = settings()
    test_pid = self()

    StubOAuthTokenRequester.stub(fn _url, _params ->
      send(test_pid, :called)
      StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 3600})
    end)

    assert {:ok, "tok"} = OAuthToken.fetch(settings)
    assert_received :called

    assert :ok = OAuthToken.invalidate()

    assert {:ok, "tok"} = OAuthToken.fetch(settings)
    assert_received :called
  end

  describe "expires_in tolerance" do
    test "an integer expires_in is used directly" do
      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => 3600})
      end)

      assert {:ok, "tok"} = OAuthToken.fetch(settings())
    end

    test "a string expires_in is parsed" do
      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => "3600"})
      end)

      assert {:ok, "tok"} = OAuthToken.fetch(settings())
    end

    test "a missing expires_in defaults to a usable lifetime (does not immediately refetch)" do
      settings = settings()
      test_pid = self()

      StubOAuthTokenRequester.stub(fn _url, _params ->
        send(test_pid, :called)
        StubOAuthTokenRequester.json(%{"access_token" => "tok"})
      end)

      assert {:ok, "tok"} = OAuthToken.fetch(settings)
      assert_received :called

      assert {:ok, "tok"} = OAuthToken.fetch(settings)
      refute_received :called
    end

    test "an unparsable string expires_in falls back to the default lifetime" do
      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(%{"access_token" => "tok", "expires_in" => "not-a-number"})
      end)

      assert {:ok, "tok"} = OAuthToken.fetch(settings())
    end
  end

  describe "non-2xx responses" do
    test "a 400 is reported as an http_error and not retried" do
      settings = settings()
      test_pid = self()

      StubOAuthTokenRequester.stub(fn _url, _params ->
        send(test_pid, :called)

        StubOAuthTokenRequester.json(400, %{
          "error" => "invalid_client",
          "error_description" => "the client secret is wrong"
        })
      end)

      assert {:error, {:http_error, 400}} = OAuthToken.fetch(settings)

      assert_received :called
      refute_received :called
    end

    test "a non-JSON (non-map) body is reported as an invalid response" do
      StubOAuthTokenRequester.stub(fn _url, _params ->
        {:ok, %{status: 200, body: "<html>not json</html>"}}
      end)

      assert {:error, :invalid_response} = OAuthToken.fetch(settings())
    end

    test "a JSON body missing access_token is reported as such" do
      StubOAuthTokenRequester.stub(fn _url, _params ->
        StubOAuthTokenRequester.json(%{"token_type" => "Bearer"})
      end)

      assert {:error, :missing_access_token} = OAuthToken.fetch(settings())
    end
  end

  describe "transport errors" do
    test "retries on a transport error and succeeds if a later attempt does" do
      test_pid = self()
      calls = :counters.new(1, [])

      # The stub runs in the OAuthToken GenServer, not here, so the attempt
      # count lives in a counter both processes can see.
      StubOAuthTokenRequester.stub(fn _url, _params ->
        :counters.add(calls, 1, 1)
        send(test_pid, :called)

        case :counters.get(calls, 1) do
          1 ->
            {:error, :econnrefused}

          _ ->
            StubOAuthTokenRequester.json(%{
              "access_token" => "tok-after-retry",
              "expires_in" => 300
            })
        end
      end)

      assert {:ok, "tok-after-retry"} = OAuthToken.fetch(settings())
      assert_received :called
      assert_received :called
      refute_received :called
    end

    test "gives up after 3 attempts and reports a transport_error" do
      test_pid = self()

      StubOAuthTokenRequester.stub(fn _url, _params ->
        send(test_pid, :called)
        {:error, :econnrefused}
      end)

      assert {:error, :transport_error} = OAuthToken.fetch(settings())

      assert_received :called
      assert_received :called
      assert_received :called
      refute_received :called
    end
  end
end
