defmodule AlterneraProxy.Plugin.CallAdapter do
  @moduledoc """
  The plugin model: one callback, `call(inputs, opts, context)`, inputs in
  and writes out, and `leave/3` for a plugin whose step holds something for
  the rest of the exchange. The host runs a step through `Plugin.Shape`,
  which calls `head/5`, `body/5` and `release/4` here; their results are
  the runner's own (a phase's result, a hold, `{:answer_below_close, …}`).
  The step's opts are the plugin's own, and its `Plugin.Signature` (and
  `on_refusal`) the host's, kept beside them on the step
  (`Plugin.Shape.extras/2`).

  `call/3` answers:

    * `{:ok, writes}` or `{:ok, writes, summary}`: `writes` are `{location,
      value}` pairs the runner writes, held to the tenant's limits; the step
      never returns a changed message;
    * `{:respond, answer, writes}` or `{:respond, answer, writes, summary}`:
      the step answers the exchange. A holding plugin's answer (a cache hit)
      lands below its Close, as a stack unwinds, and writes nothing;
    * `{:hold, state}` or `{:hold, state, summary}`, for a plugin that
      defines `leave/3`: the rest of the exchange runs inside the step, and
      `leave/3` gets `state` back exactly once with how the exchange ended
      (`t:Provisional.Hold.outcome/0`), at the step's Close in After;
    * `{:refuse, type, message, retry_in_ms}`, for a plugin that declares
      `refuses: %{type => status}`: the step refuses the exchange with that
      status;
    * what a phase may answer besides: `{:skip, reason}`, `{:return,
      value}`, a failure.

  What the adapter does so that the plugin does not:

    * the phase follows from the signature (`Plugin.Signature`), and a
      holding plugin runs in the request head, on the request side;
    * a plugin with `refuses:` takes an `on_refusal` setting, popped before
      its `init/1` sees the settings (`Plugin.Shape.init/2`): `"fail"` (the
      default) fails the step with the refusal, `"skip_to_after"` answers
      with it and skips to After below the step's Close; `raises/1` follows;
    * with `previews: :skip` (the default), a dry run or a pipeline test does
      not call a holding plugin's `call/3`: its traffic is not the
      partner's, so the step holds nothing and `leave/3` is not called; with
      `previews: :enter` (a cache's, which reads in a preview but writes
      nothing), `call/3` runs and reads `context.dry_run?` and
      `context.test_run?` itself. Either way a preview of an exchange the
      step refused refuses it again from the recording;
    * a holding plugin's context carries `owner` (`Hold.owner/1`) and
      `time_left_ms`.

  `enter_all/2` and `leave_all/3` are the container form: the same holding
  plugins, entered around each outbound call.
  """

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Provisional.Hold
  alias AlterneraProxy.Plugin.Shape
  alias AlterneraProxy.Plugin.Signature

  @on_refusal ~w(fail skip_to_after)

  @doc "What a step that refuses does with a refusal: fail, or skip to After."
  @spec on_refusal_values() :: [String.t()]
  def on_refusal_values, do: @on_refusal

  @doc false
  # The settings without `on_refusal`, with string keys, and the value.
  def pop_on_refusal(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.pop("on_refusal", "fail")
  end

  # No settings are empty settings, here and not in the plugin: a plugin's
  # own `init(nil) -> init(%{})` would call the wrapped `init/1` again.
  def pop_on_refusal(nil), do: {"fail", %{}}
  def pop_on_refusal(settings), do: {"fail", settings}

  @doc false
  def on_refusal_errors(value) when value in @on_refusal, do: []

  def on_refusal_errors(_value),
    do: ["on_refusal is #{Enum.map_join(@on_refusal, " or ", &inspect/1)}"]

  ## A step

  @doc false
  def head(module, message, opts, extras, context) do
    if module.__call__().holds?,
      do: hold(module, message, opts, extras, context),
      else: head_call(module, message, opts, extras, context)
  end

  defp head_call(module, message, opts, extras, context) do
    inputs = Inputs.new(Map.get(context, :view), extras.signature)

    case module.call(inputs, opts, context) do
      {:ok, writes} ->
        Inputs.check_writes!(inputs, writes)
        {:cont, message, %{writes: writes}}

      {:ok, writes, summary} ->
        Inputs.check_writes!(inputs, writes)
        {:cont, message, %{summary: summary, writes: writes}}

      other ->
        common(module, inputs, other, extras)
    end
  end

  @doc false
  def body(module, body, opts, extras, context) do
    inputs = Inputs.new(Map.get(context, :view), extras.signature)

    case module.call(inputs, opts, context) do
      {:ok, writes} ->
        Inputs.check_writes!(inputs, writes)
        {:ok, body, %{}, %{writes: writes}}

      {:ok, writes, summary} ->
        Inputs.check_writes!(inputs, writes)
        {:ok, body, summary, %{writes: writes}}

      other ->
        common(module, inputs, other, extras)
    end
  end

  # What a step answers the same way in a head and a body phase.
  defp common(module, inputs, result, extras) do
    case result do
      {:respond, answer, writes} ->
        Inputs.check_writes!(inputs, writes)
        {:respond, answer, %{writes: writes}}

      {:respond, answer, writes, %{} = summary} ->
        Inputs.check_writes!(inputs, writes)
        {:respond, answer, %{summary: summary, writes: writes}}

      {:refuse, type, message, retry_in_ms} ->
        refusal(module, extras, type, message, retry_in_ms)

      other ->
        other
    end
  end

  defp refusal(module, extras, type, message, retry_in_ms) do
    refuses = module.__call__().refuses

    if is_map_key(refuses, type),
      do: refused(refuses, Map.get(extras, :on_refusal, "fail"), type, message, retry_in_ms),
      else: {:refuse, type, message, retry_in_ms}
  end

  # A holding step, in the request head.
  defp hold(module, message, opts, extras, context) do
    meta = module.__call__()
    preview? = Map.get(context, :dry_run?) == true or Hold.test_run?(context)
    call? = not preview? or meta.previews == :enter
    on_refusal = Map.get(extras, :on_refusal, "fail")

    case {call?, preview? and Hold.recorded_refusal(context)} do
      {_call?, %{"type" => type} = recorded} when is_map_key(meta.refuses, type) ->
        text = Map.get(recorded, "message") || "#{type} when the exchange was recorded"
        refused(meta.refuses, on_refusal, type, text, Map.get(recorded, "retry_after_ms"))

      {false, _none} ->
        {:hold, :none, %{entered: false}}

      {true, _none} ->
        context =
          context
          |> Map.put(:owner, Hold.owner(context))
          |> Map.put_new(:time_left_ms, 10_000)

        inputs = Inputs.new(Map.get(context, :view), extras.signature)

        case module.call(inputs, opts, context) do
          {:hold, state} ->
            {:hold, {:entered, state}, %{}}

          {:hold, state, %{} = summary} ->
            {:hold, {:entered, state}, summary}

          {:ok, writes} ->
            Inputs.check_writes!(inputs, writes)
            {:cont, message, %{writes: writes}}

          {:ok, writes, summary} ->
            Inputs.check_writes!(inputs, writes)
            {:cont, message, %{summary: summary, writes: writes}}

          {:respond, answer, []} ->
            {:answer_below_close, answer, %{}}

          {:respond, answer, [], %{} = summary} ->
            {:answer_below_close, answer, summary}

          {:respond, _answer, _writes} ->
            written_answer()

          {:respond, _answer, _writes, _summary} ->
            written_answer()

          {:refuse, type, text, retry_in_ms} when is_map_key(meta.refuses, type) ->
            refused(meta.refuses, on_refusal, type, text, retry_in_ms)

          other ->
            other
        end
    end
  end

  defp written_answer,
    do:
      {:error, "invalid_result",
       "a holding step's answer lands below its Close and writes nothing"}

  defp refused(refuses, "skip_to_after", type, message, retry_in_ms),
    do: {:skip_to_after, type, message, refusal_answer(refuses, type, retry_in_ms)}

  defp refused(refuses, _fail, type, message, retry_in_ms),
    do: {:error, type, message, refusal_answer(refuses, type, retry_in_ms)}

  defp refusal_answer(refuses, type, retry_in_ms),
    do: %{status: Map.fetch!(refuses, type), retry_after_ms: retry_in_ms}

  @doc false
  def release(module, {:entered, state}, outcome, context),
    do: module.leave(state, outcome, context)

  def release(_module, :none, _outcome, _context), do: :ok

  ## The container form

  @doc """
  The container form, per outbound call: calls every holding `{module,
  opts}` around a call, ordered by its `exchange_opener/0` rank (a breaker
  before a throttle, so an open circuit refuses before a turn is spent), in
  the time left, with `per_call?: true` in the context. `{:ok, entered}`,
  which `leave_all/3` must follow, or the first refusal with its answer
  (`%{status, retry_after_ms}`, the status the refusing plugin's `refuses:`
  gives its type), after the ones entered before it left with `:not_sent`,
  innermost first, as a stack unwinds. A plugin that answers `{:ok, _}`
  holds nothing for the call.
  """
  @spec enter_all([{module(), term()}], map()) ::
          {:ok, [{module(), term()}]}
          | {:error, String.t(), String.t(),
             %{status: 100..599, retry_after_ms: pos_integer() | nil}}
  def enter_all([], _context), do: {:ok, []}

  def enter_all(wrappers, context) do
    deadline = System.monotonic_time(:millisecond) + Map.get(context, :time_left_ms, 10_000)
    context = context |> Map.put(:owner, Hold.owner(context)) |> Map.put(:per_call?, true)
    inputs = Inputs.new(nil, %Signature{})

    wrappers
    |> Enum.sort_by(fn {module, _opts} -> rank(module) end)
    |> Enum.reduce_while({:ok, []}, fn {module, opts}, {:ok, entered} ->
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      case module.call(inputs, opts, Map.put(context, :time_left_ms, left)) do
        {:hold, state} ->
          {:cont, {:ok, [{module, state} | entered]}}

        {:hold, state, _summary} ->
          {:cont, {:ok, [{module, state} | entered]}}

        {:ok, _writes} ->
          {:cont, {:ok, entered}}

        {:ok, _writes, _summary} ->
          {:cont, {:ok, entered}}

        {:refuse, type, message, retry_in_ms} ->
          leave_all(entered, :not_sent, context)
          answer = refusal_answer(module.__call__().refuses, type, retry_in_ms)
          {:halt, {:error, type, message, answer}}

        other ->
          leave_all(entered, :not_sent, context)
          {:halt, other}
      end
    end)
  end

  @doc "Gives back what `enter_all/2` entered, innermost first, with the call's outcome."
  @spec leave_all([{module(), term()}], Hold.outcome(), map()) :: :ok
  def leave_all(entered, outcome, context) do
    Enum.each(entered, fn {module, state} -> module.leave(state, outcome, context) end)
  end

  defp rank(module) do
    if function_exported?(module, :exchange_opener, 0),
      do: Map.get(module.exchange_opener(), :rank, 100),
      else: 100
  end

  ## What `use AlterneraProxy.Plugin` brings a plugin

  @doc false
  def raises(_refuses, %{"on_refusal" => "skip_to_after"}), do: []
  def raises(refuses, _settings), do: refuses |> Map.keys() |> Enum.sort()

  # What the adapter defines; a plugin may not define it itself.
  @doc false
  def generated(%{holds?: holds?, refuses: refuses}) do
    [{:templates, 1}, {:exchange_templates, 1}, {:writes, 2}, {:secret_references?, 1}] ++
      if(refuses == %{}, do: [], else: [{:raises, 1}, {:load, 1}]) ++
      if holds?, do: [{:sides, 0}], else: []
  end

  # What a `call/3` plugin may not define: the shape answers it
  # (`Plugin.Shape`), or it takes opts and the shape's answer needs more.
  @doc false
  def refused do
    [
      {:request, 3},
      {:response, 3},
      {:request_body, 3},
      {:response_body, 3},
      {:release, 3},
      {:enter, 3},
      {:requirements, 1},
      {:exchange?, 1},
      {:neutral?, 1},
      {:follows?, 1},
      {:keeps_request_body?, 1},
      {:stoppable?, 1},
      {:any_phase?, 1},
      {:body_required?, 1},
      {:run_in_task?, 1},
      {:body_handles?, 1},
      {:streams?, 1},
      {:calls, 1}
    ]
  end

  @doc false
  def definitions(%{refuses: refuses, holds?: holds?} = meta, directional?) do
    quote do
      @doc false
      def __call__, do: unquote(Macro.escape(meta))

      @impl AlterneraProxy.Plugin
      def templates(settings),
        do: Signature.templates(__signature__(settings))

      @impl AlterneraProxy.Plugin
      def exchange_templates(settings),
        do: Signature.exchange_templates(__signature__(settings))

      @doc false
      def writes(settings, _direction),
        do: Signature.parts(__signature__(settings))

      @doc false
      def secret_references?(_settings), do: false

      @doc false
      def __signature__(settings),
        do:
          Signature.derive(
            settings_schema(),
            settings,
            unquote(directional?)
          )

      unquote(
        if refuses != %{} do
          quote do
            @impl AlterneraProxy.Plugin
            def raises(settings),
              do:
                CallAdapter.raises(
                  unquote(Macro.escape(refuses)),
                  settings
                )

            @impl AlterneraProxy.Plugin
            def load(settings), do: Shape.load(__MODULE__, settings)
          end
        end
      )

      unquote(
        if holds? do
          quote do
            @impl AlterneraProxy.Plugin
            def sides, do: [:request]
          end
        end
      )
    end
  end
end
