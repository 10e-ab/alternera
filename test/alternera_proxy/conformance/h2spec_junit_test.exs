defmodule AlterneraProxy.Conformance.H2specJunitTest do
  @moduledoc """
  `H2specJunit.parse/1` against a trimmed copy of a real h2spec v2.6 JUnit
  report (test/support/fixtures/conformance/h2spec_junit_sample.xml): case
  ids are section + per-suite ordinal (matching h2spec's console numbers),
  `<error>` children mark failures, `<skipped/>` marks skips, and the
  expected/actual text folds into one `detail` line.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance.H2specJunit

  @fixture Path.expand("../../support/fixtures/conformance/h2spec_junit_sample.xml", __DIR__)

  setup_all do
    %{cases: @fixture |> File.read!() |> H2specJunit.parse()}
  end

  test "ids are section/ordinal in document order", %{cases: cases} do
    assert Enum.map(cases, & &1.id) == [
             "generic/1/1",
             "generic/2/1",
             "generic/2/2",
             "generic/2/3",
             "generic/2/4",
             "generic/2/5",
             "http2/5.1.1/1",
             "http2/5.1.1/2",
             "http2/6.9.2/1",
             "http2/6.9.2/2",
             "http2/6.9.2/3",
             "hpack/2.3.3/1",
             "hpack/2.3.3/2"
           ]
  end

  test "titles and sections come from classname/package", %{cases: cases} do
    first = Enum.find(cases, &(&1.id == "http2/5.1.1/1"))
    assert first.section == "http2/5.1.1"
    assert first.title == "Sends even-numbered stream identifier"
  end

  test "error children are failures, skipped children are skips, bare cases pass",
       %{cases: cases} do
    by_id = Map.new(cases, &{&1.id, &1})

    assert by_id["generic/1/1"].status == :pass
    assert by_id["generic/2/2"].status == :fail
    assert by_id["http2/6.9.2/1"].status == :fail
    assert by_id["http2/6.9.2/2"].status == :skip
    assert by_id["http2/6.9.2/3"].status == :pass
    assert by_id["hpack/2.3.3/1"].status == :pass
  end

  test "detail folds expected lines and the actual line", %{cases: cases} do
    by_id = Map.new(cases, &{&1.id, &1})

    assert by_id["http2/5.1.1/1"].detail ==
             "expected GOAWAY Frame (Error Code: PROTOCOL_ERROR) / Connection closed | " <>
               "got DATA Frame (length:0, flags:0x01, stream_id:2)"

    assert by_id["generic/2/2"].detail ==
             "expected DATA frame | got HEADERS Frame (length:89, flags:0x04, stream_id:1)"

    assert by_id["generic/1/1"].detail == nil
  end

  test "duration is converted from seconds to whole milliseconds", %{cases: cases} do
    by_id = Map.new(cases, &{&1.id, &1})
    assert by_id["generic/2/2"].duration_ms == 3031
    assert by_id["generic/1/1"].duration_ms == 1
  end

  test "summary counts by status", %{cases: cases} do
    assert H2specJunit.summary(cases) == %{total: 13, passed: 7, failed: 5, skipped: 1}
  end

  test "an empty or unrelated document yields no cases" do
    assert H2specJunit.parse("") == []
    assert H2specJunit.parse("<testsuites></testsuites>") == []
  end
end
