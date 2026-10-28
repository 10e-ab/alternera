defmodule AlterneraProxy.ExportImport.FormatV4Test do
  @moduledoc """
  Format version 4: a bare entry in the tenant host lists matches only
  that host, so a version 3 document's lists get the `*.` twin beside each
  bare entry (`Format.migrate/2` 3 → 4), the rule the database migration
  `20261009140000_twin_bare_host_entries.exs` applies to stored lists. The
  TLS skip list is left alone.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.ExportImport.Format

  defp v3_settings do
    %{
      "format_version" => 3,
      "resource_type" => "tenant_settings",
      "recording" => %{
        "recording_mode" => "record_all",
        "ignored_hosts" => [
          "ms.com",
          "*.old.com",
          "API.MS.COM.",
          "localhost",
          "localhost:9999",
          "10.0.0.1"
        ],
        "recorded_hosts" => ["a.b"],
        "save_large_payload_to_file_domains" => ["x.y", "*.x.y"]
      },
      "ssl" => %{"ssl_skip_verification_hostnames" => ["skip.example.com", "*.example.org"]}
    }
  end

  # Version 5 (the flow) came after; 4's migration still runs on the way.
  test "the current version is past 4" do
    assert Format.current_version() > 4
  end

  test "3 → 4 twins bare entries in the three lists of the importer's document" do
    parsed = %{format_version: 3, settings: v3_settings(), pipelines: [], tests: []}

    assert {:ok, %{settings: settings}} = Format.migrate(parsed, 3)

    assert settings["recording"]["ignored_hosts"] ==
             [
               "ms.com",
               "*.ms.com",
               "*.old.com",
               "api.ms.com",
               "*.api.ms.com",
               "localhost",
               "*.localhost",
               "localhost:9999",
               "10.0.0.1"
             ]

    assert settings["recording"]["recorded_hosts"] == ["a.b", "*.a.b"]
    assert settings["recording"]["save_large_payload_to_file_domains"] == ["x.y", "*.x.y"]
    assert settings["recording"]["recording_mode"] == "record_all"
  end

  test "the TLS skip list is left alone" do
    parsed = %{format_version: 3, settings: v3_settings(), pipelines: [], tests: []}

    assert {:ok, %{settings: settings}} = Format.migrate(parsed, 3)

    assert settings["ssl"]["ssl_skip_verification_hostnames"] ==
             ["skip.example.com", "*.example.org"]
  end

  test "older versions pass through 3 → 4 too" do
    parsed = %{format_version: 1, settings: v3_settings(), pipelines: [], tests: []}

    assert {:ok, %{settings: settings}} = Format.migrate(parsed, 1)
    assert settings["recording"]["recorded_hosts"] == ["a.b", "*.a.b"]
  end

  test "a version 4 document is not twinned again" do
    parsed = %{format_version: 4, settings: v3_settings(), pipelines: [], tests: []}

    assert {:ok, %{settings: settings}} = Format.migrate(parsed, 4)
    assert settings["recording"]["recorded_hosts"] == ["a.b"]
  end

  test "a document without settings or without a recording section is unchanged" do
    parsed = %{format_version: 3, settings: nil, pipelines: [], tests: []}
    assert {:ok, ^parsed} = Format.migrate(parsed, 3)

    no_recording = %{format_version: 3, settings: %{"ssl" => %{}}, pipelines: [], tests: []}
    assert {:ok, ^no_recording} = Format.migrate(no_recording, 3)
  end

  describe "twin_host_list/1" do
    test "drops empty entries and duplicates after their first place" do
      assert Format.twin_host_list(["", "  ", "MS.com", "ms.com.", "*.ms.com"]) ==
               ["ms.com", "*.ms.com"]
    end

    test "twins a single label" do
      assert Format.twin_host_list(["localhost", "intranet"]) ==
               ["localhost", "*.localhost", "intranet", "*.intranet"]
    end

    test "gives no twin to a wildcard, an IPv4 or IPv6 literal, or an entry with a port" do
      entries = ["api-*.x.com", "10.0.0.1", "10.0.0.1:8443", "[::1]", "::1", "localhost:9999"]
      assert Format.twin_host_list(entries) == entries
      assert Format.twin_host_list(["ms.com:8443"]) == ["ms.com:8443"]
    end
  end

  test "a ^ entry is kept exactly as written and gets no twin" do
    assert Format.twin_host_list(["^Api\\D+\\.example\\.com\\.$", "ms.com"]) ==
             ["^Api\\D+\\.example\\.com\\.$", "ms.com", "*.ms.com"]
  end

  test "a ^ entry with surrounding blanks is trimmed, kept and not twinned" do
    assert Format.twin_host_list(["  ^Foo\\.com$ ", "ms.com"]) ==
             ["^Foo\\.com$", "ms.com", "*.ms.com"]
  end
end
