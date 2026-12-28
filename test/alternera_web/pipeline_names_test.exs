defmodule AlterneraWeb.PipelineNamesTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.PipelineNames

  test "the application they share is left out, and only then" do
    assert PipelineNames.short(["shop · a", "shop · b · c"]) == ["a", "b · c"]
    assert PipelineNames.short(["shop · a", "erp · b"]) == ["shop · a", "erp · b"]
    assert PipelineNames.short(["a", "a"]) == ["a", "a"]
    assert PipelineNames.short(["shop · a"]) == ["shop · a"]
    assert PipelineNames.beside("shop · a", "shop · b") == "a"
  end
end
