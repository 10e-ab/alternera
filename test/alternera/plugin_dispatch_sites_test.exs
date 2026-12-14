defmodule Alternera.PluginDispatchSitesTest do
  @moduledoc """
  The runner and the pipeline editor speak to a plugin through
  `Alternera.Plugin`; where the proxy instead matches on a plugin's id
  (`plugin == "script"`, `%{plugin: "request"}`), a plugin from another Mix
  project cannot take that path. The sites that exist are listed here, per
  file; a new one fails this test, so it is added knowingly, with a note of
  what callback would replace it, or folded into the contract instead.
  The prepared step's `construct:` key (the pipeline constructs the runner
  runs itself, `Pipelines.Constructs`) and the `"upstream"` pivot
  structure are expected to stay.
  """
  use ExUnit.Case, async: true

  # A plugin may name itself, and so may a pipeline construct.
  @plugins "lib/alternera/plugins/"
  @constructs "lib/alternera/pipelines/constructs/"

  # A plugin id matched or compared in code: `plugin: "x"` or `"plugin" => "x"`
  # in a pattern or map, `plugin == "x"` in a condition. Script's other forms
  # (`with "script" <-`, `picked == "script"`) are counted in
  # `Plugin.ScriptBoundaryTest`.
  @site ~r/plugin(?::| ==) "[a-z_]+"|"plugin" => "[a-z_]+"/

  @known %{
    "lib/alternera/export_import/format.ex" => 1,
    # Not dispatch: the steps extract and inline write. An extract puts a
    # Call step in place of the steps it moves; an inline writes the Call's
    # inputs as variables with a Set step. Both are the proxy's own plugins.
    "lib/alternera/mcp/pipeline_extract.ex" => 2,
    # The words a recipe hint reads from a stored pipeline's Rewrite,
    # Transform and Set steps (the part of the exchange each changes); a
    # step of any other plugin gives none. A `writes/1` callback naming the
    # places a step changes would replace them.
    "lib/alternera/mcp/pipeline_text_tools.ex" => 3,
    # Not dispatch: the harness of a call test and of a called pipeline's
    # preview builds its one Call step, and a trigger's run its Call step
    # and the Respond step that answers with the result.
    "lib/alternera/pipelines/call_harness.ex" => 3,
    "lib/alternera/pipelines/callers.ex" => 1,
    # The second: a Close stands at After's top level, paired with the step
    # it closes, whose plugin says it opens the exchange
    # (`exchange_opener/0`); Close is the proxy's own. A Response cache
    # step is known by `cache_settings/1` (`StepAnalysis.response_cache?/1`).
    # The third: a Set step with no values is warned about on save; a
    # `warnings/1` callback on the plugin would replace it.
    "lib/alternera/pipelines/flow_check.ex" => 3,
    "lib/alternera/pipelines/for_each_skips.ex" => 2,
    "lib/alternera/pipelines/preview.ex" => 1,
    "lib/alternera/pipelines/preview_upstream.ex" => 1,
    # The flow's Continue, the Close a refused step skips to (`close_path/2`):
    # the pairing of a Throttle or Circuit breaker step with its Close is the
    # runner's, and the Store invalidation prepare pairs with its cache.
    "lib/alternera/pipelines/runner.ex" => 2,
    "lib/alternera/pipelines/runner/prepare.ex" => 1,
    "lib/alternera/pipelines/saved_step_outputs.ex" => 1,
    "lib/alternera/pipelines/step.ex" => 1,
    "lib/alternera/testing/assertion_suggestions.ex" => 1,
    # Not dispatch: the load profiles write the pipelines they install,
    # steps of the proxy's own plugins named by id (the request_step
    # profile's Request and Respond steps, the `json_index:*` and
    # `json_write:*` profiles' Set steps and the
    # `validate:*` profiles' Validate step, and the `javascript:full` and
    # `wasm:full` profiles' JavaScript and WebAssembly module steps among them).
    "lib/alternera/testing/pipeline_profiles.ex" => 13,
    # Which calls a pipeline makes and which alerts it raises, for the
    # alerts a system and a flow show (Call and Raise alert steps).
    "lib/alternera_web/alerts_here.ex" => 2,
    "lib/alternera_web/live/pipelines_live/editor/events.ex" => 1,
    "lib/alternera_web/live/pipelines_live/editor/step_bodies.ex" => 3,
    "lib/alternera_web/live/pipelines_live/editor_tree.ex" => 2,
    # The Request call title, and the Request step's own outbound timings
    # (60006a122): only a Request step records an outbound call. The third:
    # the verb on a card that names its callee, "Starts" for an Async (the
    # pipeline runs on its own) and "Calls" for the rest; a `call_verb/0`
    # callback would replace it.
    "lib/alternera_web/live/pipelines_live/flow_alerts.ex" => 2,
    "lib/alternera_web/live/pipelines_live/flow_components.ex" => 3,
    "lib/alternera_web/live/pipelines_live/flow_graph.ex" => 1,
    # In the cache now and The answer it gave: a Response cache step is one
    # of the two nodes that answer from a cache (the other the cache
    # container around Upstream, known by its kind). A callback saying a
    # step answers from a store it names would replace it.
    "lib/alternera_web/live/pipelines_live/flow_state.ex" => 1,
    # The Upstream pivot: its Play button calls the upstream, not a step.
    "lib/alternera_web/live/pipelines_live/flow_runs.ex" => 1,
    "lib/alternera_web/live/pipelines_live/flow_test_editing.ex" => 1,
    # Not dispatch: the database query for the pipelines whose flow holds
    # a Response cache container (`type: around`, `plugin: response_cache`).
    "lib/alternera_web/live/pipelines_live/index.ex" => 1,
    "lib/alternera_web/live/pipelines_live/plugins/call_editor.ex" => 3,
    "lib/alternera_web/live/pipelines_live/plugins/pivot_editor.ex" => 1,
    "lib/alternera_web/live/pipelines_live/plugins/transform_editor.ex" => 4,
    "lib/alternera_web/workbench/pipeline_test_editor.ex" => 1,
    "lib/alternera_web/workbench/pipeline_test_editor_step.ex" => 1
  }

  test "no new site dispatches on a plugin id" do
    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.reject(&(String.starts_with?(&1, @plugins) or String.starts_with?(&1, @constructs)))
      |> Map.new(fn file -> {file, length(Regex.scan(@site, File.read!(file)))} end)
      |> Map.filter(fn {_file, count} -> count > 0 end)

    new = Map.filter(found, fn {file, count} -> count > Map.get(@known, file, 0) end)

    assert new == %{},
           "plugin-id dispatch grew in #{inspect(Map.keys(new))}: " <>
             "prefer a callback on Alternera.Plugin, or update @known with a reason"

    gone = Map.filter(@known, fn {file, count} -> Map.get(found, file, 0) < count end)
    assert gone == %{}, "fewer sites than @known in #{inspect(Map.keys(gone))}: lower the counts"
  end
end
