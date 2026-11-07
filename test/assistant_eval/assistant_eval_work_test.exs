defmodule AlterneraProxy.AssistantEval.WorkTest do
  @moduledoc """
  The eval's account of how the agent worked (`AssistantEval.work/1`):
  which pipeline saves a preview or a test run checked first.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.AssistantEval

  test "a save with nothing before it is unchecked" do
    assert %{saves: 1, checked_saves: 0, tested_saves: 0} =
             AssistantEval.work([
               {"get_pipeline_text", ["pipeline_id"]},
               {"save_pipeline_text", ["pipeline_id", "text"]}
             ])
  end

  test "a preview checks the next save only, and a test run is a tested check" do
    assert %{saves: 2, checked_saves: 2, tested_saves: 1, guide_reads: 1} =
             AssistantEval.work([
               {"get_pipeline_guide", []},
               {"preview_pipeline", ["text"]},
               {"save_pipeline_text", ["text"]},
               {"check_pipeline_text", ["pipeline_id", "tests", "text"]},
               {"save_pipeline_text", ["pipeline_id", "text"]}
             ])
  end

  test "a save that carries tests checks itself; a run of the saved tests does not" do
    assert %{saves: 2, checked_saves: 1, tested_saves: 1, test_saves: 1} =
             AssistantEval.work([
               {"save_pipeline_text", ["tests", "text"]},
               {"run_pipeline_tests", ["scope"]},
               {"update_pipeline", ["pipeline_id"]},
               {"update_pipeline_test", ["id", "expectations"]}
             ])
  end
end
