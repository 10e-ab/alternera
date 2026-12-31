defmodule Alternera.Pipelines.Triggers.Run do
  @moduledoc """
  One run of a `Pipelines.Trigger` in one environment (`Triggers.Unit`):
  the pipeline as the environment serves it, in an exchange that runs in
  it.

  A run is a call of the trigger's pipeline, made as
  `Pipelines.CallHarness.trigger_caller/3` makes one: the pipeline's
  Before, own Implementation steps and After run with the trigger's
  `inputs` as its call inputs, and its pivot is skipped, so no upstream is
  dialed. The call runs inside an exchange on the forward side, sent
  through the forward call module (`Pipelines.OutboundCall.forward_call/0`,
  `Proxy.ForwardCall`) to `http://triggers.alternera/<name>` as the
  trigger's client. That name is never matched and never dialed: the
  exchange runs the harness it is given (`:candidates`) in place of the
  pipelines its host matches. The pipeline's Request steps are exchanges
  of their own, children of the run's, in its trace.

  The trigger's `timeout_ms` bounds the run three ways: the forward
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

  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.Pipelines.CallHarness
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Plugin.Body
  alias Alternera.TenantFeatures

  @host "triggers.alternera"

  # The most of a failed run's answer kept as its error, in characters.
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

  @doc "The URL a run of the trigger named `name` is recorded under."
  @spec url(String.t()) :: String.t()
  def url(name), do: "http://#{@host}/#{name}"

  @doc "Runs `trigger` once and says how it went."
  @spec run(Trigger.t()) :: result()
  def run(%Trigger{} = trigger) do
    trigger
    |> execute(&CallHarness.trigger_caller(&1, trigger.inputs, &2), %{url: url(trigger.name)})
    |> Map.drop([:status, :headers])
  end

  @doc false
  # A run of `trigger` with the caller `build.(prepared, opts)` makes of
  # its pipeline, sent with the call fields `extra` (`url`, a trace, and for
  # a message's run its `method`, `headers` and `body`) over the run's own
  # (a `GET` with no headers): `result/0` with the answer's `status` and
  # `headers` (nil and [] when none came), `unfit: true` when `build`
  # refused the run (`{:unfit, reason}`), and `unserved: true` when the
  # proxy does not serve the pipeline (`harness/2`): the trigger's runner
  # logs that once, not once per run. `Triggers.MessageRun` shares it.
  @spec execute(Trigger.t(), (map(), keyword() -> map() | {:unfit, String.t()}), map()) ::
          map()
  def execute(%Trigger{} = trigger, build, extra) do
    at = DateTime.utc_now()
    started = System.monotonic_time(:millisecond)
    exchange_id = Uniq.UUID.uuid7()

    built = harness(trigger, build)

    {outcome, error, recorded_id, status, headers} =
      case built do
        {:ok, harness} -> call(trigger, harness, exchange_id, extra)
        {refused, message} when refused in [:unfit, :unserved] -> {:failed, message, nil, nil, []}
      end

    result = %{
      outcome: outcome,
      at: at,
      duration_ms: System.monotonic_time(:millisecond) - started,
      error: error,
      exchange_id: if(trigger.record_runs, do: recorded_id),
      status: status,
      headers: headers
    }

    case built do
      {:unfit, _reason} -> Map.put(result, :unfit, true)
      {:unserved, _message} -> Map.put(result, :unserved, true)
      {:ok, _harness} -> result
    end
  end

  # The pipeline as a Call step in the run's environment finds it
  # (`Pipelines.CallTargets`): the one the environment serves
  # (`Engine.served_set/2`; Live's is its released revision under
  # releases), enabled, with its sections prepared. `build` may refuse the run with `{:unfit,
  # reason}` (`MessageRun`: a message the pipeline cannot take): no call
  # is made, and the result is marked `unfit`. A pipeline it does not find
  # is `{:unserved, message}`, logged by the runner (`Triggers.Runner`).
  defp harness(trigger, build) do
    if TenantFeatures.off?(trigger.tenant_id, :pipelines),
      do: {:unserved, "Pipelines is turned off for the tenant"},
      else: serve(trigger, build)
  end

  defp serve(trigger, build) do
    case served(trigger) do
      {:ok, prepared} ->
        case build.(prepared, tenant_id: trigger.tenant_id, timeout_ms: trigger.timeout_ms) do
          {:unfit, reason} -> {:unfit, reason}
          %{} = harness -> {:ok, harness}
        end

      :error ->
        {:unserved, "the pipeline is disabled, not served, or no longer exists"}
    end
  end

  defp served(trigger) do
    case Engine.served_set(trigger.tenant_id, Unit.environment(trigger)) do
      :default ->
        CallTargets.fetch(trigger.tenant_id, trigger.pipeline_id)

      {:ok, prepared} ->
        case CallTargets.by_id(prepared, trigger.tenant_id, trigger.pipeline_id) do
          nil -> :error
          pipeline -> if Map.get(pipeline, :enabled) == false, do: :error, else: {:ok, pipeline}
        end

      # Logged where it was read.
      :error ->
        :error
    end
  end

  defp call(trigger, harness, exchange_id, extra) do
    call =
      Map.merge(
        %{
          method: "GET",
          tenant_id: trigger.tenant_id,
          as_client_id: trigger.as_client_id,
          # The run's environment (`Triggers.Unit`): its variables, stores,
          # settings and gates, and its callees (`Engine.served_set/2`).
          environment_id: Unit.environment(trigger),
          timeout_ms: trigger.timeout_ms,
          headers: [],
          depth: 0,
          record_exchange: trigger.record_runs,
          candidates: [harness]
        },
        extra
      )

    case OutboundCall.forward_call().request(call, exchange_id: exchange_id, cap: @answer_cap) do
      {:ok, %{status: status, body: body, exchange_id: id} = response} ->
        {outcome, error} = outcome(status, body, trigger)
        {outcome, error, id, status, Map.get(response, :headers, [])}

      # A failed pipeline's error answer, as the forward side made it.
      {:error, type, message, %{exchange_id: id} = details} ->
        {:failed, "#{type}: #{message}", id, Map.get(details, :status),
         Map.get(details, :headers, [])}

      {:error, type, message} ->
        {:failed, "#{type}: #{message}", nil, nil, []}
    end
  end

  # Every member reads a trigger's runs, so the answer's text is kept as the
  # tenant's rules leave it: redacted, then masked whole, then cut. The run's
  # exchange has the answer for whoever may see it unmasked. A trigger that
  # records nothing keeps the status alone.
  defp outcome(status, body, %{record_runs: false}) when status >= 400 do
    Body.release(body)
    {:failed, to_string(status)}
  end

  defp outcome(status, body, %{tenant_id: tenant_id}) when status >= 400 do
    text =
      body
      |> answer_text()
      |> DataRedactor.redact_body(tenant_id, :response)
      |> DataMasker.mask_body(tenant_id)
      |> String.slice(0, @error_bytes)

    {:failed, String.trim("#{status} #{text}")}
  end

  defp outcome(_status, body, _trigger) do
    empty? = body in [nil, ""] or match?({:inline, ""}, body)
    Body.release(body)
    if empty?, do: {:empty, nil}, else: {:done, nil}
  end

  defp answer_text(body) when is_binary(body), do: body

  defp answer_text(body) do
    text = Body.read_prefix(body, @answer_cap)
    Body.release(body)
    text
  rescue
    error ->
      Logger.warning("[Triggers.Run] Could not read a failed run's answer: #{inspect(error)}")
      ""
  end
end
