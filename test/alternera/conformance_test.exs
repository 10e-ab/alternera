defmodule Alternera.ConformanceTest do
  @moduledoc """
  The conformance suite registry: id/section parsing shared by the runners
  and the Observatory UI, per-suite availability, and the report-file
  regex the worker uses to find a finished run's report.
  """
  use ExUnit.Case, async: true

  alias Alternera.Conformance

  describe "registry" do
    test "every suite has the keys the UI, MCP and worker read" do
      for suite <- Conformance.suites() do
        assert is_binary(suite.id)
        assert is_binary(suite.name)
        assert is_binary(suite.description)
        assert is_binary(suite.target)
        assert is_list(suite.requires)
        assert String.ends_with?(suite.script, ".exs")
      end
    end

    test "a suite's script file is named after its id, which is what the shell runner assumes" do
      for suite <- Conformance.suites() do
        assert Path.basename(suite.script) == "#{suite.id}.exs"
      end
    end

    test "every registered script actually exists in the checkout" do
      for suite <- Conformance.suites() do
        assert File.regular?(suite.script), "missing #{suite.script}"
      end
    end

    test "ids are unique and the default is one of them" do
      ids = Conformance.suite_ids()
      assert ids == Enum.uniq(ids)
      assert Conformance.default_suite_id() in ids
    end

    test "unknown suites are refused" do
      refute Conformance.valid_suite?("nope")
      assert Conformance.suite("nope") == nil
      refute Conformance.suite_available?("nope")
      assert Conformance.unavailable_reason("nope") =~ "Unknown conformance suite"
    end
  end

  describe "report file names" do
    test "match a suite's own reports" do
      regex = Conformance.report_file_regex("h2spec-reverse")
      assert Regex.match?(regex, "conformance_h2spec-reverse_20260822_143000.json")
      # The forward suite's reports must NOT be picked up as the reverse
      # baseline — the id is a prefix of nothing, but the pair is the one
      # place a sloppy pattern would collide.
      refute Regex.match?(regex, "conformance_h2spec-forward_20260822_143000.json")
      refute Regex.match?(regex, "conformance_autobahn-server_20260822_143000.json")
    end

    test "a hyphenated suite id is matched literally, not as a regex range" do
      regex = Conformance.report_file_regex("autobahn-server")
      assert Regex.match?(regex, "conformance_autobahn-server_20260822_143000.json")
      refute Regex.match?(regex, "conformance_autobahn-client_20260822_143000.json")
      refute Regex.match?(regex, "conformance_autobahn-server_20260822_143000.log")
    end
  end

  describe "case_section/1" do
    test "h2spec ids are slash-separated" do
      assert Conformance.case_section("http2/5.1/2") == "http2/5.1"
      assert Conformance.case_section("generic/1/1") == "generic/1"
    end

    test "Autobahn ids are dot-separated" do
      assert Conformance.case_section("9.1.1") == "9.1"
      assert Conformance.case_section("2.11") == "2"
    end

    test "a single-segment id has no section, and nil is tolerated" do
      assert Conformance.case_section("solo") == ""
      assert Conformance.case_section(nil) == ""
    end
  end

  describe "case_sort_key/1" do
    test "numeric segments sort as numbers, not as text" do
      assert sorted(["9.9.6", "10.1.1", "2.11", "2.2"]) == ["2.2", "2.11", "9.9.6", "10.1.1"]
    end

    test "h2spec sections with double-digit numbers sort after single-digit ones" do
      assert sorted(["http2/6.10/1", "http2/6.2/1"]) == ["http2/6.2/1", "http2/6.10/1"]
    end

    test "spec prefixes group before their numbers" do
      assert sorted(["http2/3.5/1", "generic/1/1", "hpack/2.3/1"]) ==
               ["generic/1/1", "hpack/2.3/1", "http2/3.5/1"]
    end

    test "sorting by the key leaves sections contiguous, as group_by_section assumes" do
      ids = sorted(["1.2.1", "1.1.2", "2.1", "1.1.1", "1.2.2"])
      sections = Enum.map(ids, &Conformance.case_section/1)

      # Contiguous means no section reappears after another one intervenes.
      assert Enum.dedup(sections) == Enum.uniq(sections)
    end

    test "nil sorts first rather than raising" do
      assert Conformance.case_sort_key(nil) == []
    end

    defp sorted(ids), do: Enum.sort_by(ids, &Conformance.case_sort_key/1)
  end

  describe "availability" do
    test "a suite with no external requirements is available wherever the runner tree is" do
      suite = Conformance.suite("h2spec-reverse")
      assert suite.requires == []
      assert Conformance.suite_available?(suite, File.cwd!())
      assert Conformance.unavailable_reason(suite, File.cwd!()) == nil
    end

    test "Autobahn declares its docker requirement" do
      for id <- ["autobahn-server", "autobahn-client"] do
        assert Conformance.suite(id).requires == [:docker]
      end
    end

    test "no suite is available without the runner tree" do
      empty = Path.join(System.tmp_dir!(), "no-runner-#{System.unique_integer([:positive])}")

      for suite <- Conformance.suites() do
        refute Conformance.suite_available?(suite, empty)
        assert Conformance.unavailable_reason(suite, empty) =~ "not bundled"
      end
    end

    test "an unmet requirement names the suite and the missing tool" do
      # Only meaningful where docker is absent; where it is present the
      # suite must report itself as runnable.
      suite = Conformance.suite("autobahn-server")

      if System.find_executable("docker") do
        assert Conformance.suite_available?(suite, File.cwd!())
        assert Conformance.unavailable_reason(suite, File.cwd!()) == nil
      else
        refute Conformance.suite_available?(suite, File.cwd!())
        reason = Conformance.unavailable_reason(suite, File.cwd!())
        assert reason =~ "docker"
        assert reason =~ suite.name
      end
    end

    test "availability/1 answers for every suite as the per-suite functions do" do
      empty = Path.join(System.tmp_dir!(), "no-runner-#{System.unique_integer([:positive])}")

      for root <- [File.cwd!(), empty] do
        listed = Conformance.availability(root)
        assert Enum.map(listed, & &1.id) == Enum.map(Conformance.suites(), & &1.id)

        for suite <- listed do
          assert suite.available? == Conformance.suite_available?(suite, root)
          assert suite.unavailable_reason == Conformance.unavailable_reason(suite, root)
        end
      end
    end
  end
end
