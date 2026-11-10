defmodule AlterneraProxy.Plugin.Shape do
  @moduledoc """
  What a host asks of a plugin whatever its shape. A plugin is written in
  the plugin model, `call/3` (`Plugin.CallAdapter`), with `leave/3` when its
  step holds something for the rest of the exchange; `:phases`, the phase
  callbacks, is what plugins not yet ported to it still use, and goes once
  none does.

  The step's opts are the plugin's own. What the model needs besides is the
  host's, kept beside them on the step: `extras/2`, from the stored
  settings, gives `%{signature: …}`, with `on_refusal: …` for a plugin that
  declares `refuses:`, `targets: rows` for one whose schema has a To list
  (`Plugin.Targets`), and nil for a plugin of phases. The host passes those
  extras back to `run/6` and the answers below, and `init/2` or the
  plugin's `load/1` checks settings with the model's own keys taken off.
  """

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Targets

  @phases [:request, :request_body, :response, :response_body]
  @signature_flags [:exchange?, :neutral?, :follows?, :keeps_request_body?]
  @trait_flags [
    :any_phase?,
    :body_required?,
    :stoppable?,
    :run_in_task?,
    :body_handles?,
    :writes_url?
  ]

  @type extras ::
          nil
          | %{
              required(:signature) => Signature.t(),
              optional(:on_refusal) => String.t(),
              optional(:targets) => [Targets.row()]
            }

  @doc "The plugin's shape."
  @spec of(module()) :: :phases | :call
  def of(module) do
    if function_exported?(module, :__call__, 0), do: :call, else: :phases
  end

  @doc "Whether the plugin's steps hold something for the rest of the exchange (`leave/3`)."
  @spec holds?(module()) :: boolean()
  def holds?(module), do: of(module) == :call and module.__call__().holds?

  defp refuses?(module), do: of(module) == :call and module.__call__().refuses != %{}

  @doc "The model's data for a step with these stored settings."
  @spec extras(module(), term()) :: extras()
  def extras(module, settings) do
    cond do
      of(module) == :phases ->
        nil

      refuses?(module) ->
        {on_refusal, rest} = CallAdapter.pop_on_refusal(settings)

        %{signature: signature(module, rest), on_refusal: on_refusal}
        |> with_targets(module, rest)

      true ->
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

  @doc "The phases the plugin may run in."
  @spec phases(module()) :: [atom()]
  def phases(module) do
    cond do
      of(module) == :phases -> Enum.filter(@phases, &function_exported?(module, &1, 3))
      holds?(module) -> [:request]
      streams?(module) -> [:request_body, :response_body]
      true -> @phases
    end
  end

  # A streaming plugin (`use AlterneraProxy.Plugin, streams: true`) works on
  # its own body only.
  defp streams?(module), do: of(module) == :call and Map.get(module.__call__(), :streams?, false)

  @doc "Whether the plugin may run in `phase`."
  @spec phase?(module(), atom()) :: boolean()
  def phase?(module, phase), do: phase in phases(module)

  @doc "The phases the step needs, from its signature (or a plugin of phases' opts)."
  @spec requirements(module(), term(), extras()) :: [atom()]
  def requirements(module, opts, extras) do
    cond do
      of(module) == :phases -> module.requirements(opts)
      holds?(module) -> [:request]
      match?(%{signature: _}, extras) -> Signature.requirements(extras.signature)
      true -> []
    end
  end

  @doc """
  A boolean answer of the step (`exchange?`, `neutral?`, `follows?`,
  `keeps_request_body?`, `any_phase?`, `stoppable?`, …). For a `call/3`
  plugin the signature answers `neutral?`, `follows?` and
  `keeps_request_body?`, which a plugin cannot override; its trait options
  answer `any_phase?`, `body_required?`, `stoppable?`, `run_in_task?` and
  `body_handles?` (`use AlterneraProxy.Plugin, stoppable: true`); and
  `exchange?` is the signature's or the `exchange: true` option. A plugin
  of phases answers through its own callback; anything without an answer
  is false.
  """
  @spec flag(module(), atom(), term(), extras()) :: boolean()
  def flag(module, name, opts, extras) do
    case {of(module), extras} do
      {:call, extras} when name == :exchange? ->
        trait?(module, :exchange?) or
          (match?(%{signature: _}, extras) and Signature.exchange?(extras.signature))

      {:call, %{signature: signature}} when name in @signature_flags ->
        apply(Signature, name, [signature]) == true

      {:call, nil} when name in @signature_flags ->
        false

      {:call, _extras} when name in @trait_flags ->
        trait?(module, name)

      _other ->
        function_exported?(module, name, 1) and apply(module, name, [opts]) == true
    end
  end

  defp trait?(module, name), do: Map.get(Map.get(module.__call__(), :traits, %{}), name) == true

  @doc "Runs the step in `phase`: a head or a body, its opts, its extras, its context."
  @spec run(module(), atom(), term(), term(), extras(), map()) :: term()
  def run(module, phase, arg, opts, extras, context) do
    case of(module) do
      :phases ->
        apply(module, phase, [arg, opts, context])

      :call ->
        extras = extras || extras(module, %{})

        if phase in [:request, :response],
          do: CallAdapter.head(module, arg, opts, extras, context),
          else: CallAdapter.body(module, arg, opts, extras, context)
    end
  end

  @doc "Gives back what a step held (`Plugin.Provisional.Hold`)."
  @spec release(module(), term(), term(), map()) :: :ok | {:ok, map()} | tuple()
  def release(module, held, outcome, context) do
    if of(module) == :call,
      do: CallAdapter.release(module, held, outcome, context),
      else: module.release(held, outcome, context)
  end
end
