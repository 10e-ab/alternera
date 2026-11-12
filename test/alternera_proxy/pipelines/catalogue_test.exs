defmodule AlterneraProxy.Pipelines.CatalogueTest do
  @moduledoc """
  `Pipelines.Catalogue` describes what a program needs to build a pipeline
  (the plugins and the vocabulary) from the code that enforces it, as
  JSON-ready data, so the MCP tools, the JSON:API and the editor cannot
  drift from what a save accepts.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Settings.Defaults

  test "describe/0 is JSON-ready: it round-trips through JSON unchanged" do
    described = Catalogue.describe()
    assert %{plugins: _, vocabulary: _} = described
    assert described |> Jason.encode!() |> Jason.decode!() == stringify(described)
  end

  describe "plugins/0" do
    test "lists every installed plugin in registry order" do
      assert Enum.map(Catalogue.plugins(), & &1.id) ==
               Enum.map(StepKinds.all(), &StepKinds.meta(&1).id)
    end

    test "carries each plugin's metadata, sides, phases and settings" do
      by_id = Map.new(Catalogue.plugins(), &{&1.id, &1})

      for plugin <- StepKinds.all() do
        meta = StepKinds.meta(plugin)
        entry = Map.fetch!(by_id, meta.id)

        assert entry.name == meta.name
        assert entry.description == meta.description
        assert entry.feature == if(meta.feature, do: Atom.to_string(meta.feature))
        assert entry.licensed == StepKinds.licensed?(plugin)
        assert entry.sides == Enum.map(plugin.sides(), &Atom.to_string/1)
        assert is_boolean(entry.stoppable)
        assert entry.phases != []

        assert Enum.map(entry.settings, & &1.key) ==
                 plugin.settings_schema() |> Enum.map(& &1.key) |> List.delete("direction")
      end
    end

    test "lists what each plugin registers as outputs" do
      by_id = Map.new(Catalogue.plugins(), &{&1.id, &1})

      assert [
               %{
                 name: "body",
                 kind: "body",
                 keyed: false,
                 default: true,
                 label: _,
                 description: _
               }
             ] =
               by_id["transform"].outputs

      assert [%{name: "body", default: true}, %{name: "outputs", keyed: true}] =
               by_id["script"].outputs

      assert by_id["respond"].outputs == []
    end

    test "says which plugins have steps that can stream their body" do
      by_id = Map.new(Catalogue.plugins(), &{&1.id, &1})
      assert by_id["transform"].streams
      # A Script with each(record) streams (046 3c).
      assert by_id["script"].streams
      refute by_id["rewrite"].streams
      refute by_id["validate"].streams
    end

    test "Script and Call can be stopped by a timeout; Respond and Fail cannot" do
      by_id = Map.new(Catalogue.plugins(), &{&1.id, &1})
      assert by_id["script"].stoppable
      assert by_id["call"].stoppable
      refute by_id["respond"].stoppable
      refute by_id["fail"].stoppable
    end

    test "settings fields are plain data: types as strings, a range as min and max" do
      fail = Enum.find(Catalogue.plugins(), &(&1.id == "fail"))
      status = Enum.find(fail.settings, &(&1.key == "status"))
      assert status.type == "integer"
      assert status.range == %{min: 100, max: 599}
    end

    test "Configuration's proxy keys name their licence feature, the plugin and plugins none, the request side only" do
      config = Enum.find(Catalogue.plugins(), &(&1.id == "configuration"))
      assert config.feature == nil
      assert config.licensed

      for field <- config.settings do
        if field.key == "plugins",
          do: refute(Map.has_key?(field, :feature)),
          else: assert(field.feature == "configuration_plugin")
      end

      assert config.sides == ["request"]
    end

    test "Continue and Upstream stand on the pivot" do
      by_id = Map.new(Catalogue.plugins(), &{&1.id, &1})
      assert by_id["continue"].sides == ["pivot"]
      assert by_id["upstream"].sides == ["pivot"]
    end
  end

  describe "vocabulary/0" do
    test "every location kind, with the sides a step may read and write it on as save checks it" do
      %{locations: locations} = Catalogue.vocabulary()
      assert Enum.map(locations, & &1.kind) == Location.kinds()

      by_kind = Map.new(locations, &{&1.kind, &1})
      # The sides: above the pivot (request), a pivotless flow (answer,
      # which may write the response it makes), below the pivot (response)
      # and On error, checked as a request step (FlowCheck).
      sides = ["request", "answer", "response", "on_error"]
      assert by_kind["request_headers"].read == sides
      assert by_kind["request_headers"].write == ["request", "answer", "on_error"]
      assert by_kind["response_headers"].read == ["answer", "response"]
      assert by_kind["response_headers"].write == ["answer", "response"]
      assert by_kind["vars"].read == sides
      assert by_kind["vars"].write == sides
      assert by_kind["error"].write == []
      assert Enum.all?(locations, &(is_binary(&1.description) and &1.description != ""))
    end

    test "the condition vocabulary is the one FlowCheck enforces" do
      %{conditions: conditions} = Catalogue.vocabulary()
      assert Enum.map(conditions.match, & &1.type) == FlowCheck.match_types()
      assert Enum.map(conditions.node, & &1.type) == Matcher.node_condition_types()

      var = Enum.find(conditions.node, &(&1.type == "var"))
      assert var.operators == FlowCheck.var_operators()

      status = Enum.find(conditions.node, &(&1.type == "response_status"))
      assert status.operators == FlowCheck.status_operators()
      assert status.sides == ["response", "on_error"]

      header = Enum.find(conditions.node, &(&1.type == "response_header"))
      assert header.operators == FlowCheck.var_operators()
      assert header.sides == ["response", "on_error"]

      error = Enum.find(conditions.node, &(&1.type == "error"))
      assert error.names == FlowCheck.error_fields()

      path = Enum.find(conditions.match, &(&1.type == "path"))
      assert path.operators == Map.fetch!(Matcher.match_operators(), "path")
      assert "starts_with" in path.operators and "regex" in path.operators

      assert conditions.body_conditions_allowed == false
    end

    test "every match type has an operator list" do
      assert Enum.sort(Map.keys(Matcher.match_operators())) ==
               Enum.sort(FlowCheck.match_types())
    end

    test "the error types are Error.types/0, each described" do
      %{error_types: types} = Catalogue.vocabulary()
      assert Enum.map(types, & &1.type) == Enum.map(Error.types(), & &1.type)
      assert Enum.all?(types, &(is_binary(&1.description) and &1.description != ""))
    end

    test "the limits are the ones the code enforces" do
      %{limits: limits} = Catalogue.vocabulary()
      assert limits.max_vars == Location.max_vars()
      assert limits.max_var_bytes == Location.max_var_bytes()
      assert limits.max_call_depth == Runner.max_call_depth()

      assert limits.timeout_ms == %{
               min: 1,
               max: Runner.max_timeout_ms(),
               default: Runner.default_timeout_ms()
             }

      assert limits.deadline_ms.default == Runner.default_deadline_ms()

      assert limits.body_max_bytes == %{
               min: 0,
               max: nil,
               bypass_max: Defaults.in_memory_hold_max_bytes(),
               default: nil
             }

      assert limits.over_limit == %{values: ["refuse", "bypass"], default: "refuse"}
      assert limits.max_id_length == Step.max_id_length()
      assert limits.max_description_length == Step.max_description_length()
    end
  end

  defp stringify(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(value) when is_list(value), do: Enum.map(value, &stringify/1)
  defp stringify(value), do: value
end
