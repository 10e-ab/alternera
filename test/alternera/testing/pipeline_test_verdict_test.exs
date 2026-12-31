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
    for outcome <- [:failed, :stopped_matching, :answered_by_another] do
      assert PipelineTestVerdict.failing?(outcome)
      assert PipelineTestVerdict.of([:passed, outcome, nil]) == :fails
    end
  end

  test "one that could not run is told apart, and a real failure wins" do
    assert PipelineTestVerdict.failing?(:error)
    assert PipelineTestVerdict.of([:passed, :error, nil]) == :cannot_run
    assert PipelineTestVerdict.of([:error, :failed]) == :fails
  end

  test "a test that never ran, or ran disabled, leaves them not run" do
    refute PipelineTestVerdict.failing?(nil)
    refute PipelineTestVerdict.failing?(:disabled)
    assert PipelineTestVerdict.of([nil]) == :not_run
    assert PipelineTestVerdict.of([:passed, nil]) == :not_run
    assert PipelineTestVerdict.of([:passed, :disabled]) == :not_run
  end
end
