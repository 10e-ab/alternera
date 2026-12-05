defmodule Alternera.Pipelines.Constructs.Call do
  @moduledoc """
  Runs another pipeline of the tenant on the current exchange.

      %{"pipeline_id" => "0192…",
        "inputs" => [%{"name" => "item_number", "value" => "${path.id}"}],
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "part"}}]}

  The runner runs the call itself (`Pipelines.Runner`'s `call_pipeline`;
  this module is a construct, `Pipelines.Construct`): the called
  pipeline's Before, own Implementation steps and After, in that order
  (its Continue or Upstream is skipped), in the direction of the current
  phase, also when the call sits in a catch or On error, on the current
  message and exchange, so what it
  writes (the message, variables) is there for the steps after the call.
  A called step that reads no body and writes only variables
  (`Plugin.Signature.neutral?/1`) runs in the first phase the Call step runs in on
  that side of the exchange, once: a Call reached first in the body phase
  (inside a choice that waits for the body, or after a body step whose
  value its inputs read) runs it there, and the Return, Respond or Fail
  the callee placed on the head with it. The call resolves its inputs where
  it is entered: on the head, unless it follows a body step
  (`Runner.Prepare`'s `call_follows?`). The called pipeline's host
  pattern, conditions, priority, On error and deadline do not apply to a
  call; it runs on the caller's budget, and its
  failures are the calling step's (its error policy, the enclosing try,
  the caller's On error). A disabled or deleted callee fails with
  `not_found`; calls nest at most `Runner.max_call_depth/0` deep, a deeper
  one fails with `depth_exceeded`. Cycles are allowed.

  `inputs` (`Pipelines.CallInputs`) are resolved in the caller before the
  callee runs, each a `value` template or a `from` location; the callee
  reads them as the `input` location, `${input.<name>}` and the `input`
  condition. The callee's result, what its Return step names or else the
  default output of the last step that produced one, is this step's `body`
  output: kept for later steps that read it, and written where its
  `targets` rows say; with none it is only kept. Among an Implementation's
  own steps a row to `response_body` makes the result the response, so an
  endpoint can be one Call step. A JSON result (a map or a list) written as the whole response
  body makes the response `application/json`, unless its Content-Type
  already names JSON. Each call has fresh step outputs; the callee reads none of
  the caller's, and the caller none of the callee's.

  The id is kept, so renaming the callee does not break the call; exports
  carry the callee's name next to it and imports remap it
  (`ExportImport`). Deleting a pipeline another one calls is refused.
  """

  use Alternera.Pipelines.Construct,
    id: "call",
    docs: "call/docs/user.md",
    directional: true,
    name: "Call pipeline",
    description:
      "Runs another pipeline's Before, own Implementation steps and After (its Continue or Upstream is skipped) on the current exchange, in the current phase; its failures are this step's."

  alias Alternera.Pipelines.CallInputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Analysis
  alias Alternera.Plugin.Targets

  @behaviour Alternera.Plugin.Provisional.Analysis

  # Its To rows may write the response; without one it only keeps its outputs.
  @impl Alternera.Plugin.Provisional.Analysis
  def produces_response?(settings), do: Analysis.rows_write_response?(settings)

  @keys ~w(pipeline_id pipeline_name inputs targets target direction)

  @impl true
  def exchange_templates(settings) when is_map(settings),
    do: CallInputs.exchange_templates(Map.get(settings, "inputs"))

  def exchange_templates(_settings), do: []

  @doc """
  Its input values take the tenant's variables and secrets: the callee
  runs in the caller's exchange, so a secret stays a stamped reference
  that only that exchange's upstream write resolves.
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
        label: "Result",
        description:
          "What the called pipeline's Return step names, or else what its last producing step made",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  @impl true
  def init(%{"pipeline_id" => id} = settings) when is_binary(id) do
    access = access(Map.get(settings, "direction"))

    with {:id, id} when id != "" <- {:id, String.trim(id)},
         [] <- Map.keys(settings) -- @keys,
         {:ok, inputs} <- inputs(Map.get(settings, "inputs"), access),
         {:ok, targets} <- targets(settings, access) do
      {:ok, %{pipeline_id: id, inputs: inputs, targets: targets}}
    else
      {:id, ""} ->
        {:error, ["a call names the pipeline it runs (pipeline_id)"]}

      [_ | _] = unknown ->
        {:error, ["unknown Call setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"]}

      {:error, message} ->
        {:error, [message]}
    end
  end

  def init(%{} = _settings), do: {:error, ["a call names the pipeline it runs (pipeline_id)"]}
  def init(_settings), do: {:error, ["Call settings must be an object"]}

  defp access("response"), do: :response
  defp access("answer"), do: :answer
  defp access(_request), do: :request

  # A refusal of an input or a To row carries the plugin's name, as every
  # plugin's does, so the editor shows it at its row (`Plugin.RowError`).
  defp inputs(inputs, access) do
    case CallInputs.parse(inputs, access) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, message} -> {:error, "Call: " <> message}
    end
  end

  defp targets(settings, access) do
    case Targets.parse(Map.take(settings, ["targets", "target"]), outputs(), access) do
      {:ok, rows} -> {:ok, rows}
      {:error, message} -> {:error, "Call: " <> message}
    end
  end

  # Every phase: the callee's steps decide what runs; the runner asks the
  # callee whether a phase is needed (`Runner.needs_phase?/2`).
  @impl true
  def requirements(_opts), do: [:request, :request_body, :response, :response_body]

  @impl true
  def stoppable?(_opts), do: true

  @impl true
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
        description: "The id of the pipeline to run (a pipeline of the same tenant)."
      },
      %{
        key: "inputs",
        type: :list,
        required: false,
        description:
          "The inputs the called pipeline reads (`input`, `${input.<name>}`): each an object with a `name` and either a `value` (a template, resolved here) or `from` (a location of this exchange). When the called pipeline declares parameters, only those names may be passed, and a required one must be.",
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
      Targets.schema_field(
        outputs(),
        "Without rows the result is only kept; among an Implementation's own steps a row to `response_body` makes it the response."
      )
    ]
  end

  @impl true
  def describe(%{"pipeline_name" => name}) when is_binary(name), do: "Calls #{name}"
  def describe(%{"pipeline_id" => id}) when is_binary(id), do: "Calls pipeline #{id}"
  def describe(_settings), do: "Calls a pipeline"

  # And what the called pipeline fails with, which its settings do not show.
  @impl true
  def raises(_settings), do: ["not_found", "depth_exceeded", "input_error", :others]
end
