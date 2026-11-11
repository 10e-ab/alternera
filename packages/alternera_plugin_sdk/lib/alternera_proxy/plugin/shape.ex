defmodule AlterneraProxy.Plugin.Shape do
  @moduledoc """
  What a host asks of a plugin. A plugin is written in the plugin model,
  `call/3` (`Plugin.CallAdapter`), with `leave/3` when its step holds
  something for the rest of the exchange.

  The step's opts are the plugin's own. What the model needs besides is the
  host's, kept beside them on the step: `extras/2`, from the stored
  settings, gives `%{signature: …}`, with `on_refusal: …` for a plugin that
  declares `refuses:`, `targets: rows` for one whose schema has a To list
  (`Plugin.Targets`). The host passes those
  extras back to `run/6` and the answers below, and `init/2` or the
  plugin's `load/1` checks settings with the model's own keys taken off.
  """

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Targets

  @signature_flags [:exchange?, :neutral?, :follows?, :keeps_request_body?]
  @trait_flags [
    :any_phase?,
    :body_required?,
    :stoppable?,
    :run_in_task?,
    :body_handles?,
    :writes_url?,
    :tenant_vars?
  ]

  @typedoc "The model's data beside a step's opts; nil where a host has none."
  @type extras ::
          nil
          | %{
              required(:signature) => Signature.t(),
              optional(:on_refusal) => String.t(),
              optional(:targets) => [Targets.row()]
            }

  @doc "Whether the plugin's steps hold something for the rest of the exchange (`leave/3`)."
  @spec holds?(module()) :: boolean()
  def holds?(module), do: module.__call__().holds?

  @doc "Whether the plugin is declared `streams: true` (some of its steps may stream)."
  @spec streams?(module()) :: boolean()
  def streams?(module), do: Map.get(module.__call__(), :streams?, false) == true

  defp refuses?(module), do: module.__call__().refuses != %{}

  @doc "The model's data for a step with these stored settings."
  @spec extras(module(), term()) :: extras()
  def extras(module, settings) do
    if refuses?(module) do
      {on_refusal, rest} = CallAdapter.pop_on_refusal(settings)

      %{signature: signature(module, rest), on_refusal: on_refusal}
      |> with_targets(module, rest)
    else
      with_targets(%{signature: signature(module, settings)}, module, settings)
    end
  end

  defp signature(module, settings), do: module.__signature__(settings)

  # A plugin whose schema has a To list (`role: :targets`,
  # `Targets.schema_field/2`) gets its rows parsed once, here, for the
  # adapter to route `call/3`'s outputs through (`targets`). Settings
  # whose rows do not parse are ones `init/1` refuses; they route nothing.
  defp with_targets(extras, module, settings) when is_map(settings) do
    if Enum.any?(module.settings_schema(), &(Map.get(&1, :role) == :targets)) do
      direction = extras.signature.direction || :request
      settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

      case Targets.parse(settings, module.outputs(), direction) do
        {:ok, rows} -> Map.put(extras, :targets, rows)
        {:error, _refused_by_init} -> Map.put(extras, :targets, [])
      end
    else
      extras
    end
  end

  defp with_targets(extras, _module, _settings), do: extras

  @doc """
  The plugin's `init/1` over the settings without the model's own keys,
  those checked here: what a host that validates settings calls in place
  of `init/1`.
  """
  @spec init(module(), term()) :: {:ok, term()} | {:error, [String.t()]}
  def init(module, settings) do
    if refuses?(module) do
      {on_refusal, rest} = CallAdapter.pop_on_refusal(settings)

      case {module.init(rest), CallAdapter.on_refusal_errors(on_refusal)} do
        {{:ok, opts}, []} -> {:ok, opts}
        {{:ok, _opts}, errors} -> {:error, errors}
        {{:error, errors}, more} -> {:error, List.wrap(errors) ++ more}
      end
    else
      module.init(settings)
    end
  end

  @doc "A refusing plugin's `load/1`: `init/2`, in `load/1`'s form."
  @spec load(module(), term()) :: {:ok, term(), [map()]} | {:error, [String.t()]}
  def load(module, settings), do: Plugin.load_via_init(init(module, settings))

  @doc """
  The phases the step needs, from its signature (that of empty settings
  when `extras` is nil, as `run/6` takes it): the request head for a step
  that holds.
  """
  @spec requirements(module(), term(), extras()) :: [atom()]
  def requirements(module, _opts, extras) do
    if holds?(module),
      do: [:request],
      else: Signature.requirements((extras || extras(module, %{})).signature)
  end

  @doc """
  A boolean answer of the step (`exchange?`, `neutral?`, `follows?`,
  `keeps_request_body?`, `any_phase?`, `stoppable?`, …). The signature
  answers `neutral?`, `follows?` and `keeps_request_body?`, which a plugin
  cannot override; its trait options answer `any_phase?`,
  `body_required?`, `stoppable?`, `run_in_task?`, `body_handles?`,
  `writes_url?` and `tenant_vars?` (`use AlterneraProxy.Plugin, stoppable:
  true`); and `exchange?` is the signature's or the `exchange: true`
  option. Any other name is false.
  """
  @spec flag(module(), atom(), term(), extras()) :: boolean()
  def flag(module, name, _opts, extras) do
    cond do
      name == :exchange? ->
        trait?(module, :exchange?) or
          (match?(%{signature: _}, extras) and Signature.exchange?(extras.signature))

      name in @signature_flags ->
        match?(%{signature: _}, extras) and apply(Signature, name, [extras.signature]) == true

      name in @trait_flags ->
        trait?(module, name)

      true ->
        false
    end
  end

  defp trait?(module, name), do: Map.get(Map.get(module.__call__(), :traits, %{}), name) == true

  @doc "Runs the step in `phase`: a head or a body, its opts, its extras, its context."
  @spec run(module(), atom(), term(), term(), extras(), map()) :: term()
  def run(module, phase, arg, opts, extras, context) do
    extras = extras || extras(module, %{})

    if phase in [:request, :response],
      do: CallAdapter.head(module, arg, opts, extras, context),
      else: CallAdapter.body(module, arg, opts, extras, context)
  end

  @doc "Gives back what a step held (`Plugin.Provisional.Hold`), through its `leave/3`."
  @spec release(module(), term(), term(), map()) :: :ok | {:ok, map()} | tuple()
  def release(module, held, outcome, context),
    do: CallAdapter.release(module, held, outcome, context)
end
