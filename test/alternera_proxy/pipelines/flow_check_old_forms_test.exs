defmodule AlterneraProxy.Pipelines.FlowCheckOldFormsTest do
  @moduledoc """
  The node forms before step 10b (a `cache`, `throttle` or
  `circuit_breaker` type, For each and the pivots as plugins) are refused
  with a message naming the new form, by the save check and by the text
  an import or an agent sends: none is read as a plain step.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Pipelines.FlowCheck

  defp refusals(nodes) do
    assert {:error, errors} = FlowCheck.check_with_warnings(%{"implementation" => nodes}, %{})
    Enum.map(errors, &elem(&1, 1))
  end

  test "an old container type is an unknown node type" do
    for {type, settings} <- [
          {"cache", %{"ttl" => 60}},
          {"throttle", %{"name" => "erp", "calls" => 1, "per_ms" => 10}},
          {"circuit_breaker", %{"name" => "erp"}}
        ] do
      node = Map.merge(settings, %{"id" => "c", "type" => type, "steps" => []})
      assert [message] = refusals([node])
      assert message =~ ~s(unknown node type "#{type}")
      assert message =~ "around"
    end
  end

  test "For each and the pivots as plugins name their typed form" do
    loop = %{
      "id" => "f",
      "plugin" => "for_each",
      "settings" => %{"each" => %{"in" => "request_body", "path" => "items"}}
    }

    assert Enum.any?(refusals([loop]), &(&1 =~ ~s(write it as {"type": "for_each")))

    for pivot <- ["upstream", "continue"] do
      messages = refusals([%{"id" => "p", "plugin" => pivot, "settings" => %{}}])
      assert Enum.any?(messages, &(&1 =~ ~s(write it as {"type": "#{pivot}")))
    end
  end

  test "an old cache in pipeline text is refused at its line" do
    text = """
    implementation:
      - id: c
        type: cache
        ttl: 60
        steps:
          - id: u
            plugin: upstream
    """

    assert {:error, [%{line: 2, message: message} | _]} = PipelineText.parse(text, %{})
    assert message =~ ~s(unknown type "cache")
  end
end
