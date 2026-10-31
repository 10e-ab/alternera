defmodule AlterneraProxy.Plugins do
  @moduledoc """
  The installed plugins. The Add Step picker, step validation, the
  interpreter, the compiler and the generated reference pages all read this
  list, so adding a built-in plugin is one module and one line here.

  ## Experimental plugins

  A plugin listed in `@experimental` is in the code base but not shipped:
  it is installed only while the application env key
  `:alternera_proxy, :experimental_plugins` is `true`. The test suite sets it
  in `test/test_helper.exs` so the plugin's tests keep running; no config
  file sets it, so in dev and prod the plugin is not installed. `all/0`,
  `fetch/1` and `available/0` read the key on every call (one
  `Application.get_env/3`, an ETS lookup), so flipping it needs no
  recompile.

  With the key off, an experimental plugin is exactly an unknown plugin: it
  is not in the Add step picker, a write that adds or changes one of its
  steps is refused as "not installed" (editor, JSON:API, MCP, import), a
  stored step of it is shown as not installed and is recorded `unavailable`
  when its pipeline runs. The generated reference page lists `shipped/0`,
  so it never documents one.

  ## Configured plugins

  The application env key `:alternera_proxy, :plugins` lists plugin modules
  that live outside this list, a path dependency's for one. They are
  installed after the built-in ones, so `all/0` holds them and `shipped/0`
  does not. `check_configured!/0` stops the boot on a module that is not a
  plugin or an id that is already taken, because `fetch/1` takes the first
  match and a second plugin with that id would never run. The key is read
  at compile time too: the user guide is compiled once and holds each
  plugin's page, so a release refuses to boot on a list that differs from
  the one it was built with. Set it in `config/config.exs`, not
  `config/runtime.exs`.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.{Pipelines, Proxy, Testing}],
    exports: :all

  alias AlterneraProxy.Licensing

  @shipped [
    AlterneraProxy.Plugins.Rewrite,
    AlterneraProxy.Plugins.Transform,
    AlterneraProxy.Plugins.Script,
    AlterneraProxy.Plugins.Configuration,
    AlterneraProxy.Plugins.Authorize,
    AlterneraProxy.Plugins.Respond,
    AlterneraProxy.Plugins.Fail,
    AlterneraProxy.Plugins.Call,
    AlterneraProxy.Plugins.ForEach,
    AlterneraProxy.Plugins.Return,
    AlterneraProxy.Plugins.Validate,
    AlterneraProxy.Plugins.Store,
    AlterneraProxy.Plugins.Request,
    AlterneraProxy.Plugins.Continue,
    AlterneraProxy.Plugins.Upstream
  ]

  # Map (declarative JSON-to-JSON mapping) needs more work before it ships;
  # it lives in `packages/alternera_plugin_map` and is installed only with
  # `:experimental_plugins` set (the test suite sets it).
  @experimental [AlterneraProxy.Plugins.Map]

  @configured Application.compile_env(:alternera_proxy, :plugins, [])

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

  @doc "The plugin with this id, or `:error` when none is installed."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(all(), &(&1.__plugin__().id == id)) do
      nil -> :error
      plugin -> {:ok, plugin}
    end
  end

  def fetch(_id), do: :error

  @doc "The installed plugins this installation may use (the Add Step picker)."
  @spec available() :: [module()]
  def available, do: Enum.filter(all(), &licensed?/1)

  @doc """
  Whether a step of `plugin` may stand on `side` (`:request`, `:response`
  or `:on_error`, an atom or the string), as the plugin's `sides/0` says.
  """
  @spec allowed_in?(module(), atom() | String.t()) :: boolean()
  def allowed_in?(plugin, side) when is_atom(side), do: side in plugin.sides()

  def allowed_in?(plugin, side) when is_binary(side),
    do: Enum.any?(plugin.sides(), &(Atom.to_string(&1) == side))

  @doc "Whether this installation may use `plugin` (a plugin without a feature always may)."
  @spec licensed?(module()) :: boolean()
  def licensed?(plugin) do
    case plugin.__plugin__().feature do
      nil -> true
      feature -> Licensing.feature_enabled?(feature)
    end
  end

  @doc """
  Checks the `:plugins` application env key. Raises on a module that does
  not implement `AlterneraProxy.Plugin`, or on a plugin id that is taken.
  """
  @spec check_configured!() :: :ok
  def check_configured! do
    Enum.each(configured(), &check_plugin!/1)

    case all() |> Enum.map(& &1.__plugin__().id) |> then(&(&1 -- Enum.uniq(&1))) do
      [] ->
        :ok

      taken ->
        raise ArgumentError,
              "plugins configured under :alternera_proxy, :plugins reuse the ids " <>
                inspect(Enum.uniq(taken))
    end
  end

  defp check_plugin!(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0) do
      raise ArgumentError,
            "#{inspect(module)} under :alternera_proxy, :plugins is not a plugin " <>
              "(use AlterneraProxy.Plugin)"
    end
  end

  defp built_in do
    if experimental_enabled?(), do: @shipped ++ @experimental, else: @shipped
  end

  defp configured, do: Application.get_env(:alternera_proxy, :plugins, [])

  defp experimental_enabled?,
    do: Application.get_env(:alternera_proxy, :experimental_plugins, false) == true
end
