defmodule AlterneraProxy.SsrfAllowlistTest do
  # async: false — the saved snapshot is a VM-global persistent term and the
  # configured list is application env.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SsrfProtection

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

    test "a saved host passes the guard on the door its entry names" do
      Licensing.put_test_override(:features, %{multi_user: true})
      :ok = SsrfAllowlist.put_saved(["127.0.0.2@forward", "127.0.0.3"])

      assert {:ok, [{127, 0, 0, 2}]} =
               SsrfProtection.resolve_connection("127.0.0.2", 80,
                 allowlist: SsrfProtection.allowlist()
               )

      # No door named: a reverse site's upstream, and nothing more.
      assert {:error, :loopback_address} =
               SsrfProtection.resolve_connection("127.0.0.3", 80,
                 allowlist: SsrfProtection.allowlist()
               )

      assert {:ok, [{127, 0, 0, 3}]} =
               SsrfProtection.resolve_reverse_upstream("127.0.0.3", 80,
                 allowlist: SsrfProtection.allowlist()
               )
    end
  end

  describe "matching" do
    test "ignores case, on both doors" do
      assert {:ok, [{127, 0, 0, 1}]} =
               SsrfProtection.resolve_connection("LocalHost", 80,
                 allowlist: ["localhost@both"],
                 resolver: fn _name, family ->
                   if family == :inet, do: {:ok, [{127, 0, 0, 1}]}, else: {:error, :nxdomain}
                 end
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
               SsrfAllowlist.normalize(["ok.example", "http://x.example", "x.example:port"])

      assert [{"http://x.example", _}, {"x.example:port", _}] = errors
    end
  end

  describe "validate_entry/1" do
    test "accepts names and addresses" do
      for entry <-
            ~w(localhost mule.local http11probe a my_service.internal 127.0.0.1 10.1.2.3 ::1 fd00::1),
          do: assert(SsrfAllowlist.validate_entry(entry) == :ok, entry)
    end

    test "accepts a port and a door" do
      for entry <-
            ~w(mule.local:8081 10.1.2.3:5432@forward localhost@both mule.local@reverse [fd00::7]:8443 [::1]:80@both),
          do: assert(SsrfAllowlist.validate_entry(entry) == :ok, entry)
    end

    test "refuses URLs, bad ports, unknown doors, paths, bare brackets and spaces" do
      for entry <- [
            "http://x.example",
            "x.example:0",
            "x.example:70000",
            "x.example:http",
            "x.example@anywhere",
            "x.example@forward@both",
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

  describe "parse_entry/1" do
    test "reads the host, the port and the doors" do
      assert {:ok, %{host: "mule.local", port: nil, doors: [:reverse]}} =
               SsrfAllowlist.parse_entry("mule.local")

      assert {:ok, %{host: "mule.local", port: 8081, doors: [:reverse]}} =
               SsrfAllowlist.parse_entry("mule.local:8081")

      assert {:ok, %{host: "10.0.0.7", port: 5432, doors: [:forward]}} =
               SsrfAllowlist.parse_entry("10.0.0.7:5432@forward")

      assert {:ok, %{host: "localhost", port: nil, doors: [:forward, :reverse]}} =
               SsrfAllowlist.parse_entry("localhost@both")

      # An IPv6 address is all colons: no port unless it is bracketed.
      assert {:ok, %{host: "fd00::7", port: nil}} = SsrfAllowlist.parse_entry("fd00::7")
      assert {:ok, %{host: "fd00::7", port: 8443}} = SsrfAllowlist.parse_entry("[fd00::7]:8443")
    end
  end

  describe "allows?/4" do
    @entries ["mule.local:8081", "db.local:5432@forward", "localhost@both"]

    test "an entry answers for its door alone" do
      assert SsrfAllowlist.allows?(@entries, "mule.local", 8081, :reverse)
      refute SsrfAllowlist.allows?(@entries, "mule.local", 8081, :forward)

      assert SsrfAllowlist.allows?(@entries, "db.local", 5432, :forward)
      refute SsrfAllowlist.allows?(@entries, "db.local", 5432, :reverse)

      assert SsrfAllowlist.allows?(@entries, "LocalHost", 9, :forward)
      assert SsrfAllowlist.allows?(@entries, "localhost", 9, :reverse)
    end

    test "an entry with a port answers for that port alone" do
      refute SsrfAllowlist.allows?(@entries, "mule.local", 4000, :reverse)
      refute SsrfAllowlist.allows?(@entries, "db.local", 4369, :forward)
      # Asked without a port (a check made at save, before the port is known).
      assert SsrfAllowlist.allows?(@entries, "mule.local", nil, :reverse)
    end

    test "a host that only begins like an entry's is not allowed" do
      refute SsrfAllowlist.allows?(@entries, "mule.local.evil.example", 8081, :reverse)
      refute SsrfAllowlist.allows?(@entries, "mule", 8081, :reverse)
    end
  end

  describe "covered_by?/2" do
    test "an entry a configured one already allows adds nothing" do
      assert SsrfAllowlist.covered_by?("mule.local:8081", ["mule.local"])
      assert SsrfAllowlist.covered_by?("mule.local@reverse", ["mule.local"])
      assert SsrfAllowlist.covered_by?("localhost@forward", ["localhost@both"])
      assert SsrfAllowlist.covered_by?("Mule.Local", ["mule.local"])
    end

    test "a wider entry, another port or another door is not covered" do
      refute SsrfAllowlist.covered_by?("mule.local", ["mule.local:8081"])
      refute SsrfAllowlist.covered_by?("mule.local:9000", ["mule.local:8081"])
      refute SsrfAllowlist.covered_by?("mule.local@both", ["mule.local"])
      refute SsrfAllowlist.covered_by?("mule.local@forward", ["mule.local"])
      refute SsrfAllowlist.covered_by?("x.example@anywhere", ["x.example"])
    end
  end

  describe "boot_notes/2" do
    test "names an entry that does not read, as an error" do
      assert [{:error, message}] =
               SsrfAllowlist.boot_notes(["localhost@bth", "127.0.0.1@both"], "the env")

      assert message =~ "the env"
      assert message =~ ~s("localhost@bth")
      assert message =~ "allows nothing"
    end

    test "lists the entries without a door in one line" do
      assert [{:info, message}] =
               SsrfAllowlist.boot_notes(
                 ["localhost", "db.local:5432", "mule.local@reverse", "a@both"],
                 "the env"
               )

      assert message =~ "localhost, db.local:5432 name no door"
      assert message =~ "host@both"
      refute message =~ "mule.local"
    end

    test "says nothing about a list whose entries all name a door" do
      assert SsrfAllowlist.boot_notes(["localhost@both", "db.local:5432@forward"], "x") == []
      assert SsrfAllowlist.boot_notes([], "x") == []
    end
  end
end
