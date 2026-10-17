defmodule ReactiveProxy.Pipelines.VarRefsTest do
  @moduledoc """
  `VarRefs`: the exchange variables a pipeline's stored steps read
  (`vars.x` and `vars["x"]` in a script, `${var.x}` in a template) and
  write (a `target` or To row `to` in `vars`), anywhere in the tree.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.VarRefs

  defp script(id, source, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  test "a script's vars.x and vars[\"x\"] are reads; a template's ${var.x} too" do
    sections = %{
      "before" => [script("a", ~s|local h = vars.health\nreturn vars["request-id"] .. vars.ts|)],
      "after" => [
        %{
          "id" => "r",
          "plugin" => "respond",
          "settings" => %{"body" => "${var.order.id} ${path}", "status" => 200}
        }
      ]
    }

    assert VarRefs.reads(sections) == ["health", "order", "request-id", "ts"]
  end

  test "reads inside a Try, its catches and On error count" do
    sections = %{
      "implementation" => [
        %{
          "id" => "t",
          "type" => "try",
          "steps" => [script("in-try", "return vars.a")],
          "catches" => [%{"steps" => [script("in-catch", "return vars.b")]}]
        }
      ],
      "on_error" => [script("oe", "return vars.c")]
    }

    assert VarRefs.reads(sections) == ["a", "b", "c"]
  end

  test "a target or a To row in vars is a write; other locations are not" do
    sections = %{
      "before" => [
        script("a", "return 1", %{"target" => %{"in" => "vars", "name" => "one"}}),
        script("b", "outputs.x = 1", %{
          "targets" => [
            %{"output" => "outputs", "key" => "x", "to" => %{"in" => "vars", "name" => "two"}},
            %{"output" => "outputs", "key" => "s", "to" => %{"in" => "response_status"}}
          ]
        }),
        script("c", "return 1", %{"target" => %{"in" => "request_headers", "name" => "x-h"}})
      ]
    }

    assert VarRefs.writes(sections) == ["one", "two"]
  end

  test "nothing read, nothing written" do
    assert VarRefs.reads(%{"before" => []}) == []
    assert VarRefs.writes(nil) == []
  end
end
