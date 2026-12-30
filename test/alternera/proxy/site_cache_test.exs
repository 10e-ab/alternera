defmodule Alternera.Proxy.SiteCacheTest do
  @moduledoc """
  Contract tests for the future `Alternera.Proxy.SiteCache` (026 T006).

  These tests DEFINE the API the implementation must conform to:

  ## Matching semantics

  The raw SNI/Host input is normalized (lowercase, trailing dot stripped);
  `nil`/`""` → `:no_match`. Matching semantics mirror
  `Alternera.Testing.AuthHostMatcher` exactly (data-model.md section 2,
  research.md R4):

    * exact match always beats any wildcard;
    * a wildcard `*.suffix` matches any host ending in `"." <> suffix`
      — one OR MORE leading labels (`a.acme.example` AND `a.b.acme.example`)
      but never the apex `acme.example` itself, and never a partial label
      (`notacme.example` does not match `*.acme.example`);
    * among matching wildcards the longest suffix (most specific) wins.

  ## ETS-backed lookup — `Alternera.Proxy.SiteCache`

      SiteCache.match(hostname) :: {:ok, entry} | :no_match

  reads the public `:reverse_proxy_vhosts` table (data-model.md section 7).
  Table layout contract:

    * exact rows:    `{hostname :: String.t(), entry :: map()}`
    * wildcard rows: `{{:wildcard, suffix :: String.t()}, entry :: map()}`

  ## Effective-serving predicate

      SiteCache.effective?(%{
        installation_enabled: boolean(),
        tenant_enabled: boolean(),
        site_enabled: boolean()
      }) :: boolean()

  encodes the three-layer gating state machine: a site is served iff ALL
  three layers are true; any single
  false layer makes the site absent (indistinguishable from never existed).
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.SiteCache

  @vhosts_table :reverse_proxy_vhosts

  @exact_entry %{site_id: "site-exact", tenant_id: "t1", upstream: {:http, "up1", 8080}}
  @wild_entry %{site_id: "site-wild", tenant_id: "t1", upstream: {:http, "up2", 8080}}
  @deep_wild_entry %{site_id: "site-deep-wild", tenant_id: "t2", upstream: {:http, "up3", 8080}}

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

    test "a name longer than a DNS name is :no_match without a suffix walk" do
      seed([{{:wildcard, "sitecache-test.example"}, @wild_entry}])

      # 64,000 dots cost 32 seconds here: the name is the client's SNI or Host.
      for name <- [
            String.duplicate(".", 64_000) <> "x.sitecache-test.example",
            String.duplicate("a.", 200) <> "sitecache-test.example",
            String.to_charlist(String.duplicate("a.", 200) <> "sitecache-test.example")
          ] do
        {micros, result} = :timer.tc(fn -> SiteCache.match(name) end)
        assert result == :no_match
        assert micros < 50_000
      end

      # The longest name DNS allows still matches, with or without the root dot.
      longest = String.duplicate("a.", 113) <> "aa.x.sitecache-test.example"
      assert byte_size(longest) == 253
      assert {:ok, @wild_entry} = SiteCache.match(longest)
      assert {:ok, @wild_entry} = SiteCache.match(longest <> ".")
      assert {:ok, @wild_entry} = SiteCache.match("a..sitecache-test.example")
    end

    test "unknown host and nil are :no_match" do
      assert :no_match = SiteCache.match("nobody.sitecache-test.example")
      assert :no_match = SiteCache.match(nil)
    end
  end

  describe "SiteCache.vhost_rows/1 (built through HostPattern.Index)" do
    test "exact hostnames become exact rows and *.suffix wildcards suffix rows" do
      rows =
        SiteCache.vhost_rows([
          {"api.sitecache-test.example", @exact_entry},
          {"*.sitecache-test.example", @wild_entry}
        ])

      assert Enum.sort(rows) ==
               Enum.sort([
                 {"api.sitecache-test.example", @exact_entry},
                 {{:wildcard, "sitecache-test.example"}, @wild_entry}
               ])
    end

    test "a row that reads as a pattern or as any host is left out" do
      entry = Map.put(@exact_entry, :hostname, "api-*.sitecache-test.example")

      assert SiteCache.vhost_rows([{"api-*.sitecache-test.example", entry}]) == []
      assert SiteCache.vhost_rows([{"*", Map.put(@exact_entry, :hostname, "*")}]) == []
    end
  end

  describe "SiteCache.effective?/1 (three-layer gating state machine)" do
    test "serves only when all three layers are enabled" do
      assert SiteCache.effective?(%{
               installation_enabled: true,
               tenant_enabled: true,
               site_enabled: true
             })
    end

    test "installation flag off makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: false,
               tenant_enabled: true,
               site_enabled: true
             })
    end

    test "tenant reverse_proxy_enabled=false makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: true,
               tenant_enabled: false,
               site_enabled: true
             })
    end

    test "site enabled=false makes the site absent" do
      refute SiteCache.effective?(%{
               installation_enabled: true,
               tenant_enabled: true,
               site_enabled: false
             })
    end

    test "exhaustive: effective iff every layer is true" do
      for installation <- [true, false],
          tenant <- [true, false],
          site <- [true, false] do
        expected = installation and tenant and site

        assert SiteCache.effective?(%{
                 installation_enabled: installation,
                 tenant_enabled: tenant,
                 site_enabled: site
               }) == expected,
               "expected effective?=#{expected} for " <>
                 "installation=#{installation} tenant=#{tenant} site=#{site}"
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
