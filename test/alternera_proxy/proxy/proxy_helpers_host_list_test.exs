defmodule AlterneraProxy.Proxy.ProxyHelpersHostListTest do
  @moduledoc """
  The tenant host lists — ignored hosts, recorded hosts and the
  large-payload file-storage domains — share one matcher,
  `ProxyHelpers.host_in_list?/2`, built on `HostPattern` with the two
  tiers a list accepts: an exact host and a `*.domain`.

  A `*.ms.com` entry used to be checked with a bare `String.ends_with?/2`
  on `ms.com`, so it also matched `forms.com`: an ignore entry for one
  domain silently stopped recording another. Both copies of the matcher
  (here and in `BodyStorage`) had the bug.

  A bare entry used to cover the hosts below it as well. It no longer
  does: `example.com` matches only `example.com`, and a domain with its
  subdomains takes two entries, `example.com` and `*.example.com` — what
  the "Passthrough *.<domain>" actions write and what the 044 data migration gave
  every stored bare entry.
  """

  # async: false — one test raises the global log level to see the
  # warning a refused entry logs.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.ProxyHelpers

  describe "a *. wildcard entry" do
    test "matches hosts below the domain at any depth" do
      assert ProxyHelpers.host_in_list?("api.ms.com", ["*.ms.com"])
      assert ProxyHelpers.host_in_list?("a.b.ms.com", ["*.ms.com"])
    end

    test "does not match a host that only ends in the same letters" do
      refute ProxyHelpers.host_in_list?("forms.com", ["*.ms.com"])
      refute ProxyHelpers.host_in_list?("notexample.com", ["*.example.com"])
      refute ProxyHelpers.host_in_list?("bonsai", ["*.ai"])
    end

    test "does not match the domain itself" do
      refute ProxyHelpers.host_in_list?("ms.com", ["*.ms.com"])
    end
  end

  describe "a bare entry" do
    test "matches that host only, not the hosts below it" do
      assert ProxyHelpers.host_in_list?("ms.com", ["ms.com"])
      refute ProxyHelpers.host_in_list?("www.ms.com", ["ms.com"])
      refute ProxyHelpers.host_in_list?("forms.com", ["ms.com"])
    end

    test "with its *. twin covers the domain and every host below it" do
      list = ["ms.com", "*.ms.com"]

      assert ProxyHelpers.host_in_list?("ms.com", list)
      assert ProxyHelpers.host_in_list?("www.ms.com", list)
      assert ProxyHelpers.host_in_list?("a.b.ms.com", list)
      refute ProxyHelpers.host_in_list?("forms.com", list)
    end
  end

  describe "normalization" do
    test "compares case-insensitively on both sides" do
      assert ProxyHelpers.host_in_list?("API.MS.COM", ["*.ms.com"])
      assert ProxyHelpers.host_in_list?("api.ms.com", ["*.MS.COM"])
      assert ProxyHelpers.host_in_list?("Api.Example.Com", ["api.example.com"])
    end

    test "ignores a trailing dot on either side" do
      assert ProxyHelpers.host_in_list?("api.ms.com.", ["api.ms.com"])
      assert ProxyHelpers.host_in_list?("api.ms.com", ["*.ms.com."])
    end

    test "a port on the host does not stop an entry without one from matching" do
      assert ProxyHelpers.host_in_list?("api.ms.com:443", ["*.ms.com"])
      assert ProxyHelpers.host_in_list?("ms.com:8443", ["ms.com"])
    end

    test "an entry with a port matches only a host carrying that port" do
      assert ProxyHelpers.host_in_list?("localhost:9999", ["localhost:9999"])
      refute ProxyHelpers.host_in_list?("localhost:10000", ["localhost:9999"])
      refute ProxyHelpers.host_in_list?("localhost", ["localhost:9999"])
    end

    test "keeps an IPv6 literal whole when dropping its port" do
      assert ProxyHelpers.host_in_list?("[::1]:8443", ["::1"])
      assert ProxyHelpers.host_in_list?("[::1]", ["[::1]"])
      refute ProxyHelpers.host_in_list?("[::1]:8443", ["1"])
    end
  end

  describe "entries that match nothing" do
    test "a glob, a regex or any-host entry (the pattern and any tiers), logged" do
      # The test config logs nothing; raise the level for this test.
      previous_level = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        capture_log(fn ->
          refute ProxyHelpers.host_in_list?("api-1.ms.com", ["api-*.ms.com"])
          refute ProxyHelpers.host_in_list?("a.ms.com", ["**.ms.com"])
          refute ProxyHelpers.host_in_list?("a.ms.com", ["^a\\.ms\\.com$"])
          refute ProxyHelpers.host_in_list?("a.ms.com", ["*"])
        end)

      assert log =~ "api-*.ms.com"
      assert log =~ "matches nothing"
    end

    test "empty and non-binary entries, and an empty host" do
      capture_log(fn ->
        refute ProxyHelpers.host_in_list?("ms.com", [""])
        refute ProxyHelpers.host_in_list?("ms.com", ["*."])
        refute ProxyHelpers.host_in_list?("ms.com", [nil, 42])
      end)

      refute ProxyHelpers.host_in_list?("", ["ms.com"])
      refute ProxyHelpers.host_in_list?(nil, ["ms.com"])
      refute ProxyHelpers.host_in_list?("ms.com", nil)
    end
  end

  describe "BodyStorage large-payload domains use the same matcher" do
    test "a *. entry does not match a host ending in the same letters" do
      tenant = %{save_large_payload_to_file_domains: ["*.ms.com"]}

      assert BodyStorage.should_store_to_file?("https://api.ms.com/x", tenant)
      refute BodyStorage.should_store_to_file?("https://forms.com/x", tenant)
      refute BodyStorage.should_store_to_file?("https://ms.com/x", tenant)
    end

    test "a bare entry is that host only" do
      tenant = %{save_large_payload_to_file_domains: ["ms.com"]}

      assert BodyStorage.should_store_to_file?("https://MS.com/x", tenant)
      refute BodyStorage.should_store_to_file?("https://www.ms.com/x", tenant)
      refute BodyStorage.should_store_to_file?("https://forms.com/x", tenant)
    end
  end
end
