defmodule AlterneraWeb.Tests.SimulationOutcomeTest do
  @moduledoc "How a run's requests went, in words, beside how it ended (`Tests.SimulationParts.outcome/2`)."
  use ExUnit.Case, async: true

  alias AlterneraWeb.Tests.SimulationParts

  test "says all, some or none, and tells what was never sent apart" do
    words = fn status, totals ->
      case SimulationParts.outcome(status, totals) do
        {words, _colour} -> words
        nil -> nil
      end
    end

    assert words.(:finished, %{"sent" => 42, "failed" => 42}) == "All failed"
    assert words.(:finished, %{"sent" => 42, "failed" => 3}) == "3 failed"
    assert words.(:finished, %{"sent" => 42, "failed" => 0}) == "None failed"

    assert words.(:finished, %{"sent" => 10, "failed" => 10, "failed_unsent" => 10}) ==
             "10 could not be sent"

    # Too early to say, and nothing to say.
    assert words.(:running, %{"sent" => 5, "failed" => 0}) == nil
    assert words.(:stopped, %{"sent" => 0}) == nil
  end
end
