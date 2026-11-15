defmodule AlterneraProxy.YamlValuesTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.YamlText
  alias AlterneraProxy.YamlValues

  # `aN` holds ten aliases of `aN-1`, down to ten `x`: 10^(depth + 1) values.
  defp laughs(depth) do
    block = fn name, item -> "#{name}: &#{name}\n" <> String.duplicate("  - #{item}\n", 10) end
    block.("a0", "x") <> Enum.map_join(1..depth, "", &block.("a#{&1}", "*a#{&1 - 1}"))
  end

  test "parse/1 refuses aliases that expand past the limit, naming the line" do
    assert {:error,
            %YamlElixir.ParsingError{type: :too_many_values, line: line, message: message}} =
             YamlValues.parse(laughs(10))

    assert line > 1
    assert message =~ "more than 1000000 values"
  end

  test "parse/1 reads a text with a few aliases, and passes a parse error through" do
    assert {:ok, %{"a2" => [[_ | _] | _]}} = YamlValues.parse(laughs(2))
    assert {:error, %YamlElixir.ParsingError{type: type}} = YamlValues.parse("a: [1,\n b: }")
    refute type == :too_many_values
  end

  test "problem/1 counts aliases at their anchor's size" do
    # Four levels are about 123,000 values, five about 1,230,000.
    assert YamlValues.problem(laughs(4)) == nil
    assert {_line, "holds more than 1000000 values" <> _} = YamlValues.problem(laughs(5))
    assert YamlValues.problem("a: [1,\n b: }") == nil
  end

  test "caught/2 refuses, rather than passes, a failure of the check itself" do
    assert {1, "could not be checked" <> _} = YamlValues.caught(:error, :badarg)
  end

  test "YamlText.read/2 says why the text is refused" do
    assert {:error, [%{message: message}]} =
             YamlText.read(laughs(10), noun: "pipeline", example: "name: …")

    assert message =~ "The pipeline holds more than 1000000 values"
  end
end
