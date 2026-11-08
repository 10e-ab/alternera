defmodule AlterneraProxyWeb.PipelinesLive.Editor.DraftVarHintsTest do
  @moduledoc """
  `Draft.var_hints/1`: the variables a pipeline's steps write, for the
  template suggestions and the Variable place's names; a variable only
  read is not one (save refuses it).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft

  test "the names a step writes, each once, not those only read" do
    sections = %{
      "before" => [
        %{
          "id" => "a",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return vars.tier",
            "target" => %{"in" => "vars", "name" => "total"}
          }
        }
      ],
      "after" => [
        %{
          "id" => "b",
          "plugin" => "transform",
          "settings" => %{"target" => %{"in" => "vars", "name" => "total"}}
        }
      ]
    }

    assert Draft.var_hints(sections) == [{"total", nil}]
  end

  test "no steps, no names" do
    assert Draft.var_hints(%{}) == []
  end
end
