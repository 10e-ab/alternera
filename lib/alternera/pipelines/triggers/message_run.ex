defmodule Alternera.Pipelines.Triggers.MessageRun do
  @moduledoc """
  One run of a source trigger (`Pipelines.Trigger`, `mode: :source`)
  for one message its source delivered.

  The run is a `Triggers.Run`, made the same way and bounded the same
  way, with four differences:

  - the run's request is a `POST` whose body is the message's body, with
    `content-type: application/json` when the body parses as a JSON object
    or array, `text/plain; charset=utf-8` when it is other UTF-8 text, else
    `application/octet-stream`. With `record_runs`, the recorded exchange
    holds the body as a proxied request's would. The pipeline reads it as
    any request body (a request body location), held
    to the pipeline's body limit like any other: one over it is answered
    413, which the verdict rejects. No pipeline the run reaches bypasses
    a body it cannot take, whatever its `over_limit`: the pipeline's own
    and the ones it calls fail their body steps instead, and neither a
    step's `continue` policy nor a catch or the pipeline's On error that
    continues, returns or answers 2xx or 3xx carries the run past such a
    failure
    (`body_too_large`, `body_unavailable`, and `memory_limit` in a body
    phase). A skipped step would otherwise let the run answer 2xx, and
    the verdict delete a message nothing processed;
  - the pipeline gets the rest of the message as its call input `message`,
    over the trigger's own `inputs` (`CallHarness.message_caller/4`):
    `id`, `json` (the body parsed, when it is a JSON object or array),
    `attributes`, `receive_count` and `sent_at` (ISO 8601, or null).
    Never its body and never its handle;
  - the exchange is recorded under the trigger's URL with the message id
    as one more segment, so Executions' triggered filter takes it;
  - a `traceparent` among the message's attributes puts the run in that
    trace; without one the run starts its own.

  The result is `Run.result/0` with the answer's `status` (nil when none
  came), its `retry_after_ms` (its `Retry-After`, whatever the status),
  and the message's `message_id` and `receive_count`, which the verdict
  (`Triggers.Verdict`) and the last runs read. A run is `:done` only on a
  2xx answer; any other is `:failed`.

  The input is held to the size a variable may have in the tenant
  (`body_inspect_max_bytes`, at least the shipped floor), as every call
  input is. `json` is left out (null) when the input with it would be
  larger, logged: the body is still the request's. An input larger than
  that even without `json` (attributes the source should never deliver),
  or one that does not encode as JSON, fails at once, without an
  exchange, marked `unfit`, with an error that names the cause: every
  delivery would fail the same way, so the verdict rejects it rather than
  retrying it, and the cause is in the trigger's last runs.

  So does a message whose input does not match the schema the pipeline
  declares for its `message` parameter (a `json` parameter's `schema`,
  read as the run reads it): it is `unfit`, refused before the call, with
  the mismatch as its error. A schema that could not be read is the
  pipeline's fault, not the message's: binding fails the run with
  `input_error`, and the message is retried. So is one passed without
  `json` for its size, whose fit the run does not judge: binding does.
  The body is not part of the input: a pipeline checks it as any request
  body (a Validate step, whose 400 the verdict rejects).
  """

  require Logger

  alias Alternera.Pipelines.CallHarness
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Run
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Outbound
  alias Alternera.Plugin.Provisional.Source
  alias Alternera.Proxy.TraceContext
  alias Alternera.Settings

  @type result :: %{
          required(:outcome) => :done | :failed,
          required(:at) => DateTime.t(),
          required(:duration_ms) => non_neg_integer(),
          required(:error) => String.t() | nil,
          required(:exchange_id) => String.t() | nil,
          required(:status) => 100..599 | nil,
          required(:retry_after_ms) => non_neg_integer() | nil,
          required(:message_id) => String.t(),
          required(:receive_count) => pos_integer() | nil,
          required(:unfit) => boolean(),
          # Set by `Consumer.message/4`: how long the message was held when run.
          optional(:held_ms) => non_neg_integer()
        }

  @doc "Runs `trigger`'s pipeline once for `message` and says how it went."
  @spec run(Trigger.t(), Source.message()) :: result()
  def run(%Trigger{} = trigger, %{id: id} = message) do
    input = input(message)

    result =
      case fitted(input, trigger.tenant_id) do
        {:ok, fitted} ->
          Run.execute(
            trigger,
            &caller(trigger, fitted, json_dropped?(input, fitted), &1, &2),
            trigger.name
            |> request(message, input)
            |> Map.merge(trace(message))
            # No pipeline of the run bypasses a body it cannot take.
            |> Map.put(:no_bypass, true)
          )

        {:error, error} ->
          Logger.warning(
            "[Triggers.MessageRun] Trigger #{trigger.id} rejects message #{inspect(id)}: #{error}"
          )

          %{
            outcome: :failed,
            at: DateTime.utc_now(),
            duration_ms: 0,
            error: error,
            exchange_id: nil,
            status: nil,
            headers: [],
            unfit: true
          }
      end

    result
    |> Map.put(:outcome, outcome(result))
    |> Map.put(:retry_after_ms, Outbound.retry_after_ms(result.headers))
    |> Map.delete(:headers)
    |> Map.put_new(:unfit, false)
    |> Map.merge(%{message_id: id, receive_count: Map.get(message, :receive_count)})
  end

  # The harness of a run of `prepared` for `message` (the input), or
  # `{:unfit, reason}` when the input does not match the schema the
  # pipeline declares for its `message` parameter: every delivery of the
  # message would fail binding it the same way. Not when `json` was left
  # out for its size (`json_dropped?`): that is the cap's doing, not the
  # message's, so binding decides and a failure is retried, as is one
  # whose schema could not be read.
  defp caller(trigger, message, json_dropped?, prepared, opts) do
    case message_mismatch(Map.get(prepared, :parameters), message, json_dropped?) do
      nil ->
        CallHarness.message_caller(prepared, trigger.inputs, message, opts)

      summary ->
        reason = "the message does not match the schema of the input message: #{summary}"

        Logger.warning(
          "[Triggers.MessageRun] Trigger #{trigger.id} rejects message " <>
            "#{inspect(message["id"])}: #{reason}"
        )

        {:unfit, reason}
    end
  end

  defp message_mismatch(_parameters, _message, true), do: nil

  defp message_mismatch(parameters, message, false) do
    case Declarations.input_parameter(parameters, "message") do
      nil -> nil
      parameter -> Declarations.schema_mismatch(parameter, message)
    end
  end

  defp json_dropped?(input, fitted), do: input["json"] != nil and fitted["json"] == nil

  @doc """
  The run's request for `message` of the trigger named `name`, as
  `Run.execute/3` takes it: a `POST` to `url/2` with the message's body,
  typed JSON when `input`'s `json` holds it parsed, else text when it is
  UTF-8, else `application/octet-stream`.
  """
  @spec request(String.t(), Source.message(), map()) :: map()
  def request(name, %{id: id, body: body}, input) do
    type =
      cond do
        input["json"] != nil -> "application/json"
        String.valid?(body) -> "text/plain; charset=utf-8"
        true -> "application/octet-stream"
      end

    %{url: url(name, id), method: "POST", headers: [{"content-type", type}], body: body}
  end

  @doc """
  The URL a run of the trigger named `name` for the message `id` is
  recorded under: `Run.url/1` and the id, percent-encoded.
  """
  @spec url(String.t(), String.t()) :: String.t()
  def url(name, id),
    do: Run.url(name) <> "/" <> URI.encode(to_string(id), &URI.char_unreserved?/1)

  @doc "What the pipeline gets as its input `message`: all but the body and the handle."
  @spec input(Source.message()) :: map()
  def input(message) do
    %{
      "id" => message.id,
      "json" => json(message.body),
      "attributes" => Map.get(message, :attributes) || %{},
      "receive_count" => Map.get(message, :receive_count),
      "sent_at" => sent_at(Map.get(message, :sent_at))
    }
  end

  defp json(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, value} when is_map(value) or is_list(value) -> value
      _other -> nil
    end
  end

  defp json(_body), do: nil

  defp sent_at(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp sent_at(_none), do: nil

  # A run is done only when the pipeline answered 2xx: what the verdict
  # acks. `Run` counts an empty answer as empty, which a message's run has
  # no use for.
  defp outcome(%{status: status}) when status in 200..299, do: :done
  defp outcome(_result), do: :failed

  # The input as it fits the tenant's cap on a variable: whole, else
  # without `json` (the body parsed; the request still carries the body),
  # else not at all.
  defp fitted(input, tenant_id) do
    cap = max_bytes(tenant_id)

    case encoded_size(input) do
      {:ok, bytes} when bytes <= cap ->
        {:ok, input}

      {:ok, bytes} when is_map(input) and not is_nil(:erlang.map_get("json", input)) ->
        without = Map.put(input, "json", nil)

        case encoded_size(without) do
          {:ok, smaller} when smaller <= cap ->
            Logger.warning(
              "[Triggers.MessageRun] Message #{inspect(input["id"])} is #{bytes} bytes as the " <>
                "input message with its json, over #{cap}: passed without json, the body as the request's"
            )

            {:ok, without}

          _too_large ->
            too_large(bytes, cap)
        end

      {:ok, bytes} ->
        too_large(bytes, cap)

      {:error, error} ->
        {:error, "the message cannot be passed as the input message: #{inspect(error)}"}
    end
  end

  defp encoded_size(input) do
    case Jason.encode(input) do
      {:ok, json} -> {:ok, byte_size(json)}
      {:error, error} -> {:error, error}
    end
  end

  defp too_large(bytes, cap),
    do:
      {:error,
       "the message is #{bytes} bytes as the input message, over the " <>
         "#{cap} a variable may hold in the tenant (body_inspect_max_bytes)"}

  # As `Runner` caps a call's inputs.
  defp max_bytes(tenant_id),
    do: max(Settings.get_body_inspect_max_bytes(tenant_id), Location.max_var_bytes())

  # A `traceparent` among the attributes puts the run in that trace. The
  # sender wrote it, so it makes the run no simulation's own.
  defp trace(message) do
    headers =
      for {name, value} <- Map.get(message, :attributes) || %{},
          is_binary(name) and is_binary(value),
          do: {String.downcase(name), value}

    case TraceContext.parse_traceparent(headers) do
      {:ok, %{trace_id: trace_id, flags: flags}} ->
        %{
          trace_id: trace_id,
          trace_flags: flags,
          tracestate: TraceContext.tracestate(headers),
          outside_trace: true
        }

      _none_or_invalid ->
        %{}
    end
  end
end
