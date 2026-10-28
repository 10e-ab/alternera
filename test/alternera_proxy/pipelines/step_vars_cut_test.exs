defmodule AlterneraProxy.Pipelines.StepVarsCutTest do
  @moduledoc """
  A variable may hold a body (FR-096), and the execution summary copies
  the variables after every step that wrote, so the recorded copy of a
  large value is cut: `StepVars.cut/1` keeps the first
  `StepVars.recorded_bytes/0` bytes of its text, and `shown/3` reads the
  cut value as its head and its full size. The live exchange keeps the
  whole value; only the record is cut.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.StepOutcomes
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.Plugins.Location

  @limit StepVars.recorded_bytes()

  test "a value within the limit is kept as it is" do
    vars = %{"small" => "abc", "json" => %{"a" => [1, 2]}}
    assert StepVars.cut(vars) == vars
  end

  test "the limit is the variable floor: any value every tenant may hold is recorded whole" do
    assert @limit == Location.max_var_bytes()
    floor = String.duplicate("x", @limit)
    assert StepVars.cut(%{"v" => floor}) == %{"v" => floor}
  end

  test "a long string keeps its head and its size" do
    value = String.duplicate("x", @limit + 100)

    assert %{"big" => %{"$cut" => true, "bytes" => bytes, "head" => head}} =
             StepVars.cut(%{"big" => value})

    assert bytes == @limit + 100
    assert head == String.duplicate("x", @limit)
  end

  test "a long JSON value is cut on its JSON text" do
    value = %{"items" => Enum.to_list(1..20_000)}
    json = Jason.encode!(value)

    assert %{"big" => %{"$cut" => true, "bytes" => bytes, "head" => head}} =
             StepVars.cut(%{"big" => value})

    assert bytes == byte_size(json)
    assert head == binary_part(json, 0, @limit)
  end

  test "the head never splits a character" do
    value = String.duplicate("é", @limit)
    %{"v" => %{"head" => head}} = StepVars.cut(%{"v" => value})
    assert String.valid?(head)
    assert byte_size(head) <= @limit
  end

  test "shown reads a cut value as its head, an ellipsis and its size" do
    cut = StepVars.cut(%{"big" => String.duplicate("y", @limit + 1)})
    assert %{"big" => text} = StepVars.shown(cut, nil, :unmasked)
    assert String.ends_with?(text, "… (cut, #{@limit + 1} bytes)")
    assert String.starts_with?(text, "yyy")
  end

  test "a value that only looks cut is measured like any value" do
    forged = %{"$cut" => true, "bytes" => 1, "head" => String.duplicate("f", @limit * 2)}
    assert %{"forged" => %{"$cut" => true, "head" => head}} = StepVars.cut(%{"forged" => forged})
    assert byte_size(head) == @limit

    extra = %{
      "$cut" => true,
      "bytes" => 1,
      "head" => "h",
      "body" => String.duplicate("e", @limit)
    }

    assert %{"x" => %{"$cut" => true, "bytes" => bytes}} = StepVars.cut(%{"x" => extra})
    assert bytes > @limit
  end

  test "a value an earlier record cut passes as it is" do
    %{"v" => cut} = StepVars.cut(%{"v" => String.duplicate("c", @limit * 3)})
    assert StepVars.cut(%{"v" => cut}) == %{"v" => cut}
  end

  test "the execution summary records the cut copy" do
    outcome = %{
      plugin: "transform",
      outcome: :applied,
      summary: %{},
      vars: %{"body" => String.duplicate("z", @limit * 2)}
    }

    assert %{vars: %{"body" => %{"$cut" => true}}} = StepOutcomes.summary(outcome)
  end
end
