defmodule AlterneraProxy.Pipelines.Schedules.Run do
  @moduledoc """
  One run of a `Pipelines.Schedule`.

  A run is a call of the schedule's pipeline, made as
  `Pipelines.CallHarness.scheduled_caller/3` makes one: the pipeline's
  Before, own Implementation steps and After run with the schedule's
  `inputs` as its call inputs, and its pivot is skipped, so no upstream is
  dialed. The call runs inside an exchange on the forward side, sent
  through the forward call module (`Pipelines.OutboundCall.forward_call/0`,
  `Proxy.ForwardCall`) to `http://schedules.alternera/<name>` as the
  schedule's proxy user. That name is never matched and never dialed: the
  exchange runs the harness it is given (`:candidates`) in place of the
  pipelines its host matches. The pipeline's Request steps are exchanges
  of their own, children of the run's, in its trace.

  The schedule's `timeout_ms` bounds the run three ways: the forward
  call's wall clock, and the harness's Call step's timeout and deadline,
  so the steps of a run longer than the runner's 10 s defaults are not
  booked as overrun. The pipeline's own `deadline_ms` does not apply.

  With `record_runs` off the exchange carries `record_exchange: false`, so
  neither it nor any call its steps make is recorded or shown live.

  The outcome:

  - `:failed`: the call failed (a status of 400 or more, or no answer);
  - `:empty`: the call returned nothing (an empty body);
  - `:done`: anything else.
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxy.Pipelines.OutboundCall
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Plugin.Body

  @host "schedules.alternera"

  # The most of a failed run's answer kept as its error.
  @error_bytes 500

  # A run's answer is read only to tell empty from done, and to keep a
  # failure's message: a larger one is not held.
  @answer_cap 1_048_576

  @type outcome :: :done | :empty | :failed

  @type result :: %{
          required(:outcome) => outcome(),
          required(:at) => DateTime.t(),
          required(:duration_ms) => non_neg_integer(),
          required(:error) => String.t() | nil,
          required(:exchange_id) => String.t() | nil
        }

  @doc "The reserved name a run's exchange is recorded under."
  @spec host() :: String.t()
  def host, do: @host

  @doc "The URL a run of the schedule named `name` is recorded under."
  @spec url(String.t()) :: String.t()
  def url(name), do: "http://#{@host}/#{name}"

  @doc "Runs `schedule` once and says how it went."
  @spec run(Schedule.t()) :: result()
  def run(%Schedule{} = schedule) do
    at = DateTime.utc_now()
    started = System.monotonic_time(:millisecond)
    exchange_id = Uniq.UUID.uuid7()

    {outcome, error, recorded_id} =
      case harness(schedule) do
        {:ok, harness} -> call(schedule, harness, exchange_id)
        {:error, message} -> {:failed, message, nil}
      end

    %{
      outcome: outcome,
      at: at,
      duration_ms: System.monotonic_time(:millisecond) - started,
      error: error,
      exchange_id: if(schedule.record_runs, do: recorded_id)
    }
  end

  # The pipeline as a Call step finds it (`Pipelines.CallTargets`): the one
  # the proxy serves (its released revision under releases), enabled, with
  # its sections prepared.
  defp harness(schedule) do
    case CallTargets.fetch(schedule.tenant_id, schedule.pipeline_id) do
      {:ok, prepared} ->
        {:ok,
         CallHarness.scheduled_caller(prepared, schedule.inputs,
           tenant_id: schedule.tenant_id,
           timeout_ms: schedule.timeout_ms
         )}

      :error ->
        {:error, "the pipeline is disabled, not served, or no longer exists"}
    end
  end

  defp call(schedule, harness, exchange_id) do
    call = %{
      method: "GET",
      url: url(schedule.name),
      tenant_id: schedule.tenant_id,
      proxy_user_id: schedule.proxy_user_id,
      timeout_ms: schedule.timeout_ms,
      headers: [],
      depth: 0,
      record_exchange: schedule.record_runs,
      candidates: [harness]
    }

    case OutboundCall.forward_call().request(call, exchange_id: exchange_id, cap: @answer_cap) do
      {:ok, %{status: status, body: body, exchange_id: id}} ->
        {outcome, error} = outcome(status, body)
        {outcome, error, id}

      {:error, type, message, %{exchange_id: id}} ->
        {:failed, "#{type}: #{message}", id}

      {:error, type, message} ->
        {:failed, "#{type}: #{message}", nil}
    end
  end

  defp outcome(status, body) when status >= 400 do
    text = body |> answer_text() |> String.slice(0, @error_bytes)
    {:failed, String.trim("#{status} #{text}")}
  end

  defp outcome(_status, body) do
    empty? = body in [nil, ""] or match?({:inline, ""}, body)
    Body.release(body)
    if empty?, do: {:empty, nil}, else: {:done, nil}
  end

  defp answer_text(body) when is_binary(body), do: body

  defp answer_text(body) do
    text = Body.read_prefix(body, @error_bytes)
    Body.release(body)
    text
  rescue
    error ->
      Logger.warning("[Schedules.Run] Could not read a failed run's answer: #{inspect(error)}")
      ""
  end
end
