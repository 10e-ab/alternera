defmodule Alternera.Mcp.PipelineGuideTest do
  @moduledoc """
  The pipeline format a client reads is the description the MCP server
  sends for `create_pipeline` (the tool's, which wins over the action's).
  It is built from the code (`Mcp.PipelineGuide`), so it names every
  shipped plugin, location kind and error type and states the limits the
  code enforces, and its examples carry no `direction` (save refuses it).
  """
  use ExUnit.Case, async: true

  alias Alternera.Editing.Document
  alias Alternera.Mcp.PipelineGuide
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugin.Location

  defp sent(name) do
    tool = Alternera.Mcp |> AshAi.Info.tools() |> Enum.find(&(&1.name == name))
    AshAi.Tools.description(tool)
  end

  defp guide(args) do
    Alternera.Mcp.PipelinesTools
    |> Ash.ActionInput.for_action(:get_pipeline_guide, args)
    |> Ash.run_action(authorize?: false)
  end

  test "get_pipeline_guide returns the core, a topic, or all; create_pipeline points to it" do
    assert {:ok, core} = guide(%{})
    assert {:ok, ^core} = PipelineGuide.guide(nil)
    assert {:ok, all} = guide(%{topic: "all"})
    assert all == PipelineGuide.format()

    # The core is what a pipeline is and an index of the rest, a small
    # part of the whole.
    assert core =~ "#### The sections"
    assert byte_size(core) * 4 < byte_size(all)

    # "all" works but is named nowhere a model reads: told of it, a model
    # read the whole guide for a one-step change.
    refute core =~ "- all:"
    assert {:error, unknown} = PipelineGuide.guide("nope")
    refute unknown =~ ", all,"

    # "plugins" is the plugins' index, each plugin a topic of its own.
    for {slug, _title, text} <- PipelineGuide.topics(), slug != "plugins" do
      assert {:ok, ^text} = guide(%{topic: slug})

      unless slug == "sections",
        do: assert(core =~ "- #{slug}:", "the core does not index #{slug}")
    end

    description = sent(:create_pipeline)
    assert description =~ "get_pipeline_guide"
    # The format is not carried in every request a client sends.
    assert byte_size(description) < 1_000
    assert sent(:get_pipeline_guide) =~ "pipeline format"
  end

  test "the core's set example sets the header it names" do
    {:ok, core} = PipelineGuide.guide(nil)
    [json] = Regex.run(~r/(\{"plugin": "set".*?\}\]\}\})/s, core, capture: :all_but_first)
    step = json |> String.replace(~r/\s*\n\s*/, " ") |> Jason.decode!() |> Map.put("id", "s")

    pipeline =
      Map.merge(%{id: "p", name: "core", tenant_id: nil}, Runner.prepare(%{on_receive: [step]}))

    %{message: request} = Runner.run_request(pipeline, %{headers: %{}, url: "http://h/"})
    assert request.headers["X-Env"] == "staging"
  end

  test "a plugin's id is a topic of its own; script adds the Lua brief" do
    for plugin <- StepKinds.shipped() do
      id = StepKinds.meta(plugin).id
      assert {:ok, text} = PipelineGuide.guide(id)
      assert text =~ "- #{id}:"
      assert byte_size(text) < 20_000, "the #{id} topic is #{byte_size(text)} bytes"
    end

    assert {:ok, script} = PipelineGuide.guide("script")
    assert script =~ "Writing a Script step: a brief"
    assert {:ok, index} = PipelineGuide.guide("plugins")
    assert index =~ "- script:"
    refute index =~ "settings keys:"
  end

  test "an unknown topic is refused with the topics a model can ask for" do
    assert {:error, message} = PipelineGuide.guide("nope")
    assert message =~ "conditions"
    assert message =~ "script"
    assert message =~ "describe_pipelines with plugin set"
  end

  test "says what a private pipeline is, how to label it and what reaches it" do
    text = PipelineGuide.format()

    assert text =~ "#### Private pipelines"
    assert text =~ "must be private"
    assert text =~ "pipeline.call both reach"
    assert text =~ ".invalid host"
    assert text =~ ~s("path":)
    assert text =~ "[private]"
  end

  test "names every shipped plugin, with its sections" do
    text = PipelineGuide.format()

    for plugin <- StepKinds.shipped() do
      id = StepKinds.meta(plugin).id
      assert text =~ "- #{id}:", "the guide does not describe the #{id} plugin"
    end

    # Where a plugin's steps stand is named by the sections now.
    assert text =~ ~r/- configuration:.*Stands on: Before \(and Implementation's own steps\)\./
  end

  test "every shipped plugin has notes of its own" do
    # Notes written here, or a package's own (its guide/0, served in its topic).
    with_guide =
      for plugin <- StepKinds.shipped(),
          Code.ensure_loaded?(plugin) and function_exported?(plugin, :guide, 0),
          do: StepKinds.meta(plugin).id

    assert Enum.sort(Enum.uniq(PipelineGuide.noted_plugins() ++ with_guide)) ==
             Enum.sort(Enum.map(StepKinds.shipped(), &StepKinds.meta(&1).id))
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

  describe "editing/0" do
    test "join_editing_session sends it" do
      assert sent(:join_editing_session) =~ String.trim(PipelineGuide.editing())
    end

    test "names the six editing tools and every operation" do
      text = PipelineGuide.editing()

      for tool <-
            ~w(list_editing_sessions join_editing_session apply_editing_ops get_editing_changes
               commit_editing_session leave_editing_session) do
        assert text =~ tool, tool
      end

      for type <-
            ~w(insert_node remove_node move_node set_node set_settings add_branch remove_branch
               set_branch add_otherwise remove_otherwise add_catch remove_catch set_catch
               add_condition remove_condition set_condition set_meta set_label remove_label
               set_linked_exchange) do
        assert text =~ type, type
      end

      assert text =~ "editing_session_open"
      assert text =~ "later change wins"
    end

    test "its field lists are the ones the draft accepts" do
      text = PipelineGuide.editing()

      for field <-
            Document.node_fields() ++
              Document.meta_fields() do
        assert text =~ field, field
      end
    end
  end
end
