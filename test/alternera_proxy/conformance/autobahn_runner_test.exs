defmodule AlterneraProxy.Conformance.AutobahnRunnerTest do
  @moduledoc """
  The parts of the Autobahn runner that can be pinned without docker and a
  live proxy: the wstest spec files, the docker argument vector, and the
  selection recorded for the run-to-run diff.

  These are worth a test because they are the interface to somebody else's
  Python 2 program — a wrong key is not a compile error, it is a silent
  full-suite run when a subset was asked for, or a report written
  somewhere the runner never looks.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.AutobahnRunner

  @opts [role: :server, reverse_http_port: 8080]

  describe "suite ids" do
    test "each role is its own suite" do
      assert AutobahnRunner.suite_id(:server) == "autobahn-server"
      assert AutobahnRunner.suite_id(:client) == "autobahn-client"
    end

    test "both roles are registered in the suite registry" do
      ids = AlterneraProxy.Conformance.suite_ids()
      assert AutobahnRunner.suite_id(:server) in ids
      assert AutobahnRunner.suite_id(:client) in ids
    end
  end

  describe "fuzzingclient spec (server role)" do
    test "names the server in the spec rather than relying on -w" do
      spec = AutobahnRunner.fuzzingclient_spec(@opts)

      assert spec["servers"] == [
               %{"agent" => "AlterneraProxy", "url" => "ws://host.docker.internal:8080"}
             ]
    end

    test "writes into the mounted reports volume" do
      assert AutobahnRunner.fuzzingclient_spec(@opts)["outdir"] == "/reports"
    end

    test "an empty selection means the whole suite" do
      spec = AutobahnRunner.fuzzingclient_spec(@opts)
      assert spec["cases"] == ["*"]
      assert spec["exclude-cases"] == []
      assert spec["exclude-agent-cases"] == %{}
    end

    test "case patterns pass through verbatim" do
      spec =
        AutobahnRunner.fuzzingclient_spec(
          @opts ++ [cases: ["1.*", "6.*"], exclude_cases: ["9.*"]]
        )

      assert spec["cases"] == ["1.*", "6.*"]
      assert spec["exclude-cases"] == ["9.*"]
    end
  end

  describe "fuzzingserver spec (client role)" do
    test "listens on the port the proxy will dial and reports under clients/" do
      spec = AutobahnRunner.fuzzingserver_spec([role: :client, reverse_http_port: 8080], 9001)

      assert spec["url"] == "ws://127.0.0.1:9001"
      assert spec["outdir"] == "/reports/clients"
    end

    test "honours the selection like the client spec does" do
      spec =
        AutobahnRunner.fuzzingserver_spec(
          [role: :client, reverse_http_port: 8080, cases: ["7.*"]],
          9002
        )

      assert spec["cases"] == ["7.*"]
      assert spec["url"] == "ws://127.0.0.1:9002"
    end
  end

  describe "docker arguments" do
    setup do
      %{paths: %{config: "/tmp/work/config", reports: "/tmp/work/reports"}}
    end

    test "mounts config and reports and names the container", %{paths: paths} do
      args = AutobahnRunner.docker_run_args("alternera-autobahn-x", "image:tag", paths)

      assert ["run", "--rm", "--name", "alternera-autobahn-x" | rest] = args
      assert "/tmp/work/config:/config" in rest
      assert "/tmp/work/reports:/reports" in rest
      assert List.last(args) == "image:tag"
    end

    test "unbuffers wstest's stdout so a long case family does not look wedged",
         %{paths: paths} do
      args = AutobahnRunner.docker_run_args("c", "image:tag", paths)

      assert "PYTHONUNBUFFERED=1" in args
    end

    test "the image is the last argument so the wstest command can be appended", %{paths: paths} do
      args =
        AutobahnRunner.docker_run_args("c", "image:tag", paths) ++
          ["wstest", "--mode", "fuzzingclient"]

      assert Enum.slice(args, -4..-1) == ["image:tag", "wstest", "--mode", "fuzzingclient"]
    end

    test "adds the host-gateway alias only on Linux, where it is needed", %{paths: paths} do
      args = AutobahnRunner.docker_run_args("c", "image:tag", paths)
      gateway = "--add-host=host.docker.internal:host-gateway"

      case :os.type() do
        {:unix, :linux} -> assert gateway in args
        _ -> refute gateway in args
      end
    end
  end

  describe "client-role slicing" do
    test "a full run is sliced by Autobahn's case families" do
      slices = AutobahnRunner.slices(role: :client)

      assert "1.*" in slices
      assert "6.*" in slices
      assert "13.*" in slices
      # Families that do not exist today are still asked for, so a future
      # 8.* or 11.* is not silently skipped.
      assert "8.*" in slices
    end

    test "an explicit '*' is expanded rather than run as one giant slice" do
      assert AutobahnRunner.slices(cases: ["*"]) == AutobahnRunner.slices([])
      assert length(AutobahnRunner.slices(cases: ["*"])) > 1
    end

    test "an explicit selection is sliced by the operator's own patterns" do
      assert AutobahnRunner.slices(cases: ["6.*", "9.1.1"]) == ["6.*", "9.1.1"]
    end

    test "each slice writes to its own report directory so servers do not overwrite" do
      one = AutobahnRunner.fuzzingserver_spec([], 9001, ["1.*"], "/reports/slice-1/clients")
      two = AutobahnRunner.fuzzingserver_spec([], 9001, ["2.*"], "/reports/slice-2/clients")

      assert one["cases"] == ["1.*"]
      assert two["cases"] == ["2.*"]
      assert one["outdir"] != two["outdir"]
    end

    test "a slice spec still honours a global exclusion" do
      spec =
        AutobahnRunner.fuzzingserver_spec(
          [exclude_cases: ["9.7.*"]],
          9001,
          ["9.*"],
          "/reports/slice-1/clients"
        )

      assert spec["cases"] == ["9.*"]
      assert spec["exclude-cases"] == ["9.7.*"]
    end
  end

  describe "selection recorded for the diff" do
    test "a full run records empty lists on both sides" do
      assert AutobahnRunner.selection(@opts) == %{"cases" => [], "exclude" => []}
    end

    test "patterns are sorted so an equal selection compares equal" do
      one = AutobahnRunner.selection(cases: ["6.*", "1.*"], exclude_cases: ["9.*"])
      other = AutobahnRunner.selection(cases: ["1.*", "6.*"], exclude_cases: ["9.*"])

      assert one == other
      assert one == %{"cases" => ["1.*", "6.*"], "exclude" => ["9.*"]}
    end
  end

  describe "case descriptions" do
    test "HTML fragments are flattened into a single line" do
      assert AutobahnRunner.clean_description(
               "Send a text message with <b>payload</b>\n  of length 125"
             ) == "Send a text message with payload of length 125"
    end

    test "long descriptions are truncated rather than filling the table" do
      assert AutobahnRunner.clean_description(String.duplicate("x", 500)) |> String.length() ==
               200
    end
  end

  describe "progress hint on a run that produced no report" do
    test "reports how far wstest got and quotes its last line" do
      output = """
      Running test case 1/517 as user agent AutobahnPython/0.10.9
      Running test case 2/517 as user agent AutobahnPython/0.10.9
      Connection to ws://host.docker.internal:8080 failed (User timeout caused connection failure.)
      """

      hint = AutobahnRunner.progress_hint(output)

      assert hint =~ "after 2 case(s)"
      assert hint =~ "User timeout caused connection failure"
    end

    test "an empty output yields no hint rather than a misleading one" do
      assert AutobahnRunner.progress_hint("") == ""
    end
  end

  describe "output line splitting" do
    test "keeps a partial trailing line buffered" do
      assert AutobahnRunner.split_lines("one\ntwo\nthr") == {["one", "two"], "thr"}
    end

    test "a chunk with no newline is all buffer" do
      assert AutobahnRunner.split_lines("partial") == {[], "partial"}
    end
  end
end
