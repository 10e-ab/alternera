defmodule AlterneraProxy.Pipelines.Schedules.MessageRun do
  @moduledoc """
  One run of a consume schedule (`Pipelines.Schedule`, `mode: :consume`)
  for one message its source delivered.

  The run is a `Schedules.Run`, made the same way and bounded the same
  way, with three differences:

  - the pipeline gets the message as its call input `message`, over the
    schedule's own `inputs` (`CallHarness.message_caller/4`): `id`, `body`,
    `json` (when the body parses as a JSON object or array), `attributes`,
    `receive_count` and `sent_at` (ISO 8601, or null). Never its handle;
  - the exchange is recorded under the schedule's URL with the message id
    as one more segment, so Executions' scheduled filter takes it;
  - a `traceparent` among the message's attributes puts the run in that
    trace; without one the run starts its own.

  The result is `Run.result/0` with the answer's `status` (nil when none
  came), its `retry_after_ms` (its `Retry-After`, whatever the status),
  and the message's `message_id` and `receive_count`, which the verdict
  (`Schedules.Verdict`) and the last runs read. A run is `:done` only on a
  2xx answer; any other is `:failed`.

  `json` is left out (null) when the message with it would be larger as
  an input than a variable may be in the tenant (`body_inspect_max_bytes`,
  at least the shipped floor) and fits without it: it holds the body a
  second time. A message the pipeline could never take, larger than that
  even without `json`, or not encodable as JSON, fails at once, without an
  exchange, marked `unfit`, with an error that names the cause: every
  delivery would fail the same way, so the verdict rejects it rather than
  retrying it, and the cause is in the schedule's last runs.
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules.Run
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Plugin.Provisional.Source
  alias AlterneraProxy.Proxy.TraceContext
  alias AlterneraProxy.Settings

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
          # Set by `Consumer.message/3`: how long the message was held when run.
          optional(:held_ms) => non_neg_integer()
        }

  @doc "Runs `schedule`'s pipeline once for `message` and says how it went."
  @spec run(Schedule.t(), Source.message()) :: result()
  def run(%Schedule{} = schedule, %{id: id} = message) do
    result =
      case fitted(input(message), schedule.tenant_id) do
        {:ok, input} ->
          Run.execute(
            schedule,
            &CallHarness.message_caller(&1, schedule.inputs, input, &2),
            Map.merge(%{url: url(schedule.name, id)}, trace(message))
          )

        {:error, error} ->
          Logger.warning(
            "[Schedules.MessageRun] Schedule #{schedule.id} rejects message #{inspect(id)}: #{error}"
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

  @doc """
  The URL a run of the schedule named `name` for the message `id` is
  recorded under: `Run.url/1` and the id, percent-encoded.
  """
  @spec url(String.t(), String.t()) :: String.t()
  def url(name, id),
    do: Run.url(name) <> "/" <> URI.encode(to_string(id), &URI.char_unreserved?/1)

  @doc "What the pipeline gets as its input `message`."
  @spec input(Source.message()) :: map()
  def input(message) do
    body = message.body

    %{
      "id" => message.id,
      "body" => body,
      "json" => json(body),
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
  # without `json` (which holds the body a second time, parsed), else not
  # at all.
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
              "[Schedules.MessageRun] Message #{inspect(input["id"])} is #{bytes} bytes as the " <>
                "input message with its json, over #{cap}: passed without json"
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

  # A `traceparent` among the attributes puts the run in that trace.
  defp trace(message) do
    headers =
      for {name, value} <- Map.get(message, :attributes) || %{},
          is_binary(name) and is_binary(value),
          do: {String.downcase(name), value}

    case TraceContext.parse_traceparent(headers) do
      {:ok, %{trace_id: trace_id, flags: flags}} ->
        %{trace_id: trace_id, trace_flags: flags, tracestate: TraceContext.tracestate(headers)}

      _none_or_invalid ->
        %{}
    end
  end
end
