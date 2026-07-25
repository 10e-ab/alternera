defmodule ReactiveProxy.ReverseProxy.SiteCacheTest do
  @moduledoc """
  Contract tests for the future `ReactiveProxy.ReverseProxy.SiteCache` (026 T006).

  These tests DEFINE the API the implementation must conform to:

  ## Pure matcher — `ReactiveProxy.ReverseProxy.SiteCache.Matcher`

      Matcher.match(hostname, exact_map, wildcards) :: {:ok, entry} | :no_match

    * `exact_map`  — `%{normalized_hostname => entry}`
    * `wildcards`  — `[{suffix, entry}]` where `suffix` is the pattern with the
      leading `"*."` stripped (e.g. `"acme.example"` for `*.acme.example`),
      pre-normalized (lowercase, no trailing dot). Order-independent.
    * `hostname`   — raw SNI/Host input; the matcher normalizes it
      (lowercase, trailing dot stripped). `nil`/`""` → `:no_match`.

  Matching semantics mirror `ReactiveProxy.Testing.AuthHostMatcher` exactly
  (data-model.md section 2, research.md R4):

    * exact match always beats any wildcard;
    * a wildcard `*.suffix` matches any host ending in `"." <> suffix`
      — one OR MORE leading labels (`a.acme.example` AND `a.b.acme.example`)
      but never the apex `acme.example` itself, and never a partial label
      (`notacme.example` does not match `*.acme.example`);
    * among matching wildcards the longest suffix (most specific) wins.

  ## ETS-backed lookup — `ReactiveProxy.ReverseProxy.SiteCache`

      SiteCache.match(hostname) :: {:ok, entry} | :no_match

  reads the public `:reverse_proxy_vhosts` table (data-model.md section 7).
  Table layout contract:

    * exact rows:    `{hostname :: String.t(), entry :: map()}`
    * wildcard rows: `{{:wildcard, suffix :: String.t()}, entry :: map()}`

  ## Effective-serving predicate

      SiteCache.effective?(%{
        installation_enabled: boolean(),
        licensed: boolean(),
        tenant_enabled: boolean(),
        site_enabled: boolean()
      }) :: boolean()

  encodes the four-layer gating state machine of data-model.md "State
  transitions": a site is served iff ALL four layers are true; any single
  false layer makes the site absent (indistinguishable from never existed).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.ReverseProxy.SiteCache
  alias ReactiveProxy.ReverseProxy.SiteCache.Matcher

  @vhosts_table :reverse_proxy_vhosts

  @exact_entry %{site_id: "site-exact", tenant_id: "t1", upstream: {:http, "up1", 8080}}
  @wild_entry %{site_id: "site-wild", tenant_id: "t1", upstream: {:http, "up2", 8080}}
  @deep_wild_entry %{site_id: "site-deep-wild", tenant_id: "t2", upstream: {:http, "up3", 8080}}

  describe "Matcher.match/3 (pure)" do
    test "exact hostname hit returns its entry" do
      exact = %{"api.acme.example" => @exact_entry}

      assert {:ok, @exact_entry} = Matcher.match("api.acme.example", exact, [])
    end

    test "exact match beats a wildcard that also matches" do
      exact = %{"api.acme.example" => @exact_entry}
      wildcards = [{"acme.example", @wild_entry}]

      assert {:ok, @exact_entry} = Matcher.match("api.acme.example", exact, wildcards)
    end

    test "*.acme.example matches one or more leading labels but never the apex" do
      wildcards = [{"acme.example", @wild_entry}]

      assert {:ok, @wild_entry} = Matcher.match("a.acme.example", %{}, wildcards)
      assert {:ok, @wild_entry} = Matcher.match("a.b.acme.example", %{}, wildcards)
      assert :no_match = Matcher.match("acme.example", %{}, wildcards)
    end

    test "wildcard suffix must align on a label boundary" do
      wildcards = [{"acme.example", @wild_entry}]

      assert :no_match = Matcher.match("notacme.example", %{}, wildcards)
    end

    test "among matching wildcards the longest suffix wins, regardless of list order" do
      wildcards = [{"example", @wild_entry}, {"acme.example", @deep_wild_entry}]

      assert {:ok, @deep_wild_entry} = Matcher.match("a.acme.example", %{}, wildcards)

      # Same result with the list reversed — specificity, not position, decides.
      assert {:ok, @deep_wild_entry} =
               Matcher.match("a.acme.example", %{}, Enum.reverse(wildcards))

      # A host only covered by the shorter suffix still matches it.
      assert {:ok, @wild_entry} = Matcher.match("other.example", %{}, wildcards)
    end

    test "hostname is normalized: case-insensitive" do
      exact = %{"api.acme.example" => @exact_entry}
      wildcards = [{"acme.example", @wild_entry}]

      assert {:ok, @exact_entry} = Matcher.match("API.Acme.EXAMPLE", exact, wildcards)
      assert {:ok, @wild_entry} = Matcher.match("A.ACME.Example", %{}, wildcards)
    end

    test "hostname is normalized: trailing dot stripped" do
      exact = %{"api.acme.example" => @exact_entry}
      wildcards = [{"acme.example", @wild_entry}]

      assert {:ok, @exact_entry} = Matcher.match("api.acme.example.", exact, wildcards)
      assert {:ok, @wild_entry} = Matcher.match("a.acme.example.", %{}, wildcards)
    end

    test "unknown host is :no_match" do
      exact = %{"api.acme.example" => @exact_entry}
      wildcards = [{"acme.example", @wild_entry}]

      assert :no_match = Matcher.match("unknown.other.example", exact, wildcards)
    end

    test "nil and empty hostname are :no_match" do
      exact = %{"api.acme.example" => @exact_entry}

      assert :no_match = Matcher.match(nil, exact, [])
      assert :no_match = Matcher.match("", exact, [])
    end
  end

  describe "SiteCache.match/1 (ETS :reverse_proxy_vhosts)" do
    setup do
      ensure_vhosts_table()
      :ok
    end

    test "exact entry seeded in ETS resolves" do
      seed([{"exact.sitecache-test.example", @exact_entry}])

      assert {:ok, @exact_entry} = SiteCache.match("exact.sitecache-test.example")
    end

    test "exact beats wildcard in the live table" do
      seed([
        {"api.sitecache-test.example", @exact_entry},
        {{:wildcard, "sitecache-test.example"}, @wild_entry}
      ])

      assert {:ok, @exact_entry} = SiteCache.match("api.sitecache-test.example")
      assert {:ok, @wild_entry} = SiteCache.match("other.sitecache-test.example")
    end

    test "most specific wildcard wins in the live table" do
      seed([
        {{:wildcard, "sitecache-test.example"}, @wild_entry},
        {{:wildcard, "deep.sitecache-test.example"}, @deep_wild_entry}
      ])

      assert {:ok, @deep_wild_entry} = SiteCache.match("a.deep.sitecache-test.example")
      assert {:ok, @wild_entry} = SiteCache.match("a.sitecache-test.example")
    end

    test "wildcard never matches its own apex" do
      seed([{{:wildcard, "sitecache-test.example"}, @wild_entry}])

      assert :no_match = SiteCache.match("sitecache-test.example")
    end

    test "lookup normalizes case and trailing dot" do
      seed([{"norm.sitecache-test.example", @exact_entry}])

      assert {:ok, @exact_entry} = SiteCache.match("NORM.SiteCache-Test.EXAMPLE")
      assert {:ok, @exact_entry} = SiteCache.match("norm.sitecache-test.example.")
    end

    test "unknown host and nil are :no_match" do
      assert :no_match = SiteCache.match("nobody.sitecache-test.example")
      assert :no_match = SiteCache.match(nil)
    end
  end

  describe "SiteCache.effective?/1 (four-layer gating state machine)" do
    test "serves only when all four layers are enabled" do
      assert SiteCache.effective?(%{
               installation_enabled: true,
               licensed: true,
               tenant_enabled: true,
               site_enabled: true
             })
    end

    test "installation flag off makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: false,
               licensed: true,
               tenant_enabled: true,
               site_enabled: true
             })
    end

    test "unlicensed tenant makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: true,
               licensed: false,
               tenant_enabled: true,
               site_enabled: true
             })
    end

    test "tenant reverse_proxy_enabled=false makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: true,
               licensed: true,
               tenant_enabled: false,
               site_enabled: true
             })
    end

    test "site enabled=false makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: true,
               licensed: true,
               tenant_enabled: true,
               site_enabled: false
             })
    end

    test "exhaustive: effective iff every layer is true" do
      for installation <- [true, false],
          licensed <- [true, false],
          tenant <- [true, false],
          site <- [true, false] do
        expected = installation and licensed and tenant and site

        assert SiteCache.effective?(%{
                 installation_enabled: installation,
                 licensed: licensed,
                 tenant_enabled: tenant,
                 site_enabled: site
               }) == expected,
               "expected effective?=#{expected} for " <>
                 "installation=#{installation} licensed=#{licensed} " <>
                 "tenant=#{tenant} site=#{site}"
      end
    end
  end

  ## ── helpers ──────────────────────────────────────────────────────────────

  # The real table is created outside the owning GenServer (SettingsCache
  # pattern) as public + named, so seeding it directly from tests is part of
  # the contract. Create it here only if the app has not created it yet.
  defp ensure_vhosts_table do
    case :ets.info(@vhosts_table) do
      :undefined ->
        :ets.new(@vhosts_table, [:set, :public, :named_table, read_concurrency: true])

      _ ->
        :ok
    end
  end

  defp seed(entries) do
    :ets.insert(@vhosts_table, entries)

    on_exit(fn ->
      case :ets.info(@vhosts_table) do
        :undefined -> :ok
        _ -> Enum.each(entries, fn {key, _entry} -> :ets.delete(@vhosts_table, key) end)
      end
    end)
  end
end
