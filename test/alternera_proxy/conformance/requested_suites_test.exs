defmodule AlterneraProxy.Conformance.RequestedSuitesTest do
  @moduledoc """
  `Conformance.requested_suites/1` — how a trigger's `suite`/`suites`
  config turns into the ordered list of suites a batch runs.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Conformance

  test "a `suites` list wins over `suite`, keeps its order and drops repeats" do
    assert Conformance.requested_suites(%{
             "suites" => ["testssl-reverse", "h2spec-reverse", "testssl-reverse"],
             "suite" => "autobahn-server"
           }) == ["testssl-reverse", "h2spec-reverse"]
  end

  test "a lone `suite` is a one-element batch" do
    assert Conformance.requested_suites(%{"suite" => "autobahn-server"}) == ["autobahn-server"]
  end

  test "naming neither gets the default suite" do
    assert Conformance.requested_suites(%{}) == [Conformance.default_suite_id()]
    assert Conformance.requested_suites(%{"suites" => []}) == [Conformance.default_suite_id()]
    assert Conformance.requested_suites(%{"suite" => nil}) == [Conformance.default_suite_id()]
  end

  test "ids are passed through unvalidated — the caller refuses unknown ones" do
    assert Conformance.requested_suites(%{"suites" => ["nope"]}) == ["nope"]
    refute Conformance.valid_suite?("nope")
  end
end
