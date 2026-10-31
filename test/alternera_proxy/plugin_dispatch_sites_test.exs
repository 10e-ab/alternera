defmodule AlterneraProxy.PluginDispatchSitesTest do
  @moduledoc """
  The runner and the pipeline editor speak to a plugin through
  `AlterneraProxy.Plugin`; where they instead match on a plugin's id
  (`plugin == "script"`, `%{plugin: "request"}`), a plugin from another Mix
  project cannot take that path. The sites that exist are listed here, per
  file; a new one fails this test, so it is added knowingly, with a note of
  what callback would replace it, or folded into the contract instead.
  `call?` and `for_each?` (the runner's own recursion) and the `"upstream"`
  pivot structure are expected to stay.
  """
  use ExUnit.Case, async: true

  @roots ["lib/alternera_proxy/pipelines", "lib/alternera_proxy_web/live/pipelines_live"]

  # A plugin id matched or compared in code: `plugin: "x"` in a pattern or
  # map, `plugin == "x"` in a condition.
  @site ~r/plugin(?::| ==) "[a-z_]+"/

  @known %{
    "lib/alternera_proxy/pipelines/for_each_skips.ex" => 2,
    "lib/alternera_proxy/pipelines/preview.ex" => 1,
    "lib/alternera_proxy/pipelines/preview_upstream.ex" => 1,
    "lib/alternera_proxy/pipelines/runner.ex" => 6,
    "lib/alternera_proxy_web/live/pipelines_live/editor.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/editor/draft.ex" => 2,
    "lib/alternera_proxy_web/live/pipelines_live/editor/events.ex" => 2,
    "lib/alternera_proxy_web/live/pipelines_live/editor/step_bodies.ex" => 3,
    "lib/alternera_proxy_web/live/pipelines_live/editor_tree.ex" => 3,
    "lib/alternera_proxy_web/live/pipelines_live/flow_components.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_graph.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_runs.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_step_editor.ex" => 2,
    "lib/alternera_proxy_web/live/pipelines_live/flow_test_editing.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/plugins/call_editor.ex" => 3,
    "lib/alternera_proxy_web/live/pipelines_live/plugins/pivot_editor.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/plugins/transform_editor.ex" => 4
  }

  test "no new site dispatches on a plugin id" do
    found =
      @roots
      |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.ex")))
      |> Map.new(fn file -> {file, length(Regex.scan(@site, File.read!(file)))} end)
      |> Map.filter(fn {_file, count} -> count > 0 end)

    new = Map.filter(found, fn {file, count} -> count > Map.get(@known, file, 0) end)

    assert new == %{},
           "plugin-id dispatch grew in #{inspect(Map.keys(new))}: " <>
             "prefer a callback on AlterneraProxy.Plugin, or update @known with a reason"

    gone = Map.filter(@known, fn {file, count} -> Map.get(found, file, 0) < count end)
    assert gone == %{}, "fewer sites than @known in #{inspect(Map.keys(gone))}: lower the counts"
  end
end
