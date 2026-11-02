defmodule AlterneraProxy.Testing.AuthHostMatcherTest do
  @moduledoc """
  Contract tests for `AuthHostMatcher` (025 FR-008 / FR-009).

  Host matching compares a target hostname (case-insensitive) against enabled
  profile patterns: exact beats wildcard; among wildcards the longest suffix
  wins; a `*.suffix` matches at any depth, never the suffix itself; disabled
  profiles never participate.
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

  describe "match_url/2" do
    test "exact hostname match", %{tenant_id: tenant_id} do
      profile = create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/")
      assert matched.id == profile.id
    end

    test "match is case-insensitive on the host", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://API.Example.COM/")
    end

    test "*.example.com matches one or more leading labels but not the apex",
         %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "*.example.com"})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://a.example.com/")
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://a.b.example.com/")
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://example.com/")
    end

    test "exact pattern beats a wildcard that also matches", %{tenant_id: tenant_id} do
      exact = create_profile(tenant_id, %{host_pattern: "api.example.com"})
      _wild = create_profile(tenant_id, %{host_pattern: "*.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/")
      assert matched.id == exact.id
    end

    test "among wildcards, the longest suffix wins", %{tenant_id: tenant_id} do
      _short = create_profile(tenant_id, %{host_pattern: "*.example.com"})
      long = create_profile(tenant_id, %{host_pattern: "*.svc.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://a.svc.example.com/")
      assert matched.id == long.id
    end

    test "disabled profiles are ignored", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com", enabled: false})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/")
    end

    test "nil / empty host is :nomatch", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, nil)
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "")
    end

    test "no matching profile is :nomatch", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://other.example.org/")
    end

    # host-pattern-cases.md row 11: a one-label suffix is accepted and
    # matches below it (reverse sites refuse it; auth profiles never did).
    test "*.ai matches openai.ai but not ai", %{tenant_id: tenant_id} do
      profile = create_profile(tenant_id, %{host_pattern: "*.ai"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://openai.ai/")
      assert matched.id == profile.id
      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://ai/")
    end

    # Row 9: the suffix has a dot boundary.
    test "*.ms.com does not match forms.com", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "*.ms.com"})

      assert :nomatch = AuthHostMatcher.match_url(tenant_id, "https://forms.com/")
    end

    test "a trailing dot on the target names the same host", %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com./")
    end

    test "the port test runs before the most-specific pick", %{tenant_id: tenant_id} do
      _exact = create_profile(tenant_id, %{host_pattern: "api.example.com", port: 8443})
      wild = create_profile(tenant_id, %{host_pattern: "*.example.com"})

      assert {:ok, matched} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/")
      assert matched.id == wild.id
    end
  end

  describe "host_of/1" do
    test "extracts lowercased hostname, ignoring scheme/port/path" do
      assert AuthHostMatcher.host_of("https://API.Example.com:8443/orders?x=1") ==
               "api.example.com"

      assert AuthHostMatcher.host_of("http://api.example.com/health") == "api.example.com"
    end

    test "unparseable / hostless input is nil" do
      assert AuthHostMatcher.host_of("not a url") == nil
      assert AuthHostMatcher.host_of("") == nil
    end
  end

  describe "invalidate/1" do
    test "drops the per-tenant cache so a later profile change is seen",
         %{tenant_id: tenant_id} do
      create_profile(tenant_id, %{host_pattern: "api.example.com"})
      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://api.example.com/")

      # A fresh profile added out-of-band is not seen until the cache is dropped.
      create_profile(tenant_id, %{host_pattern: "other.example.com"})
      AuthHostMatcher.invalidate(tenant_id)

      assert {:ok, _} = AuthHostMatcher.match_url(tenant_id, "https://other.example.com/")
    end
  end
end

defmodule AlterneraProxy.Testing.AuthHostMatcherFailedReadTest do
  @moduledoc """
  A read of the enabled profiles that fails is not cached: no profile
  applies to that request and the next one asks again. Until 2026-11-02
  the empty index was cached and stood until the tenant's next profile
  write.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.AuthHostMatcher

  # An id the query rejects: the read fails rather than returning no rows,
  # which is what a database error looks like from here.
  @unreadable_tenant "not-a-uuid"

  test "a failed read matches nothing and caches nothing" do
    AuthHostMatcher.init_cache()

    assert :nomatch = AuthHostMatcher.match_url(@unreadable_tenant, "https://api.example.com/")
    assert :ets.lookup(:auth_host_matcher_cache, @unreadable_tenant) == []
  end
end
