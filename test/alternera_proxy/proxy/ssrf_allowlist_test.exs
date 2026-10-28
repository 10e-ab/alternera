defmodule AlterneraProxy.Proxy.SsrfAllowlistTest do
  # async: false — the saved snapshot is a VM-global persistent term and the
  # configured list is application env.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.SsrfAllowlist
  alias AlterneraProxy.Proxy.SsrfProtection

  setup do
    previous = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["localhost"])

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, previous)
      SsrfAllowlist.clear_saved()
    end)

    :ok
  end

  describe "effective/0" do
    test "is the configured list when nothing is saved" do
      assert SsrfAllowlist.effective() == ["localhost"]
    end

    test "adds the saved list while the multi_user gate is on" do
      Licensing.put_test_override(:features, %{multi_user: true})
      :ok = SsrfAllowlist.put_saved(["mule.local"])

      assert SsrfAllowlist.effective() == ["localhost", "mule.local"]
      assert SsrfProtection.allowlist() == ["localhost", "mule.local"]
    end

    test "ignores the saved list without the gate, and keeps it" do
      Licensing.put_test_override(:features, %{multi_user: false})
      :ok = SsrfAllowlist.put_saved(["mule.local"])

      assert SsrfAllowlist.effective() == ["localhost"]
      assert SsrfAllowlist.saved() == ["mule.local"]
    end

    test "a saved host passes the guard on the forward door" do
      Licensing.put_test_override(:features, %{multi_user: true})
      :ok = SsrfAllowlist.put_saved(["127.0.0.2"])

      assert {:ok, [~c"127.0.0.2"]} =
               SsrfProtection.resolve_connection("127.0.0.2", 80,
                 allowlist: SsrfProtection.allowlist()
               )
    end
  end

  describe "matching" do
    test "ignores case, on both doors" do
      assert {:ok, [~c"LocalHost"]} =
               SsrfProtection.resolve_connection("LocalHost", 80,
                 allowlist: SsrfProtection.allowlist()
               )

      assert :ok =
               SsrfProtection.check_reverse_upstream_literal("127.0.0.1",
                 allowlist: ["127.0.0.1"]
               )

      # Not allowed, so it is looked up; the resolver stands in for DNS.
      assert {:error, :dns_resolution_failed} =
               SsrfProtection.resolve_connection("Elsewhere", 80,
                 allowlist: ["localhost"],
                 resolver: fn _name, _family -> {:error, :nxdomain} end
               )
    end
  end

  describe "normalize/1" do
    test "trims, lowercases, drops blanks and duplicates, keeps the order" do
      assert {:ok, ["mule.local", "a", "10.0.0.7", "fd00::1"]} =
               SsrfAllowlist.normalize([
                 " Mule.Local ",
                 "a",
                 "",
                 "MULE.local",
                 "10.0.0.7",
                 "fd00::1"
               ])
    end

    test "splits a string on commas, whitespace and newlines" do
      assert {:ok, ["a", "http11probe", "mule.local"]} =
               SsrfAllowlist.normalize("a, http11probe\nmule.local  ")
    end

    test "names every refused entry" do
      assert {:error, errors} =
               SsrfAllowlist.normalize(["ok.example", "http://x.example", "x.example:8080"])

      assert [{"http://x.example", _}, {"x.example:8080", _}] = errors
    end
  end

  describe "validate_entry/1" do
    test "accepts names and addresses" do
      for entry <-
            ~w(localhost mule.local http11probe a my_service.internal 127.0.0.1 10.1.2.3 ::1 fd00::1),
          do: assert(SsrfAllowlist.validate_entry(entry) == :ok, entry)
    end

    test "refuses URLs, ports, paths, brackets and spaces" do
      for entry <- [
            "http://x.example",
            "x.example:8080",
            "x.example/path",
            "[::1]",
            "user@x.example",
            "a b",
            "-bad.example",
            "bad-.example"
          ],
          do: assert({:error, _} = SsrfAllowlist.validate_entry(entry), entry)
    end

    test "refuses link-local and metadata addresses in every form the dial reads" do
      for entry <- [
            "169.254.169.254",
            "169.254.1.1",
            "2852039166",
            "0xa9fea9fe",
            "fe80::1",
            "fd00:ec2::254",
            "::ffff:169.254.169.254"
          ] do
        assert {:error, message} = SsrfAllowlist.validate_entry(entry), entry
        assert message =~ "never allowed"
      end
    end
  end

  describe "never_allowed?/1" do
    test "is true for a link-local or metadata literal in any form the dial reads" do
      for host <- ~w(169.254.169.254 169.254.1.1 2852039166 0xa9fea9fe fe80::1 fd00:ec2::254),
          do: assert(SsrfAllowlist.never_allowed?(host), host)
    end

    test "is false for a loopback or private address and for any name" do
      for host <- ~w(127.0.0.1 10.0.0.4 192.168.1.1 ::1 localhost metadata.google.internal),
          do: refute(SsrfAllowlist.never_allowed?(host), host)
    end
  end
end
