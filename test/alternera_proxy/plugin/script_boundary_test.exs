defmodule AlterneraProxy.Plugin.ScriptBoundaryTest do
  @moduledoc """
  Script is the acceptance test for the plugin contract: what it does, a plugin
  from another project should be able to do (`docs/USER_PLUGINS_DESIGN.md`).
  These lists are how far it still is from that, in both directions, and they
  may only shrink. Each test compares for equality, so a new call fails it and
  so does a call that went away: remove the line.

  A beam's imports list its remote calls, whatever alias wrote them. They do not
  list a compile-time call or a struct in a pattern. Two such reaches are known:
  `Settings.Defaults.script_cache_max_entries/0` in `Plugins.Script.Cache`, and
  the `"script"` literals, which `@script_literals` counts.
  """
  use ExUnit.Case, async: true

  @application "Elixir.AlterneraProxy"
  @sdk "Elixir.AlterneraProxy.Plugin"
  @script "Elixir.AlterneraProxy.Plugins.Script"

  # Script's calls past the SDK, with where each is meant to go.
  @past_the_sdk %{
    # Into `Plugin.Variables`, which they already delegate to.
    AlterneraProxy.HttpUtils => [request_fact: 2, request_facts: 0],
    # Pure: into the SDK.
    AlterneraProxy.MediaType => [base_type: 1, kind: 1],
    AlterneraProxy.Pipelines.Reductions => [add_elsewhere: 1, own: 0],
    # Script needs the list; `Plugin.Host.allowed_methods/1` gives the header.
    AlterneraProxy.Pipelines.AllowedMethods => [for_request: 1],
    AlterneraProxy.Pipelines.Runner.Error => [to_map: 1],
    # A store capability through `Plugin.Host`.
    AlterneraProxy.Pipelines.Store => [
      delete: 3,
      entries: 3,
      get: 3,
      lookup: 3,
      preview_update: 5,
      put: 5,
      update: 5,
      valid_name?: 1
    ],
    AlterneraProxy.Pipelines.Store.CacheKey => [reserved?: 1],
    # A read in the SDK, with the secret stamping.
    AlterneraProxy.Pipelines.TenantVars => [value: 4],
    # Only Script uses these two: into Script.
    AlterneraProxy.Plugins.JsonPathSeek => [
      encode_head: 3,
      encode_tail: 2,
      feed: 2,
      head_object: 2,
      max_head_bytes: 0,
      new: 1,
      skeleton: 1,
      tail_object: 2
    ],
    AlterneraProxy.Plugins.XmlRecordStream => [feed: 2, finish: 1, new: 0],
    # Through `Plugin.Host`, and a provisional read of the tenant's cache limit.
    AlterneraProxy.Settings => [get_pool_setting: 2, get_script_cache_max_entries: 1],
    AlterneraProxy.Settings.Defaults => [pool_defaults: 0]
  }

  @reads AlterneraProxy.Plugins.Script.Reads
  @sandbox AlterneraProxy.Plugins.Script.Sandbox
  @settings AlterneraProxy.Plugins.Script.Settings
  @starter AlterneraProxy.Plugins.Script.Starter

  # The proxy's calls into Script.
  @into_script %{
    # Analysis of a script's source: one analysis callback replaces these.
    AlterneraProxy.Pipelines.CallInputs => [{@reads, :analyse, 1}],
    AlterneraProxy.Pipelines.ContextRefs => [
      {@reads, :analyse, 1},
      {@reads, :reads_whole_context?, 1}
    ],
    AlterneraProxy.Pipelines.FlowCheck => [{@reads, :analyse, 1}],
    AlterneraProxy.Pipelines.SecretParts => [
      {AlterneraProxy.Plugins.Script, :literal_names, 1}
    ],
    AlterneraProxy.Pipelines.VarRefs => [{@reads, :analyse, 1}],
    # `max_heap_words/1` sizes every plugin's body step: it belongs to the runner.
    AlterneraProxy.Pipelines.Runner => [
      {@reads, :analyse, 1},
      {@sandbox, :max_heap_words, 1}
    ],
    # The proxy's own Lua, using a plugin: these may stay.
    AlterneraProxy.Testing.MockScript => [
      {@reads, :analyse, 1},
      {@reads, :reads_body?, 2},
      {@sandbox, :run, 4},
      {@settings, :hash, 1}
    ],
    AlterneraProxy.Testing.MockScriptStarter => [{@settings, :max_source_bytes, 0}],
    AlterneraProxy.Testing.Validations.ResponseScript => [
      {AlterneraProxy.Plugins.Script.Lua, :check, 1},
      {@settings, :max_source_bytes, 0}
    ],
    # The starter callbacks of the web side.
    AlterneraProxyWeb.PipelinesLive.Editor.PreviewRuntime => [{@starter, :starter, 3}],
    AlterneraProxyWeb.PipelinesLive.FlowStepEditor => [
      {@starter, :default_source, 1},
      {@starter, :starter, 3}
    ],
    AlterneraProxyWeb.PipelinesLive.NewStep => [{@starter, :default_source, 1}],
    # Script's own editor, which is still in the web application.
    AlterneraProxyWeb.PipelinesLive.Plugins.ScriptEditor => [
      {AlterneraProxy.Plugins.Script, :init, 1},
      {AlterneraProxy.Plugins.Script, :outputs, 0},
      {@reads, :analyse, 1},
      {@reads, :defines, 2},
      {@reads, :describe, 1},
      {@reads, :each?, 1},
      {@reads, :output_names, 1},
      {@reads, :parsed, 1},
      {@reads, :stream, 1},
      {@settings, :max_source_bytes, 0},
      {@settings, :records_path, 1},
      {@starter, :template, 2}
    ]
  }

  # `"script"` as a literal, per file, outside Script itself. The export format's
  # three in `exporter.ex` and `importer.ex` name a test's response script, and
  # `pipeline_guide.ex` and `pipeline_profiles.ex` hold content. The rest are
  # sites a second scripting plugin does not get.
  @script_literals %{
    "lib/alternera_proxy/export_import/exporter.ex" => 1,
    "lib/alternera_proxy/export_import/format.ex" => 1,
    "lib/alternera_proxy/export_import/importer.ex" => 2,
    "lib/alternera_proxy/mcp/pipeline_guide.ex" => 2,
    "lib/alternera_proxy/pipelines/call_inputs.ex" => 2,
    "lib/alternera_proxy/pipelines/callers.ex" => 3,
    "lib/alternera_proxy/pipelines/context_refs.ex" => 1,
    "lib/alternera_proxy/pipelines/flow.ex" => 1,
    "lib/alternera_proxy/pipelines/flow_check.ex" => 1,
    "lib/alternera_proxy/pipelines/runner.ex" => 4,
    "lib/alternera_proxy/pipelines/secret_parts.ex" => 2,
    "lib/alternera_proxy/pipelines/store_refs.ex" => 1,
    "lib/alternera_proxy/pipelines/var_refs.ex" => 1,
    "lib/alternera_proxy/testing/pipeline_profiles.ex" => 1,
    "lib/alternera_proxy_web/components/pipeline_execution_components.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/editor.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/editor/draft.ex" => 2,
    "lib/alternera_proxy_web/live/pipelines_live/editor/events.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_call_inputs.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_editing.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_graph.ex" => 1,
    "lib/alternera_proxy_web/live/pipelines_live/flow_step_editor.ex" => 2,
    "lib/alternera_proxy_web/live/pipelines_live/new_step.ex" => 1
  }

  # Script and its editor, which may name themselves.
  @script_files [
    "lib/alternera_proxy/plugins/script.ex",
    "lib/alternera_proxy/plugins/script/",
    "lib/alternera_proxy_web/live/pipelines_live/plugins/script_editor.ex"
  ]

  defp application_modules do
    {:ok, modules} = :application.get_key(:alternera_proxy, :modules)
    modules
  end

  defp script_modules do
    Enum.filter(application_modules(), fn module ->
      name = Atom.to_string(module)
      name == @script or String.starts_with?(name, @script <> ".")
    end)
  end

  defp imports(module) do
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(:code.which(module), [:imports])
    imports
  end

  defp past_the_sdk?(called, own) do
    name = Atom.to_string(called)

    String.starts_with?(name, @application) and called not in own and
      name != @sdk and not String.starts_with?(name, @sdk <> ".")
  end

  test "Script's calls past the SDK are the known ones" do
    own = script_modules()

    found =
      for module <- own, {called, function, arity} <- imports(module), uniq: true do
        {called, {function, arity}}
      end
      |> Enum.filter(fn {called, _function} -> past_the_sdk?(called, own) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {called, functions} -> {called, Enum.sort(functions)} end)

    assert found == @past_the_sdk
  end

  test "the proxy's calls into Script are the known ones" do
    own = script_modules()

    found =
      for module <- application_modules() -- own,
          {called, function, arity} <- imports(module),
          called in own,
          uniq: true do
        {module, {called, function, arity}}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {module, calls} -> {module, Enum.sort(calls)} end)

    assert found == @into_script
  end

  test "the \"script\" literals outside Script are the known ones" do
    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.reject(fn file -> Enum.any?(@script_files, &String.starts_with?(file, &1)) end)
      |> Map.new(fn file -> {file, length(Regex.scan(~r/"script"/, File.read!(file)))} end)
      |> Map.filter(fn {_file, count} -> count > 0 end)

    assert found == @script_literals
  end
end
