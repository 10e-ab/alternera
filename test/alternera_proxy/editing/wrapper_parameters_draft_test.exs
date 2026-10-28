defmodule AlterneraProxy.Editing.WrapperParametersDraftTest do
  @moduledoc """
  A wrapper's inner parameters (spec 059 part 2, Q10) in an editing
  session: they are declared parameters of kind `wrapper`, held under
  `"parameters"` with the call ones and replaced whole by
  `set_parameters`. The document has no `"expects"` and there is no
  `set_expects` operation.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Diff
  alias AlterneraProxy.Editing.Document

  @health [
    %{
      "name" => "health",
      "required" => true,
      "type" => "json",
      "kind" => "inner",
      "description" => ""
    }
  ]

  test "a new document has no expects" do
    refute Map.has_key?(Document.new(), "expects")
    refute Map.has_key?(Document.to_stored(Document.new(%{"name" => "w"})), :expects)
  end

  test "a stored pipeline's inner parameters are in its parameters" do
    doc = Document.from_stored(%{name: "w", parameters: @health})
    assert doc["parameters"] == @health
  end

  test "set_parameters replaces them whole, both kinds; set_expects is gone" do
    doc = Document.new(%{"name" => "w"})
    {:ok, doc, _op} = Document.apply(doc, %{"type" => "set_parameters", "parameters" => @health})

    assert doc["parameters"] == @health
    assert Document.to_stored(doc).parameters == @health

    assert {:error, {:invalid, message}} =
             Document.apply(doc, %{"type" => "set_expects", "expects" => @health})

    assert message =~ "set_expects"
  end

  test "the diff sends set_parameters for a changed inner parameter, never set_expects" do
    doc = Document.new(%{"name" => "w"})
    %{ops: ops} = Diff.diff(doc, Map.put(doc, "parameters", @health))

    assert [%{"type" => "set_parameters", "parameters" => @health}] = ops
  end
end
