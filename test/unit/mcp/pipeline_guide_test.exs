defmodule ReactiveProxy.Mcp.PipelineGuideTest do
  @moduledoc """
  The pipeline format a client reads is the description the MCP server
  sends for `create_pipeline` (the tool's, which wins over the action's).
  It is built from the code (`Mcp.PipelineGuide`), so it names every
  shipped plugin, location kind and error type and states the limits the
  code enforces, and its examples carry no `direction` (save refuses it).
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Mcp.PipelineGuide
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Runner.Error
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Location

  defp sent(name) do
    tool = ReactiveProxy.Mcp |> AshAi.Info.tools() |> Enum.find(&(&1.name == name))
    AshAi.Tools.description(tool)
  end

  test "create_pipeline sends the whole format" do
    expected = String.trim("Create a new pipeline.\n\n" <> PipelineGuide.format())
    actual = String.trim(sent(:create_pipeline))

    unless actual == expected do
      diff = String.myers_difference(actual, expected) |> Enum.reject(&(elem(&1, 0) == :eq))
      flunk("sent description differs: #{inspect(diff)}")
    end
  end

  test "names every shipped plugin, with its sections" do
    text = PipelineGuide.format()

    for plugin <- Plugins.shipped() do
      id = plugin.__plugin__().id
      assert text =~ "- #{id}:", "the guide does not describe the #{id} plugin"
    end

    # Where a plugin's steps stand is named by the sections now.
    assert text =~ ~r/- configuration:.*Stands on: Before \(and Implementation's own steps\)\./
  end

  test "every shipped plugin has notes of its own" do
    assert Enum.sort(PipelineGuide.noted_plugins()) ==
             Enum.sort(Enum.map(Plugins.shipped(), & &1.__plugin__().id))
  end

  test "names every location kind and error type, and the limits" do
    text = PipelineGuide.format()
    for kind <- Location.kinds(), do: assert(text =~ kind)
    for %{type: type} <- Error.types(), do: assert(text =~ type)
    assert text =~ "1..#{Runner.max_timeout_ms()}"
    assert text =~ "#{Location.max_var_bytes()} bytes"

    assert text =~ "at most\n#{Runner.max_call_depth()} deep" or
             text =~ "#{Runner.max_call_depth()} deep"
  end

  test "no example puts a direction in a step's settings" do
    refute PipelineGuide.format() =~ ~s("direction":)
    refute sent(:create_pipeline) =~ ~s("direction":)
  end
end
