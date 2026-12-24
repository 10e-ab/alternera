defmodule Alternera.Testing.PipelineTestVerdictTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.PipelineTestVerdict

  test "no tests come to nothing" do
    assert PipelineTestVerdict.of([]) == :none
  end

  test "every test passed" do
    assert PipelineTestVerdict.of([:passed, :passed]) == :passes
  end

  test "one failure fails them all, whatever kind of failure" do
    for outcome <- [:failed, :stopped_matching, :answered_by_another, :error] do
      assert PipelineTestVerdict.failing?(outcome)
      assert PipelineTestVerdict.of([:passed, outcome, nil]) == :fails
    end
  end

  test "a test that never ran, or ran disabled, leaves them not run" do
    refute PipelineTestVerdict.failing?(nil)
    refute PipelineTestVerdict.failing?(:disabled)
    assert PipelineTestVerdict.of([nil]) == :not_run
    assert PipelineTestVerdict.of([:passed, nil]) == :not_run
    assert PipelineTestVerdict.of([:passed, :disabled]) == :not_run
  end
end
