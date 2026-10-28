defmodule AlterneraProxy.Testing.AuthHostMatcherSchemePortTest do
  @moduledoc """
  An `AuthProfile`'s token goes only to https, and only to one port
  (INT-7 part c). `AuthHostMatcher.match_url/2` considers a profile only when
  the URL's scheme is `https` (or `http` with `allow_http`) and its effective
  port equals the profile's `port`, or the scheme default when that is nil.
  The filter runs before the most-specific pick, so a profile that fails the
  scheme or port test never shadows one that passes.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    on_exit(fn -> AuthHostMatcher.invalidate(tenant.id) end)
    {:ok, tenant_id: tenant.id}
  end

  defp create_profile(tenant_id, attrs) do
    base = %{
      name: "P-#{System.unique_integer([:positive])}",
      grant_type: :static_token,
      static_token: "tok-static"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), tenant: tenant_id)
    |> Ash.create!(tenant: tenant_id, authorize?: false)
  end

  describe "scheme" do
    test "an http URL does not match by default", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "http://api.example.com/x")
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/x")
    end

    test "an http URL matches a profile with allow_http, on port 80", %{tenant_id: tenant_id} do
      profile = create_profile(tenant_id, %{host_pattern: "api.example.com", allow_http: true})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "http://api.example.com/x")
      assert matched.id == profile.id
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "http://api.example.com:8080/x")
    end

    test "other schemes never match, even with allow_http", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com", allow_http: true})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "ftp://api.example.com/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "ws://api.example.com/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "wss://api.example.com/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "//api.example.com/x")
    end

    test "the scheme is compared case-insensitively", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "HTTPS://api.example.com/x")

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "HTTP://api.example.com/x")
    end
  end

  describe "port" do
    test "a non-default port does not match a profile with port nil", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://api.example.com:8443/x")
    end

    test "a profile with port 8443 matches only that port", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com", port: 8443})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com:8443/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://api.example.com:9443/x")
    end

    test "the default port matches port nil and port 443", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "nil.example.com"})
      create_profile(tenant_id, %{host_pattern: "explicit.example.com", port: 443})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://nil.example.com/x")
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://nil.example.com:443/x")
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://explicit.example.com/x")
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://explicit.example.com:443/x")
    end

    test "an http profile with an explicit port matches that port", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "127.0.0.1", allow_http: true, port: 4001})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "http://127.0.0.1:4001/x")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "http://127.0.0.1:4002/x")
    end
  end

  describe "specificity" do
    test "an exact profile on the wrong port does not shadow a matching wildcard", %{
      tenant_id: tenant_id
    } do
      create_profile(tenant_id, %{host_pattern: "api.example.com", port: 8443})
      wildcard = create_profile(tenant_id, %{host_pattern: "*.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/x")
      assert matched.id == wildcard.id
    end

    test "an exact profile that disallows http does not shadow an http-allowing wildcard", %{
      tenant_id: tenant_id
    } do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})
      wildcard = create_profile(tenant_id, %{host_pattern: "*.example.com", allow_http: true})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "http://api.example.com/x")
      assert matched.id == wildcard.id
    end

    test "exact still beats wildcard when both pass", %{tenant_id: tenant_id} do
      exact = create_profile(tenant_id, %{host_pattern: "api.example.com"})
      create_profile(tenant_id, %{host_pattern: "*.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/x")
      assert matched.id == exact.id
    end

    test "nil, empty and hostless URLs never match", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, nil)
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "not a url")
    end
  end

  describe "AuthProfile port and allow_http attributes" do
    test "defaults: port nil, allow_http false", %{tenant_id: tenant_id} do
      profile = create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert profile.port == nil
      assert profile.allow_http == false
    end

    test "port outside 1..65535 is refused", %{tenant_id: tenant_id} do
      for bad <- [0, 70_000, -1] do
        assert_raise Ash.Error.Invalid, fn ->
          create_profile(tenant_id, %{host_pattern: "api.example.com", port: bad})
        end
      end
    end

    test "update changes port and allow_http and refreshes the matcher cache", %{
      tenant_id: tenant_id
    } do
      profile = create_profile(tenant_id, %{host_pattern: "api.example.com"})
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "http://api.example.com:8080/x")

      profile
      |> Ash.Changeset.for_update(:update, %{port: 8080, allow_http: true}, tenant: tenant_id)
      |> Ash.update!(tenant: tenant_id, authorize?: false)

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "http://api.example.com:8080/x")
    end
  end
end
