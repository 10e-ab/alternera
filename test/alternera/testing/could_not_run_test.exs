defmodule Alternera.Testing.CouldNotRunTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.CouldNotRun

  test "a fresh detail and a stored one say the same" do
    fresh = %{reason: :no_stub_for_call, step_id: "read-stock"}
    stored = %{"reason" => "no_stub_for_call", "step_id" => "read-stock"}

    assert CouldNotRun.sentence(fresh) ==
             "Step read-stock made a call the test has no recorded answer for."

    assert CouldNotRun.sentence(stored) == CouldNotRun.sentence(fresh)
  end

  test "a crash does not repeat its message, which may quote a recorded value" do
    detail = %{"reason" => "crash", "message" => "no match of right hand side value: \"4111\""}
    assert CouldNotRun.sentence(detail) == "The run stopped on an error."
  end

  test "an unknown reason, or none, still makes a sentence" do
    assert CouldNotRun.words(%{"reason" => "other"}) == nil
    assert CouldNotRun.sentence(nil) == "The test itself could not run."
  end
end
