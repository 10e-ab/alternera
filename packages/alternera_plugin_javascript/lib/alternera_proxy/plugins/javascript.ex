defmodule AlterneraProxy.Plugins.Javascript do
  @moduledoc """
  The JavaScript step: a script written as the body of a function, run on
  the request or the response in a fresh WebAssembly instance per call.
  What it returns goes where its To rows say, as Script's returned value
  does.

  Everything a language step does is the framework's
  (`PluginWasmFramework.Language`): settings, the env, host calls, results,
  the memory limit and the editor (`PluginWasmFramework.StepEditor`). This
  module names the language and its module, `priv/javascript.wasm`, built
  by `guest/build.sh` from `guest/javascript_guest.c` and
  `guest/prelude.js`, which is the script's API (`docs/internals.adoc`).

  Experimental: installed only with `:experimental_plugins` set
  (`Pipelines.PluginRegistry`) until the runtime binding is chosen.
  """

  use AlterneraProxy.Plugin,
    id: "javascript",
    docs: "../../../docs/javascript.md",
    guide: "../../../docs/guide.md",
    directional: true,
    stoppable: true,
    run_in_task: true,
    body_handles: true,
    name: "JavaScript",
    description:
      "Runs a JavaScript script, written as the body of a function, on the body as a string and sends on the string it returns: for a change Transform's actions cannot express, on JSON, XML or any other body. It can also set named values in its outputs object, each written where its To row says.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.Plugins.Javascript.Editor
  alias AlterneraProxy.PluginWasmFramework.Language

  @starter_request """
  // req.body is the request body as a string. Return the new body;
  // returning nothing leaves it as it was.
  return req.body
  """

  @starter_response """
  // res.body is the response body as a string. Return the new body;
  // returning nothing leaves it as it was.
  return res.body
  """

  @doc "Where the built module is, in this installation."
  @spec module_path() :: Path.t()
  def module_path, do: Application.app_dir(:alternera_plugin_javascript, "priv/javascript.wasm")

  @doc """
  The language this plugin runs. Built per call rather than held in a
  module attribute, so the module's path is the installation's, not the
  build machine's.
  """
  @spec language() :: Language.t()
  def language do
    %Language{
      plugin: __MODULE__,
      name: "JavaScript",
      module_path: module_path(),
      editor_mode: "javascript",
      starter: %{request: @starter_request, response: @starter_response},
      editor: Editor,
      help: &Editor.help/1,
      format_worker: "/assets/js/js_format_worker.js",
      # QuickJS measured about ten times a JSON body it decodes and
      # encodes again (the body, its string, the objects, the result).
      body_factor: 12
    }
  end

  @impl true
  def outputs, do: Language.outputs()

  @impl true
  def init(settings), do: Language.init(language(), settings)

  @impl true
  def load(settings), do: Language.load_step(language(), settings)

  @impl true
  def signature(settings, derived), do: Language.signature(settings, derived)

  @impl true
  def call(inputs, opts, context), do: Language.call(language(), inputs, opts, context)

  @impl true
  def editor, do: Editor

  @impl true
  def describe(settings), do: Language.describe(language(), settings)

  @impl true
  def settings_schema, do: Language.settings_schema(language())

  @impl true
  def raises(settings), do: Language.raises(language(), settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Language.produces_response?(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: Language.pipelines_called(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def tenant_vars_unseen?(settings), do: Language.tenant_vars_unseen?(settings)

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def own_heap?, do: true

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(side), do: Language.initial_settings(language(), side)

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true
end
