defmodule Alternera.Pipelines.StepKinds do
  @moduledoc """
  What a stored step's `"plugin"` can name: an installed plugin
  (`PluginRegistry`) or a pipeline construct (`Pipelines.Constructs`). The
  surfaces that describe a step whatever it is (the Add step picker, the
  step cards, the checks of a write, the user guide, the export) look it up
  here; what runs a plugin looks it up in `PluginRegistry`, which lists
  plugins only.

  Both answer the descriptive part of the plugin contract under the same
  names (`init/1`, `describe/1`, `raises/1`, `editor/0`, `sides/0`,
  `outputs/0`, `settings_schema/0`, `exchange_templates/1`); `meta/1` gives
  the name, description and id of either.
  """

  alias Alternera.Pipelines.Constructs
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Plugin
  alias Alternera.Plugin.CallAdapter

  # Where each construct stands in the Add step picker: after the plugin
  # with this id, as it stood when it was a plugin.
  @placed_after %{
    "fail" => [Constructs.Call, Constructs.ForEach, Constructs.Async],
    "response_cache" => [Constructs.Close],
    "request" => [Constructs.Continue, Constructs.Upstream]
  }

  @doc "The plugin or construct with this id, or `:error`."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    case Constructs.fetch(id) do
      {:ok, construct} -> {:ok, construct}
      :error -> PluginRegistry.fetch(id)
    end
  end

  def fetch(_id), do: :error

  @doc "The kinds every installation has: the shipped plugins and every construct, in display order."
  @spec shipped() :: [module()]
  def shipped, do: in_order(PluginRegistry.shipped())

  @doc "Every installed plugin and every construct, in display order (the Add step picker)."
  @spec all() :: [module()]
  def all, do: in_order(PluginRegistry.all())

  @doc """
  `all/0` less the plugins turned off for `tenant_id` (`PluginSwitches`):
  what the Add step picker and the assistant's catalogue offer.
  """
  @spec offered(String.t() | nil) :: [module()]
  def offered(tenant_id) do
    Enum.filter(all(), fn kind ->
      Constructs.module?(kind) or PluginSwitches.enabled?(meta(kind).id, tenant_id)
    end)
  end

  @doc "The kinds the user guide documents: the documented plugins and every construct."
  @spec documented() :: [module()]
  def documented, do: in_order(PluginRegistry.documented())

  defp in_order(plugins) do
    placed = Enum.flat_map(plugins, &[&1 | Map.get(@placed_after, meta(&1).id, [])])
    placed ++ (Constructs.all() -- placed)
  end

  @doc "A kind's name, description and id (`__plugin__/0` or `__construct__/0`)."
  @spec meta(module()) :: map()
  def meta(module) do
    if Constructs.module?(module), do: module.__construct__(), else: module.__plugin__()
  end

  @doc "Whether a step of the kind may stand on `side` (its `sides/0`)."
  @spec allowed_in?(module(), atom() | String.t()) :: boolean()
  def allowed_in?(module, side), do: PluginRegistry.allowed_in?(module, side)

  # A construct's answers come from its own callbacks
  # (`Pipelines.Construct`); a plugin's from `Plugin.CallAdapter`, whatever its
  # shape.

  @doc "Checks a step's stored settings: `init/1` of a construct, `CallAdapter.init/2` of a plugin."
  @spec init(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init(module, settings) do
    if Constructs.module?(module),
      do: module.init(settings),
      else: CallAdapter.init(module, settings)
  end

  @phases [:request, :request_body, :response, :response_body]

  @doc """
  The phases a step of the kind may run in: a construct's own; for a
  plugin, the request head when its step holds (`leave/3`), else any, its
  signature picking which (`requirements/3`).
  """
  @spec phases(module()) :: [atom()]
  def phases(module) do
    cond do
      Constructs.module?(module) -> module.phases()
      CallAdapter.holds?(module) -> [:request]
      true -> @phases
    end
  end

  @doc "Whether a step of the kind may run in `phase`."
  @spec phase?(module(), atom()) :: boolean()
  def phase?(module, phase), do: phase in phases(module)

  @doc """
  The data a step of the kind keeps beside its opts (`Plugin.CallAdapter.extras/2`),
  from its stored settings: nil for a construct, which answers through its
  own callbacks. `requirements/3` and `flag/4` take it back.
  """
  @spec extras(module(), term()) :: CallAdapter.extras()
  def extras(module, settings) do
    if Constructs.module?(module), do: nil, else: CallAdapter.extras(module, settings)
  end

  @doc "The phases a step with these opts and extras (`extras/2`) needs."
  @spec requirements(module(), term(), CallAdapter.extras()) :: [atom()]
  def requirements(module, opts, extras) do
    if Constructs.module?(module),
      do: module.requirements(opts),
      else: CallAdapter.requirements(module, opts, extras)
  end

  @doc """
  A boolean answer of a step (`neutral?`, `follows?`, `stoppable?`, …),
  with its opts and extras (`extras/2`): a construct's callback of that
  name, false where it has none; a plugin's through `CallAdapter.flag/4`.
  """
  @spec flag(module(), atom(), term(), CallAdapter.extras()) :: boolean()
  def flag(module, name, opts, extras) do
    if Constructs.module?(module),
      do: construct_flag(module, name, opts),
      else: CallAdapter.flag(module, name, opts, extras)
  end

  # `function_exported?/3` is false for a module not loaded yet.
  defp construct_flag(module, name, opts) do
    Code.ensure_loaded!(module)
    function_exported?(module, name, 1) and apply(module, name, [opts]) == true
  end

  @doc "The construct a module is (`:call`, `:for_each`, …, `Pipelines.Constructs`), or nil for a plugin."
  @spec construct(module()) :: atom() | nil
  def construct(module), do: Constructs.kind_of(module)

  @doc "Where the kind comes from (`PluginRegistry.source/1`); a construct is the proxy's own."
  @spec source(module()) :: :built_in | :experimental | :configured
  def source(module) do
    if Constructs.module?(module), do: :built_in, else: PluginRegistry.source(module)
  end

  @doc """
  Whether some steps of the kind may stream their body (a `streams: true`
  plugin); a construct never does.
  """
  @spec streaming?(module()) :: boolean()
  def streaming?(module), do: not Constructs.module?(module) and CallAdapter.streams?(module)

  @doc """
  Whether a step reads and edits its own body only through the body's
  JSON document (`Plugin.json_doc?/2`); a construct never does.
  """
  @spec json_doc?(module(), term()) :: boolean()
  def json_doc?(module, opts),
    do: not Constructs.module?(module) and Plugin.json_doc?(module, opts)

  @doc """
  Whether a step promises to return in time wherever it runs
  (`Plugin.inline?/2`); a construct never does. A step a Configuration step
  may still fill in (`fill`, `Runner.Fill`) has not got the settings it runs
  on, so one whose plugin decides by them (`inline?/1`) does not either.
  """
  @spec inline?(module(), term(), term()) :: boolean()
  def inline?(module, opts, fill) do
    not Constructs.module?(module) and Plugin.inline?(module, opts) and
      (is_nil(fill) or not function_exported?(module, :inline?, 1))
  end

  @doc "Whether a step streams its body (`Plugin.streams/2`); a construct never does."
  @spec streams(module(), term()) :: true | {:holds, String.t()}
  def streams(module, opts) do
    if Constructs.module?(module),
      do: {:holds, "not streamable"},
      else: Plugin.streams(module, opts)
  end
end
