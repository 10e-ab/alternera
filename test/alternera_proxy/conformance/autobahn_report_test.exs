defmodule AlterneraProxy.Conformance.AutobahnReportTest do
  @moduledoc """
  `AutobahnReport` — the pure `index.json` parser.

  The interesting behaviour is the status mapping (a case is scored twice,
  and `UNIMPLEMENTED` is a skip rather than a failure), agent selection
  (the key is the peer's `Server:` header and is not worth hard-coding),
  and spec-order sorting of dotted case ids.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.AutobahnReport

  setup do
    {:ok, cases} =
      "test/fixtures/conformance/autobahn_index_sample.json"
      |> File.read!()
      |> AutobahnReport.parse()

    %{cases: cases, by_id: Map.new(cases, &{&1.id, &1})}
  end

  test "reads the sole agent without being told which", %{cases: cases} do
    assert length(cases) == 10
  end

  test "cases are sorted in spec order, numerically per segment", %{cases: cases} do
    assert Enum.map(cases, & &1.id) == [
             "1.1.1",
             "2.1",
             "2.2",
             "2.10",
             "6.4.1",
             "7.1.1",
             "7.3.1",
             "9.9.6",
             "10.1.1",
             "12.1.1"
           ]
  end

  test "sections are the id minus its last dotted segment", %{by_id: by_id} do
    assert by_id["1.1.1"].section == "1.1"
    assert by_id["2.10"].section == "2"
    assert by_id["12.1.1"].section == "12.1"
  end

  test "OK, NON-STRICT and INFORMATIONAL all pass", %{by_id: by_id} do
    assert by_id["1.1.1"].status == :pass
    assert by_id["2.10"].status == :pass
    assert by_id["2.2"].status == :pass
  end

  test "a failed behavior fails the case", %{by_id: by_id} do
    assert by_id["6.4.1"].status == :fail
  end

  test "a passing behavior with a bad close behavior still fails", %{by_id: by_id} do
    assert by_id["7.1.1"].status == :fail
    assert by_id["7.3.1"].status == :fail
  end

  test "UNIMPLEMENTED is a skip, not a failure", %{by_id: by_id} do
    assert by_id["12.1.1"].status == :skip
  end

  test "clean cases carry no detail, everything else keeps both scores", %{by_id: by_id} do
    assert by_id["1.1.1"].detail == nil
    assert by_id["7.3.1"].detail == "behavior OK | close WRONG CODE | remote code 1006"
    assert by_id["7.1.1"].detail == "behavior OK | close UNCLEAN | remote code none"
    assert by_id["2.10"].detail =~ "behavior NON-STRICT"
  end

  test "duration is milliseconds as reported", %{by_id: by_id} do
    assert by_id["9.9.6"].duration_ms == 8123
    assert by_id["12.1.1"].duration_ms == 0
  end

  test "titles fall back to Autobahn's group names", %{by_id: by_id} do
    assert by_id["1.1.1"].title == "Framing"
    assert by_id["6.4.1"].title == "UTF-8 Handling"
    assert by_id["7.1.1"].title == "Close Handling"
    assert by_id["12.1.1"].title == "Compression (different payloads)"
  end

  test "describe/1 supplies the prose title from the per-case report file" do
    describe = fn
      "unknownserver_case_1_1_1.json" -> "Send text message with payload 0"
      _ -> nil
    end

    {:ok, cases} =
      "test/fixtures/conformance/autobahn_index_sample.json"
      |> File.read!()
      |> AutobahnReport.parse(describe: describe)

    by_id = Map.new(cases, &{&1.id, &1})
    assert by_id["1.1.1"].title == "Send text message with payload 0"
    assert by_id["2.1"].title == "Pings/Pongs"
  end

  test "a raising describe/1 does not take the run down with it" do
    {:ok, cases} =
      "test/fixtures/conformance/autobahn_index_sample.json"
      |> File.read!()
      |> AutobahnReport.parse(describe: fn _ -> raise "no such file" end)

    assert Enum.find(cases, &(&1.id == "1.1.1")).title == "Framing"
  end

  test "summary counts by status", %{cases: cases} do
    assert AutobahnReport.summary(cases) == %{total: 10, passed: 6, failed: 3, skipped: 1}
  end

  describe "observations" do
    test "tally both scores and flag whether compression was negotiated", %{cases: cases} do
      observations = AutobahnReport.observations(cases)

      assert observations["behaviors"]["OK"] == 6
      assert observations["behaviors"]["UNIMPLEMENTED"] == 1
      assert observations["close_behaviors"]["WRONG CODE"] == 1
      assert observations["compression_cases"] == 1
      assert observations["skipped_sections"] == ["12.1"]
    end

    test "a suite whose compression cases are all skipped reports compression as not negotiated",
         %{cases: cases} do
      assert AutobahnReport.observations(cases)["compression_negotiated"] == false
    end

    test "a run with no compression cases at all reports nil, not false" do
      {:ok, cases} =
        AutobahnReport.parse(~s({"a": {"1.1.1": {"behavior": "OK", "behaviorClose": "OK"}}}))

      assert AutobahnReport.observations(cases)["compression_negotiated"] == nil
    end

    test "one non-skipped compression case is enough to call it negotiated" do
      {:ok, cases} =
        AutobahnReport.parse(~s({"a": {"12.1.1": {"behavior": "OK", "behaviorClose": "OK"}}}))

      assert AutobahnReport.observations(cases)["compression_negotiated"]
    end
  end

  describe "agent selection" do
    setup do
      %{json: File.read!("test/fixtures/conformance/autobahn_index_multi_agent.json")}
    end

    test "a multi-agent report needs to be told which agent", %{json: json} do
      assert {:error, message} = AutobahnReport.parse(json)
      assert message =~ "several agents"
      assert message =~ "AutobahnPython/0.10.9"
    end

    test "an explicit agent picks one out", %{json: json} do
      assert {:ok, [case_result]} = AutobahnReport.parse(json, agent: "AutobahnPython/0.10.9")
      assert case_result.status == :pass
    end

    test "an unknown agent lists what is there", %{json: json} do
      assert {:error, message} = AutobahnReport.parse(json, agent: "Nope")
      assert message =~ "has no agent"
      assert message =~ "SomeOtherTestee/1.0"
    end

    test "agents/1 lists the keys", %{json: json} do
      assert json |> Jason.decode!() |> AutobahnReport.agents() |> Enum.sort() ==
               ["AutobahnPython/0.10.9", "SomeOtherTestee/1.0"]
    end
  end

  describe "malformed input" do
    test "an empty report is an error, not zero cases" do
      assert {:error, message} = AutobahnReport.parse("{}")
      assert message =~ "no agents"
    end

    test "invalid JSON is reported as such" do
      assert {:error, message} = AutobahnReport.parse("not json")
      assert message =~ "not valid JSON"
    end

    test "a non-object document is refused" do
      assert {:error, message} = AutobahnReport.parse("[1, 2]")
      assert message =~ "not an object"
    end

    test "a malformed case entry becomes a failing row rather than a crash" do
      assert {:ok, [case_result]} = AutobahnReport.parse(~s({"agent": {"1.1.1": "broken"}}))
      assert case_result.status == :fail
      assert case_result.detail =~ "malformed report entry"
    end
  end
end
