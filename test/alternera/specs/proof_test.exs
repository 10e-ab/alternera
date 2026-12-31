defmodule Alternera.Specs.ProofTest do
  use ExUnit.Case, async: true

  alias Alternera.Specs.Proof

  defp linked(outcome, enabled \\ true), do: %{enabled: enabled, outcome: outcome}

  test "no linked test" do
    assert Proof.state(nil, []) == :no_test
  end

  test "proven when every linked test last passed" do
    assert Proof.state(nil, [linked(:passed), linked(:passed)]) == :proven
  end

  test "failing when a linked test last failed" do
    assert Proof.state(nil, [linked(:passed), linked(:failed)]) == :failing
    assert Proof.state(nil, [linked(:error), linked(:failed)]) == :failing
  end

  test "cannot run when none failed and one could not run" do
    assert Proof.state(nil, [linked(:passed), linked(:error)]) == :cannot_run
    assert Proof.state(nil, [linked(nil), linked(:error)]) == :cannot_run
    assert Proof.state(nil, [linked(:passed), linked(:error, false)]) == :proven
  end

  test "not run when none failed and one has no result" do
    assert Proof.state(nil, [linked(nil)]) == :not_run
    assert Proof.state(nil, [linked(:passed), linked(nil)]) == :not_run
  end

  test "a disabled test proves nothing and fails nothing" do
    assert Proof.state(nil, [linked(:passed, false)]) == :no_test
    assert Proof.state(nil, [linked(:failed, false)]) == :no_test
    assert Proof.state(nil, [linked(:passed), linked(:failed, false)]) == :proven
  end

  test "a question wins over every other state" do
    assert Proof.state("Which price list?", [linked(:passed)]) == :question
    assert Proof.state("Which price list?", [linked(:failed)]) == :question
    assert Proof.state("Which price list?", []) == :question
  end

  test "counts name every state" do
    assert Proof.counts([:proven, :proven, :question]) ==
             %{proven: 2, failing: 0, cannot_run: 0, not_run: 0, no_test: 0, question: 1}
  end
end
