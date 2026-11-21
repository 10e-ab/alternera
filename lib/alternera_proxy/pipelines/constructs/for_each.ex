defmodule AlterneraProxy.Pipelines.Constructs.ForEach do
  @moduledoc """
  Runs another pipeline of the tenant, or steps of its own, once for every
  element of a JSON array. A node of its own type, its settings under
  `"settings"`:

      %{"id" => "orders", "type" => "for_each", "settings" => settings}

  with settings

      %{"pipeline_id" => "0192…",
        "each" => %{"in" => "vars", "name" => "orders"},
        "inputs" => [%{"name" => "customer", "value" => "${path.id}"}],
        "on_item_error" => "stop",
        "on_empty" => "run",
        "max_items" => 100,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "parts"}}]}

  `each` is a location (`Plugin.Location`) that reads a list, or text that
  holds a JSON array; anything else fails with `invalid_items`, and more
  than `max_items` elements (default 100, at most 1000) fails with
  `too_many_items`, before the first iteration. `on_empty` says what an
  empty array, or a location that reads nothing (blank text and a JSON
  `null` count as nothing), does: `run` (the default)
  runs no iteration and gives an empty list as the results; `skip` skips
  the step, so its To rows write nothing; `fail` fails it with `no_items`.
  In a preview, where a step that reaches outside only says what it would
  call and gives no output, a location that reads nothing skips the step
  instead of failing it. Saving warns about a loop over a variable no
  step before it writes, unless it fails on no elements
  (`Pipelines.FlowCheck`). The runner runs the loop
  itself (`Pipelines.Runner`'s `for_each`; this module is a construct,
  `Pipelines.Construct`), one element after the other, in the one
  phase the step runs in: the phase of the step's side, or its body phase
  when `each` or an input reads that body.

  Each iteration is a call like a script's `pipeline.call`, with fresh
  step outputs and variables. The callee reads the element as
  `${input.item}` and its position, from 0, as `${input.index}`, beside
  `inputs`, which are resolved once, before the first iteration. A callee
  that declares parameters gets `item` and `index` only when it declares
  them. The callee sees the caller's message, but what it changes there
  is dropped when the iteration ends, so only the result comes back. An
  iteration cannot answer the exchange: a callee that does fails with
  `invalid_result`.

  The results, in order, are this step's `body` output, kept for later
  steps and written where `targets` says. `on_item_error` says what a
  failed iteration does: `stop` (the default) fails the step with the
  iteration's error; `collect` goes on, leaves null in the failed
  element's place and adds `%{"index", "type", "message"}` to the `errors`
  output. A spent time limit always stops the loop.

  The loop runs on the caller's budget, and within the step's timeout,
  checked before every iteration. A step that went through its elements
  records the first 20 iterations and every failed one under `calls`, each
  with the element's position in its summary as `item`; a step that failed
  records its error, which names the element, as a failed Call step does.

  A callee runs in the loop's one phase: the steps of that phase, and those
  that run in any (Return, Fail, Respond, and the steps that read no body
  and write only variables). A head-phase loop therefore does not run the
  callee's body steps, nor a body-phase loop its head steps. A Choice or a
  cache container that would wait for the body (one after a Call or a body
  step; a key that reads the body) is decided in the loop's phase too.

  A loop with `"steps"` beside its settings, and no `pipeline_id`, runs
  those steps instead of a pipeline: they are its callee, prepared as a
  pipeline of their own (`Runner.with_inline_callee/4`), and having them
  is what makes it inline; there is no flag. Both, or an empty list, are
  refused (`Pipelines.FlowCheck`).
  """

  use AlterneraProxy.Pipelines.Construct,
    id: "for_each",
    docs: "for_each/docs/user.md",
    directional: true,
    name: "For each",
    description:
      "Runs another pipeline once for every element of a JSON array, one after the other, and collects the results."

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Targets

  @keys ~w(pipeline_id pipeline_name each inputs targets target direction on_item_error on_empty max_items)
  @default_max_items 100
  @max_items 1000
  @on_item_error ~w(stop collect)
  @on_empty ~w(run skip fail)

  @doc "The most elements a step may take."
  @spec max_items() :: pos_integer()
  def max_items, do: @max_items

  @doc "The most elements a step takes when its settings do not say."
  @spec default_max_items() :: pos_integer()
  def default_max_items, do: @default_max_items

  @impl true
  def exchange_templates(settings) when is_map(settings),
    do: CallInputs.exchange_templates(Map.get(settings, "inputs"))

  def exchange_templates(_settings), do: []

  @doc """
  Its input values take the tenant's variables and secrets, as a Call
  step's do: each iteration runs in the exchange the step runs in.
  """
  @spec templates(map()) :: [{String.t(), :plain | :secret}]
  def templates(settings) when is_map(settings),
    do: CallInputs.var_templates(Map.get(settings, "inputs"), :secret)

  def templates(_settings), do: []

  @impl true
  def outputs do
    [
      %{
        name: "body",
        label: "Results",
        description: "What each iteration returned, in order; null for a failed one",
        kind: :body,
        keyed?: false,
        default?: true
      },
      %{
        name: "errors",
        label: "Errors",
        description:
          "The failed iterations, with on_item_error collect: each an index, a type and a message",
        kind: :value,
        keyed?: false,
        default?: false
      }
    ]
  end

  # Settings without a pipeline are an inline loop's: its steps are the
  # node's (`Pipelines.Node`), and the save check says when it holds none.
  @impl true
  def init(%{"pipeline_id" => id} = settings) when is_binary(id) do
    case String.trim(id) do
      "" -> {:error, ["a for each names the pipeline it runs (pipeline_id)"]}
      id -> load(id, settings)
    end
  end

  def init(%{"pipeline_id" => _other}),
    do: {:error, ["a for each names the pipeline it runs (pipeline_id)"]}

  def init(%{} = settings), do: load(nil, settings)

  def init(_settings), do: {:error, ["For each settings must be an object"]}

  defp load(id, settings) do
    {direction, access} = direction(Map.get(settings, "direction"))

    with [] <- Map.keys(settings) -- @keys,
         {:ok, each} <- each(Map.get(settings, "each"), access),
         {:ok, inputs} <- inputs(Map.get(settings, "inputs"), access),
         {:ok, on_item_error} <- on_item_error(Map.get(settings, "on_item_error", "stop")),
         {:ok, on_empty} <- on_empty(Map.get(settings, "on_empty", "run")),
         {:ok, max_items} <- max_items(Map.get(settings, "max_items", @default_max_items)),
         {:ok, targets} <- targets(settings, access) do
      {:ok,
       %{
         pipeline_id: id,
         each: each,
         inputs: inputs,
         targets: targets,
         on_item_error: on_item_error,
         on_empty: on_empty,
         max_items: max_items,
         direction: direction,
         answer?: access == :answer
       }}
    else
      [_ | _] = unknown ->
        {:error, ["unknown For each setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"]}

      {:error, message} ->
        {:error, [message]}
    end
  end

  # `answer` (an Implementation of own steps) runs as a request step.
  defp direction("response"), do: {:response, :response}
  defp direction("answer"), do: {:request, :answer}
  defp direction(_request), do: {:request, :request}

  # A refusal of the Each location names it (`For each: each: …`), so the
  # editor shows it at the Each picker (`LocationPicker.role_of_error/1`).
  defp each(nil, _access), do: {:error, "For each: each: name the array it runs over"}

  defp each(each, access) do
    case CallInputs.parse([%{"name" => CallInputs.each_input(), "from" => each}], access) do
      {:ok, [input]} -> {:ok, input}
      {:error, message} -> {:error, "For each: each: " <> strip_row(message)}
    end
  end

  defp strip_row(message),
    do: String.replace_prefix(message, "input 1: #{CallInputs.each_input()}: ", "")

  # A refusal of an input or a To row carries the plugin's name, as every
  # plugin's does, and an input's names its row, so the editor shows it
  # there (`Plugin.RowError`).
  defp inputs(inputs, access) do
    case CallInputs.parse(inputs, access) do
      {:ok, parsed} ->
        reserved = [CallInputs.each_input() | CallInputs.reserved_for_each()]

        case Enum.find_index(parsed, &(&1.name in reserved)) do
          nil ->
            {:ok, parsed}

          at ->
            {:error, "For each: input #{at + 1}: every iteration sets item and index itself"}
        end

      {:error, message} ->
        {:error, "For each: " <> message}
    end
  end

  defp on_item_error(value) when value in @on_item_error,
    do: {:ok, String.to_existing_atom(value)}

  defp on_item_error(value),
    do: {:error, "For each: on_item_error is stop or collect, not #{inspect(value)}"}

  defp on_empty(value) when value in @on_empty, do: {:ok, String.to_existing_atom(value)}

  defp on_empty(value),
    do: {:error, "For each: on_empty is run, skip or fail, not #{inspect(value)}"}

  defp max_items(value) when is_integer(value) and value in 1..@max_items, do: {:ok, value}

  defp max_items(_value),
    do: {:error, "For each: max_items is a whole number from 1 to #{@max_items}"}

  defp targets(settings, access) do
    case Targets.parse(Map.take(settings, ["targets", "target"]), outputs(), access) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "For each: " <> message}
    end
  end

  # The phase of its side, or that side's body phase when the step reads
  # that body: a loop runs in one phase.
  @impl true
  def requirements(%{direction: direction} = opts) do
    own = own_body(direction)
    if own in bodies(opts), do: [own], else: [direction]
  end

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  defp bodies(opts) do
    [opts.each | opts.inputs]
    |> Enum.flat_map(fn
      %{from: from} -> [Location.body(from)]
      _template -> []
    end)
    |> Enum.reject(&is_nil/1)
  end

  # What changes the callee makes to the message are dropped, so a step
  # that reads no body and writes only variables can run in either phase.
  @impl true
  def neutral?(%{direction: direction} = opts) do
    requirements(opts) == [direction] and
      Enum.all?(opts.targets, &match?(%{to: %{in: :vars}}, &1))
  end

  # One that reads a step output or a variable runs after the body step before it
  # (`Plugin.Signature.follows?/1`), as a Request step does.
  @impl true
  def follows?(%{direction: direction} = opts) do
    reads_steps?(opts) and
      (neutral?(opts) or
         (requirements(opts) == [direction] and opts.answer? and
            Enum.all?(opts.targets, &Location.answer_write?(&1.to))))
  end

  defp reads_steps?(opts) do
    Enum.any?([opts.each | opts.inputs], fn
      %{from: %{in: kind}} when kind in [:steps, :vars] -> true
      %{value: value} -> String.contains?(value, "${steps.") or String.contains?(value, "${var.")
      _other -> false
    end)
  end

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def keeps_request_body?(%{direction: :response} = opts), do: :request_body in bodies(opts)
  def keeps_request_body?(_opts), do: false

  @impl true
  def stoppable?(_opts), do: true

  @impl true
  def calls(%{pipeline_id: nil}), do: []
  def calls(%{pipeline_id: id}), do: [id]

  @impl true
  def phases, do: [:request, :request_body, :response, :response_body]

  @impl true
  def sides, do: [:request, :response, :on_error]

  @impl true
  def editor, do: {:builtin, :call}

  @impl true
  def settings_schema do
    [
      %{
        key: "pipeline_id",
        type: :string,
        required: true,
        description: "The id of the pipeline to run for each element (one of the same tenant)."
      },
      Location.schema_field(
        "each",
        "The array to run over: a list, or text holding a JSON array."
      ),
      %{
        key: "inputs",
        type: :list,
        required: false,
        description:
          "More inputs for the called pipeline, resolved once before the first iteration: each an object with a `name` and either a `value` (a template) or `from` (a location). `item` and `index` are set by every iteration.",
        item: %{
          fields: [
            %{
              key: "name",
              type: :string,
              required: true,
              description: "The input's name: a letter or _ first, then letters, digits and _."
            },
            %{
              key: "value",
              type: :string,
              required: false,
              description:
                "A template resolved in this pipeline, instead of `from`. Text: a boolean parameter takes true or false and a number one 3 or 1.5, written without quotes and converted when the call runs (a JSON true, false or number is stored as that text; a constant the parameter's type cannot convert is refused)."
            },
            Location.schema_field(
              "from",
              "A place of this exchange read, instead of `value`.",
              false
            ),
            %{
              key: "omit_empty",
              type: :boolean,
              required: false,
              description:
                "Don't pass when empty: true passes nothing when the value is empty text, so the called pipeline's default applies (default false: an empty text is a value)."
            }
          ]
        }
      },
      %{
        key: "on_item_error",
        type: :enum,
        required: false,
        values: @on_item_error,
        description:
          "What a failed iteration does: `stop` fails the step (the default); `collect` goes on, with null in the results and an entry in the `errors` output."
      },
      %{
        key: "on_empty",
        type: :enum,
        required: false,
        values: @on_empty,
        description:
          "What an empty array, or an `each` that reads nothing, does: `run` runs no iteration and gives an empty list (the default); `skip` skips the step, so its To rows write nothing; `fail` fails it with `no_items`."
      },
      %{
        key: "max_items",
        type: :integer,
        range: {1, @max_items},
        required: false,
        description:
          "The most elements the step takes, 1 to #{@max_items} (default #{@default_max_items}); a longer array fails with `too_many_items` before the first iteration."
      },
      Targets.schema_field(outputs(), "Without rows the results are only kept.")
    ]
  end

  @impl true
  def describe(%{"pipeline_name" => name}) when is_binary(name), do: "For each: #{name}"
  def describe(%{"pipeline_id" => id}) when is_binary(id), do: "For each: pipeline #{id}"
  def describe(_settings), do: "For each: its own steps"

  # A called pipeline's errors, which the settings do not show; an inline
  # loop's steps are walked as steps of their own.
  @impl true
  def raises(%{"pipeline_id" => _id} = settings),
    do: ["not_found", "depth_exceeded", "input_error"] ++ no_items(settings) ++ [:others]

  def raises(settings), do: ["input_error" | no_items(settings)]

  defp no_items(%{"on_empty" => "fail"}), do: ["no_items"]
  defp no_items(_settings), do: []
end
