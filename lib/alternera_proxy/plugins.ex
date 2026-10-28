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
  """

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
    AlterneraProxy.Plugins.Return,
    AlterneraProxy.Plugins.Validate,
    AlterneraProxy.Plugins.Store,
    AlterneraProxy.Plugins.Request,
    AlterneraProxy.Plugins.Continue,
    AlterneraProxy.Plugins.Upstream
  ]

  # Map (declarative JSON-to-JSON mapping) needs more work before it ships;
  # its code and tests stay, and it is installed only with
  # `:experimental_plugins` set (the test suite sets it).
  @experimental [AlterneraProxy.Plugins.Map]

  @doc "Every installed plugin, in display order."
  @spec all() :: [module()]
  def all do
    if experimental_enabled?(), do: @shipped ++ @experimental, else: @shipped
  end

  @doc """
  The plugins every installation installs, whatever `:experimental_plugins`
  says: the ones the generated reference page documents.
  """
  @spec shipped() :: [module()]
  def shipped, do: @shipped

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

  defp experimental_enabled?,
    do: Application.get_env(:alternera_proxy, :experimental_plugins, false) == true
end
