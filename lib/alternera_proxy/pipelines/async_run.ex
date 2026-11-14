defmodule AlterneraProxy.Pipelines.AsyncRun do
  @moduledoc """
  One run of an Async step (`Pipelines.Constructs.Async`), made in the
  task `Pipelines.AsyncRuns` starts for it.

  A run is a call of the step's pipeline inside an exchange of its own on
  the forward side, made as a schedule's run is (`Pipelines.Schedules.Run`):
  a caller of one Call step (`Pipelines.CallHarness.async_caller/3`) runs
  the pipeline's Before, own Implementation steps and After with the
  inputs the step resolved, and answers with what the pipeline returned.
  The caller goes to the forward call module
  (`Pipelines.OutboundCall.forward_call/0`, `Proxy.ForwardCall`) as the
  exchange's `:candidates`, to `http://async.alternera/<pipeline>/<step>`,
  the pipeline and step that started it. That name is never matched and
  never dialed.

  The run carries what a Request step's call carries of the exchange that
  started it (`OutboundCall.context_fields/1`, taken by the step before
  the run starts): the parent exchange, the trace, the secret token, the
  signed-in caller and the call depth, so its exchange is a child of that
  one, in its trace, and nests no deeper than calls may.

  The run is made as `proxy_user_id`, a user granted to pipelines, or, with
  `own_user?`, as the proxy user the starting exchange signed in as, which
  needs no grant (`ForwardCall`'s `:as_own_user`). The step takes that id
  from the exchange's `auth_info`, never from a setting.

  Nobody reads what the run returns. A failure is logged here and recorded
  on the run's own exchange.
  """

  require Logger

  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.OutboundCall
  alias AlterneraProxy.Plugin.Body

  @host "async.alternera"

  # A run's answer is released unread; this bounds what the forward side
  # holds of it meanwhile.
  @answer_cap 1_048_576

  @typedoc """
  What the step hands the run: the prepared pipeline, the resolved input
  values, the exchange's call fields, who the run is made as, its limit,
  whether it is recorded, the id its exchange gets, and the pipeline and
  step that started it. An inline scope's run also has `async_by`
  (`CallHarness.async_caller/3`): the holding pipeline's id, the step's
  id and path and the starting exchange's id, which its execution row is
  marked with.
  """
  @type spec :: %{
          required(:callee) => map(),
          required(:values) => map(),
          required(:fields) => map(),
          required(:proxy_user_id) => String.t(),
          required(:own_user?) => boolean(),
          required(:timeout_ms) => pos_integer(),
          required(:record?) => boolean(),
          required(:exchange_id) => String.t(),
          required(:started_by) => %{pipeline: String.t() | nil, step: String.t() | nil},
          optional(:async_by) => map() | nil
        }

  @doc """
  The client address a run's request comes from: the forward side's own
  loopback call (`Proxy.ForwardCall`), never the starting exchange's client.
  """
  @spec client_ip() :: String.t()
  def client_ip, do: "127.0.0.1"

  @doc "The reserved name a run's exchange is recorded under."
  @spec host() :: String.t()
  def host, do: @host

  @doc """
  The URL the run of step `step` of pipeline `pipeline` (its name, else
  its id) is recorded under. Every run's starts with `url_prefix/0`.
  """
  @spec url(String.t() | nil, String.t() | nil) :: String.t()
  def url(pipeline, step), do: url_prefix() <> segment(pipeline) <> "/" <> segment(step)

  @doc "What the URL of every run's exchange starts with."
  @spec url_prefix() :: String.t()
  def url_prefix, do: "http://#{@host}/"

  defp segment(nil), do: "-"
  defp segment(text), do: URI.encode(to_string(text), &URI.char_unreserved?/1)

  @doc "Makes the run `spec` describes, and logs how it ended when it failed."
  @spec run(spec()) :: :ok
  def run(spec) do
    harness =
      CallHarness.async_caller(spec.callee, spec.values,
        tenant_id: Map.get(spec.fields, :tenant_id),
        async_by: Map.get(spec, :async_by)
      )

    call =
      spec.fields
      |> Map.merge(%{
        method: "GET",
        url: url(spec.started_by.pipeline, spec.started_by.step),
        headers: [],
        body: nil,
        timeout_ms: spec.timeout_ms,
        proxy_user_id: spec.proxy_user_id,
        candidates: [harness]
      })
      |> with_own_user(spec.own_user?)
      |> with_record(spec.record?)

    call
    |> OutboundCall.forward_call().request(exchange_id: spec.exchange_id, cap: @answer_cap)
    |> ended(spec)
  end

  defp with_own_user(call, true), do: Map.put(call, :as_own_user, true)
  defp with_own_user(call, false), do: call

  # An exchange that is not recorded starts runs that are not recorded
  # either (`context_fields/1` says so already); the step can switch off
  # recording for its own runs.
  defp with_record(call, true), do: call
  defp with_record(call, false), do: Map.put(call, :record_exchange, false)

  defp ended({:ok, %{status: status, body: body}}, spec) when status < 400 do
    Body.release(body)
    log_unless_ok(nil, spec)
  end

  defp ended({:ok, %{status: status, body: body}}, spec) do
    Body.release(body)
    log_unless_ok("the run answered #{status}", spec)
  end

  defp ended({:error, type, message, _details}, spec),
    do: log_unless_ok("#{type}: #{message}", spec)

  defp ended({:error, type, message}, spec), do: log_unless_ok("#{type}: #{message}", spec)

  defp log_unless_ok(nil, _spec), do: :ok

  defp log_unless_ok(error, spec) do
    Logger.warning(
      "[AsyncRun] the run #{spec.exchange_id} of step #{inspect(spec.started_by.step)} " <>
        "of pipeline #{inspect(spec.started_by.pipeline)} (tenant " <>
        "#{inspect(Map.get(spec.fields, :tenant_id))}) failed: #{error}"
    )
  end
end
