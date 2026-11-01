defmodule AlterneraProxy.Pipelines.StepEditingTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.StepEditing
  alias AlterneraProxy.Plugins

  test "a plugin says what it starts with on a side" do
    assert %{"language" => "lua", "mode" => "full_body", "source" => "return req.body\n"} =
             StepEditing.initial_settings("script", :request)

    assert %{"source" => "return res.body\n"} = StepEditing.initial_settings("script", :response)
  end

  test "a starter's settings hold its source and its mode" do
    assert {:ok, %{settings: %{"source" => source, "mode" => "full_body"}, source: source}} =
             StepEditing.starter("script", ~s({"a": 1}), :request, :full_body)

    assert source =~ "json.decode"
    assert StepEditing.starter("script", "", :request, :full_body) == :error
  end

  test "a plugin exporting nothing says nothing" do
    assert StepEditing.initial_settings("transform", :request) == %{}
    refute StepEditing.starter?("transform")
    assert StepEditing.starter("transform", "{}", :request, :full_body) == :error
    refute StepEditing.chooses_streaming?("transform")
    refute StepEditing.configuration_toggle?(Plugins.Transform)
  end

  test "a plugin that is not installed says nothing" do
    assert StepEditing.initial_settings("not-a-plugin", :request) == %{}
    refute StepEditing.starter?("not-a-plugin")
    refute StepEditing.chooses_streaming?("not-a-plugin")
  end

  test "Script has a starter, draws a toggle and chooses whether to stream" do
    assert StepEditing.starter?("script")
    assert StepEditing.chooses_streaming?("script")
    assert StepEditing.configuration_toggle?(Plugins.Script)
  end
end
