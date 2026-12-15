defmodule Alternera.Pipelines.PluginRegistry do
  @moduledoc """
  The installed plugins. The Add Step picker, step validation, the
  interpreter, the compiler and the generated reference pages all read this
  list, so adding a built-in plugin is one module and one line here. The
  modules are only named here and called through the list, so the runner can
  read it from below the plugins.

  The pipeline constructs (Call, For each, Async, Close, Continue,
  Upstream) are stored as steps but are no plugins and are not listed here
  (`Pipelines.Constructs`); a surface that describes any step looks its
  kind up in `Pipelines.StepKinds`, which answers both.

  ## Experimental plugins

  A plugin listed in `@experimental` is in the code base but not shipped:
  it is installed only while the application env key
  `:alternera, :experimental_plugins` is `true`. The test suite sets it
  in `test/test_helper.exs` so the plugin's tests keep running, and
  `config/dev.exs` sets it for every dev server; no other config file
  does, so in prod the plugin is not installed. `all/0`
  and `fetch/1` read the key on every call (one
  `Application.get_env/3`, an ETS lookup, through `Alternera.ScopedEnv` so
  a test can flip it for its own processes), so flipping it needs no
  recompile.

  With the key off, an experimental plugin is exactly an unknown plugin: it
  is not in the Add step picker, a write that adds or changes one of its
  steps is refused as "not installed" (editor, JSON:API, MCP, import), a
  stored step of it is shown as not installed and is recorded `unavailable`
  when its pipeline runs. The generated reference page lists `shipped/0`,
  so it never documents one.

  ## Configured plugins

  The application env key `:alternera, :plugins` lists plugin modules
  that live outside this list, a path dependency's for one. They are
  installed after the built-in ones, so `all/0` holds them and `shipped/0`
  does not. `check_configured!/0` stops the boot on a module that is not a
  plugin, one written against another major of the contract
  (`Alternera.Plugin.sdk_version/0`), one whose `editor/0` names a
  module that is no LiveComponent, or an id that is already taken (by a
  plugin or a pipeline construct, `Pipelines.Constructs`), because
  `fetch/1` takes the first match and a second plugin with that id would
  never run. The key is read at compile time too: the user guide is
  compiled once and holds each plugin's page, so `check_build!/0` refuses
  to boot on a list that differs from the one the build saw. Set it in
  `config/config.exs`, not `config/runtime.exs`.
  """

  alias Alternera.Pipelines.Constructs

  @shipped [
    Alternera.Plugins.Rewrite,
    Alternera.Plugins.Transform,
    Alternera.Plugins.Set,
    Alternera.Plugins.Script,
    Alternera.Plugins.Configuration,
    Alternera.Plugins.Authorize,
    Alternera.Plugins.PassClientIdentity,
    Alternera.Plugins.Respond,
    Alternera.Plugins.Fail,
    Alternera.Plugins.RaiseAlert,
    Alternera.Plugins.Return,
    Alternera.Plugins.Throttle,
    Alternera.Plugins.RateLimit,
    Alternera.Plugins.CircuitBreaker,
    Alternera.Plugins.ResponseCache,
    Alternera.Plugins.Validate,
    Alternera.Plugins.ValidateApi,
    Alternera.Plugins.ServeApi,
    Alternera.Plugins.ApiDocs,
    Alternera.Plugins.Store,
    Alternera.Plugins.ResourceLookup,
    Alternera.Plugins.Request,
    Alternera.Plugins.AnypointMq,
    Alternera.Plugins.Sqs,
    Alternera.Plugins.Camel,
    Alternera.Plugins.Javascript,
    Alternera.Plugins.Lua54,
    Alternera.Plugins.WasmModule
  ]

  # Map (declarative JSON-to-JSON mapping) and Command (operations of any
  # plugin host other than a Camel one) need more work before they ship.
  # They live in `packages/alternera_plugin_map` and
  # `alternera_plugin_command` (the alternera-camel repository), and are
  # installed only with `:experimental_plugins` set (the test suite and
  # `config/dev.exs` set it).
  @experimental [
    Alternera.Plugins.Map,
    Alternera.Plugins.Command
  ]

  @configured Application.compile_env(:alternera, :plugins, [])

  @doc "Every installed plugin, in display order."
  @spec all() :: [module()]
  def all, do: built_in() ++ configured()

  @doc """
  The plugins every installation installs, whatever `:experimental_plugins`
  says: the ones the generated reference page documents.
  """
  @spec shipped() :: [module()]
  def shipped, do: @shipped

  @doc """
  The plugins the user guide documents, as the build sees them: the shipped
  ones and the ones configured at compile time, never an experimental one.
  """
  @spec documented() :: [module()]
  def documented, do: @shipped ++ @configured

  @doc """
  Every plugin this build knows, installed or not: the shipped, the
  experimental and the configured ones. What is compiled from the plugins
  (`Pipelines.PluginTools`) reads this; what runs reads `all/0`.
  """
  @spec known() :: [module()]
  def known, do: @shipped ++ @experimental ++ @configured

  @doc "The ids of `known/0`."
  @spec known_ids() :: [String.t()]
  def known_ids, do: Enum.map(known(), & &1.__plugin__().id)

  @doc """
  The OTP applications, other than the proxy's, that the plugins this build
  knows come from: the experimental and configured packages. `mix
  alternera.plugin_assets` brings their colocated hooks and their Tailwind
  classes into the bundle.
  """
  @spec package_apps() :: [atom()]
  def package_apps do
    (@shipped ++ @experimental ++ @configured)
    |> Enum.map(fn module ->
      # `get_application/1` answers `:undefined` for a module not yet
      # loaded, which would drop the package from the bundle in silence.
      Code.ensure_loaded!(module)

      case :application.get_application(module) do
        {:ok, app} -> app
        :undefined -> raise ArgumentError, "#{inspect(module)} belongs to no application"
      end
    end)
    |> Enum.reject(&(&1 == :alternera))
    |> Enum.uniq()
  end

  @doc """
  Where an installed `plugin` comes from: `:built_in` (shipped),
  `:experimental` (shipped but installed only with `:experimental_plugins`
  set) or `:configured` (the `:plugins` application key).
  """
  @spec source(module()) :: :built_in | :experimental | :configured
  def source(plugin) when is_atom(plugin) do
    cond do
      plugin in @shipped -> :built_in
      plugin in @experimental -> :experimental
      true -> :configured
    end
  end

  @doc "The plugin with this id, or `:error` when none is installed."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    # By an index of the shipped and experimental ids rather than a walk of
    # `all/0`: a pipeline's preparation, the editor and the step analyses
    # fetch a plugin per step, and the walk read `:experimental_plugins`
    # (a test override walk) and every plugin's `__plugin__/0` each time.
    case Map.fetch(built_in_ids(), id) do
      {:ok, {plugin, :shipped}} ->
        {:ok, plugin}

      {:ok, {plugin, :experimental}} ->
        if experimental_enabled?(), do: {:ok, plugin}, else: fetch_configured(id)

      :error ->
        fetch_configured(id)
    end
  end

  def fetch(_id), do: :error

  @doc """
  The ids of the installed plugins whose steps make their calls as a
  client of the tenant: those whose `settings_schema/0` has a
  `as_client_id` field (Request, Anypoint MQ). The save checks that the
  user is granted to pipelines (`Changes.ValidateSections`), and an export
  names the user beside its id for an import to find it again
  (`ExportImport`), for every one of them alike.
  """
  @spec as_client_plugin_ids() :: [String.t()]
  def as_client_plugin_ids do
    for plugin <- all(),
        Enum.any?(plugin.settings_schema(), &(&1.key == "as_client_id")),
        do: plugin.__plugin__().id
  end

  @doc """
  Whether a step of `plugin` may stand on `side` (`:request`, `:response`
  or `:on_error`, an atom or the string), as the plugin's `sides/0` says.
  """
  @spec allowed_in?(module(), atom() | String.t()) :: boolean()
  def allowed_in?(plugin, side) when is_atom(side), do: side in plugin.sides()

  def allowed_in?(plugin, side) when is_binary(side),
    do: Enum.any?(plugin.sides(), &(Atom.to_string(&1) == side))

  @doc """
  Checks the `:plugins` application env key. Raises on a module that does
  not implement `Alternera.Plugin`, one written against another major
  of the contract or naming none, one whose editor module is no LiveComponent, or on a
  plugin id that is taken.
  """
  @spec check_configured!() :: :ok
  def check_configured! do
    Enum.each(configured(), fn module ->
      check_plugin!(module)
      check_sdk!(module)
      check_editor!(module)
    end)

    ids = Enum.map(all(), & &1.__plugin__().id) ++ Constructs.ids()

    case ids -- Enum.uniq(ids) do
      [] ->
        :ok

      taken ->
        raise ArgumentError,
              "plugins configured under :alternera, :plugins reuse the ids " <>
                inspect(Enum.uniq(taken))
    end
  end

  @doc """
  Checks that the `:plugins` key is the one the build saw: the user guide
  holds a page per configured plugin and is compiled once, so a release
  whose runtime list differs from `PluginRegistry.documented/0`'s would serve a
  guide for other plugins. Raises on a difference.
  """
  @spec check_build!() :: :ok
  def check_build! do
    case {configured(), @configured} do
      {same, same} ->
        :ok

      {runtime, built} ->
        raise ArgumentError,
              "plugins configured under :alternera, :plugins differ from the ones this " <>
                "build was compiled with (#{inspect(runtime)} against #{inspect(built)}); " <>
                "set the key in config/config.exs and rebuild"
    end
  end

  defp check_plugin!(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0) do
      raise ArgumentError,
            "#{inspect(module)} under :alternera, :plugins is not a plugin " <>
              "(use Alternera.Plugin)"
    end

    case missing_callbacks(module) do
      [] ->
        :ok

      missing ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera, :plugins lacks " <>
                "#{Enum.map_join(missing, ", ", fn {name, arity} -> "#{name}/#{arity}" end)}"
    end
  end

  # `use Alternera.Plugin` supplies most of these. A module in another
  # language writes them itself, and one it forgets crashes on first use.
  defp missing_callbacks(module) do
    behaviour = Alternera.Plugin

    required =
      behaviour.behaviour_info(:callbacks) -- behaviour.behaviour_info(:optional_callbacks)

    Enum.reject(required, fn {name, arity} -> function_exported?(module, name, arity) end)
  end

  # A plugin written against another major of the contract would meet
  # callbacks and shapes it does not know; it is refused rather than run.
  defp check_sdk!(module) do
    current = Alternera.Plugin.sdk_version()

    case module.__plugin__() do
      %{sdk: ^current, sdk_pinned?: true} ->
        :ok

      %{sdk: ^current} ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera, :plugins names no SDK major: add " <>
                "sdk: #{current} to its `use Alternera.Plugin`"

      %{sdk: other} ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera, :plugins was written against plugin " <>
                "SDK #{inspect(other)}; this proxy implements #{current}"
    end
  end

  # A configured plugin's `editor/0` names its own LiveComponent (the
  # proxy holds no editor for it), or, for a `settings: :cast` plugin that
  # defines none, the SDK's `Alternera.Plugin.Editor.Default`, which `use
  # Alternera.Plugin` names for it after checking at compile time that it
  # can draw the schema (`Alternera.Plugin.Settings.drawable?/1`); anything
  # else would fail when the step is first drawn.
  defp check_editor!(module) do
    case module.editor() do
      {:builtin, id} when is_atom(id) ->
        # The proxy's editors are the ones its own plugins return; another
        # id would only fail in `Editor.StepBodies.step_editor/1`, when the
        # step is first drawn.
        unless id in builtin_editor_ids() do
          raise ArgumentError,
                "#{inspect(module)} under :alternera, :plugins names the built-in editor " <>
                  "#{inspect(id)}, which the proxy has none of (it has " <>
                  "#{inspect(builtin_editor_ids())})"
        end

        :ok

      editor when is_atom(editor) ->
        # `use Phoenix.LiveComponent` defines `__live__/0`; `render/1` alone
        # is also a function component, which `<.live_component>` cannot
        # mount.
        unless Code.ensure_loaded?(editor) and function_exported?(editor, :__live__, 0) and
                 function_exported?(editor, :render, 1) do
          raise ArgumentError,
                "#{inspect(module)} under :alternera, :plugins names #{inspect(editor)} " <>
                  "as its editor, which is not a LiveComponent"
        end

        :ok

      other ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera, :plugins has an editor/0 that is " <>
                "neither {:builtin, id} nor a module: #{inspect(other)}"
    end
  end

  defp builtin_editor_ids do
    for module <- @shipped ++ @experimental, {:builtin, id} <- [module.editor()], do: id
  end

  defp built_in do
    if experimental_enabled?(), do: @shipped ++ @experimental, else: @shipped
  end

  defp configured, do: Application.get_env(:alternera, :plugins, [])

  defp fetch_configured(id) do
    case Enum.find(configured(), &(&1.__plugin__().id == id)) do
      nil -> :error
      plugin -> {:ok, plugin}
    end
  end

  # Keyed by this module's checksum, so a recompile in a running dev server
  # builds a new index (hashing the module lists at compile time would make
  # every plugin a compile dependency); a shipped id wins over an
  # experimental one, as in `all/0`'s order.
  defp built_in_ids do
    key = {__MODULE__, :built_in_ids, __MODULE__.module_info(:md5)}

    case :persistent_term.get(key, nil) do
      nil ->
        ids =
          Map.merge(
            Map.new(@experimental, &{&1.__plugin__().id, {&1, :experimental}}),
            Map.new(@shipped, &{&1.__plugin__().id, {&1, :shipped}})
          )

        :persistent_term.put(key, ids)
        ids

      ids ->
        ids
    end
  end

  defp experimental_enabled?,
    do: Alternera.ScopedEnv.get(:experimental_plugins, false) == true
end
