defmodule Alternera.Proxy.Simulated do
  @moduledoc """
  What the proxy knows of a request that belongs to a simulation run
  (`Interceptors.SimulationHook`): the request a run sent, or a call that
  request led to, recognised by the trace id the run gave it.

  Both doors look a request up once its trace is known (`arrive/2`) and carry
  the answer on the request's `auth_info`, as they carry its environment, so
  every later stage reads it there: the pipelines, the mock match, the dial
  and the recording. It belongs to one request and is dropped with it
  (`RequestEnvironment.forget/1`).

  `answer` is what the run's rules decided for the request (`decide/2`):

    * `:mock` the run answers itself, before any pipeline runs: with the
      mocks its rule chose, or, when the rule answers from the recording,
      with the recorded answer of the call (`recorded`, looked up once in
      `decide/2`; `:miss` when the recording has no call in its place)
    * `:real` the pipelines run and the request may be dialled, if `dial/4`
      allows the host it ends up at
    * `:none` no rule answers it: a pipeline may still answer, but nothing is
      dialled

  A request with no mock and no permission to be dialled is refused here
  (`refuse?/1` texts), never passed on.
  """

  alias Alternera.Proxy.Interceptors.SimulationHook

  @hold_limit_ms 30_000

  @derive {Inspect, except: [:secret_token]}
  defstruct [
    :run_id,
    :row,
    :rule,
    :environment_id,
    :secret_token,
    :source,
    :trace,
    :recorded,
    answer: :none,
    sent?: false,
    over?: false
  ]

  @type t :: %__MODULE__{
          run_id: String.t(),
          row: String.t(),
          rule: String.t() | nil,
          environment_id: String.t() | nil,
          secret_token: String.t() | nil,
          source: String.t() | nil,
          trace: term(),
          recorded: {:ok, map()} | :miss | nil,
          answer: :mock | :real | :none,
          sent?: boolean(),
          over?: boolean()
        }

  @type refusal :: {atom(), String.t()}

  @doc "The run a request of `tenant_id` in trace `trace_id` belongs to, or nil."
  @spec arrive(String.t() | nil, String.t() | nil) :: t() | nil
  def arrive(tenant_id, trace_id) when is_binary(tenant_id) and is_binary(trace_id),
    do: SimulationHook.arrive(tenant_id, trace_id)

  def arrive(_tenant_id, _trace_id), do: nil

  @doc """
  `auth_info` of a request that belongs to a run: without the secret token,
  which the door alone needs, and in the run's environment.
  """
  @spec put(map() | nil, t() | nil) :: map() | nil
  def put(auth_info, nil), do: auth_info

  def put(auth_info, %__MODULE__{} = simulated) do
    Map.merge(auth_info || %{}, %{
      simulation: %{simulated | secret_token: nil},
      environment_id: simulated.environment_id
    })
  end

  @doc "The run a request belongs to, from its `auth_info`; nil for ordinary traffic."
  @spec of(map() | nil) :: t() | nil
  def of(%{simulation: %__MODULE__{} = simulated}), do: simulated
  def of(_auth_info), do: nil

  @doc """
  The reverse site `reverse` as the sign-in of a simulated request reads it:
  with the run and the request's trace as `:simulation`, so a call to the
  site's identity provider falls under the run's rules too, and its answer is
  kept for that run alone (`JwksCache`, `IntrospectionCache`).
  """
  @spec sign_in_at(map() | nil, map() | nil, String.t() | nil) :: map() | nil
  def sign_in_at(nil, _auth_info, _trace_id), do: nil

  def sign_in_at(reverse, auth_info, trace_id) do
    case of(auth_info) do
      nil -> reverse
      simulated -> Map.put(reverse, :simulation, %{run_id: simulated.run_id, trace_id: trace_id})
    end
  end

  @doc """
  `auth_info` with the answer the run's rules give `request`. A run a
  pipeline of the simulated traffic starts on its own (an Async step's) is no
  call to a system: no rule is asked, and it dials nothing.
  """
  @spec decide(map(), map(), boolean()) :: map()
  def decide(%{simulation: %__MODULE__{} = simulated} = auth_info, request, background?) do
    decided =
      if background?,
        do: %{simulated | answer: :none},
        else: SimulationHook.decide(simulated, request)

    %{auth_info | simulation: decided}
  end

  @doc """
  Whether the request may be sent to `host`: `:ok`, `{:hold, ms}` when the
  host's highest rate is reached and it may be tried again after `ms`, or
  `{:refuse, {reason, text}}`. A request of ordinary traffic always may.
  `ref` names the request when its place may have been kept (`reserve/5`).
  """
  @spec dial(map() | nil, String.t(), String.t(), :inet.port_number() | nil, term()) ::
          :ok | {:hold, pos_integer()} | {:refuse, refusal()}
  def dial(auth_info, method, host, port, ref \\ nil) do
    case of(auth_info) do
      nil -> :ok
      simulated -> SimulationHook.dial(simulated, method, host, port, ref)
    end
  end

  @doc """
  Waits as `await_dial/4` does, for a request another process will dial:
  its place in the host's rate is kept under `ref` for that process's
  `dial/5`. One that may not go is told so there.
  """
  @spec reserve(map() | nil, term(), String.t(), String.t(), :inet.port_number() | nil) :: :ok
  def reserve(auth_info, ref, method, host, port) do
    with :ok <- await_dial(auth_info, method, host, port),
         %__MODULE__{} = simulated <- of(auth_info),
         do: SimulationHook.keep_place(simulated, host, ref)

    :ok
  end

  @doc """
  `dial/4`, waiting in this process while the host's rate is reached, for at
  most #{div(@hold_limit_ms, 1000)} seconds. Only for a process that serves
  this one request.
  """
  @spec await_dial(map() | nil, String.t(), String.t(), :inet.port_number() | nil) ::
          :ok | {:refuse, refusal()}
  def await_dial(auth_info, method, host, port) do
    started = System.monotonic_time(:millisecond)

    case dial(auth_info, method, host, port) do
      {:hold, ms} ->
        result = hold(auth_info, {method, host, port}, ms, started)
        SimulationHook.held(of(auth_info), host, System.monotonic_time(:millisecond) - started)
        result

      settled ->
        settled
    end
  end

  defp hold(auth_info, {method, host, port} = target, ms, started) do
    if System.monotonic_time(:millisecond) - started + ms > @hold_limit_ms do
      {:refuse, rate_refusal(host)}
    else
      Process.sleep(ms)

      with {:hold, ms} <- dial(auth_info, method, host, port),
           do: hold(auth_info, target, ms, started)
    end
  end

  @doc "How long `await_dial/4` may wait at most, in ms."
  @spec hold_limit_ms() :: pos_integer()
  def hold_limit_ms, do: @hold_limit_ms

  @doc "The refusal of a call whose host's rate stayed reached."
  @spec rate_refusal(String.t()) :: refusal()
  def rate_refusal(host),
    do: {:simulation_rate, "The highest rate set for #{host} was reached for too long."}

  @doc """
  The name of the store a script's `remember` and `recall` reach a run's
  linked values through (`Pipelines.PluginStore`). No tenant's store has it:
  `$` is not in a store's name.
  """
  @spec link_store() :: String.t()
  def link_store, do: "$simulation"

  @doc """
  What a later request of a run recalls under `key`: `{:ok, value}`,
  `:failed` when the request that makes it failed, `:wait` while that request
  is on its way, `:none` when none makes it, `:error` for a key that names
  no run of the tenant.
  """
  @spec link_get(String.t(), String.t()) :: {:ok, term()} | :failed | :wait | :none | :error
  def link_get(tenant_id, key), do: SimulationHook.link_get(tenant_id, key)

  @doc """
  Keeps `value` under `key` for the later requests of the run the key names.
  A dry run keeps nothing. `{:error, reason}` for a value over the run's
  limits, with a store's reason.
  """
  @spec link_put(String.t(), String.t(), term(), boolean()) :: :ok | :error | {:error, atom()}
  def link_put(tenant_id, key, value, dry_run?),
    do: SimulationHook.link_put(tenant_id, key, value, dry_run?)

  @doc "The run's id for the recording, or nil."
  @spec run_id(t() | nil) :: String.t() | nil
  def run_id(%__MODULE__{run_id: run_id}), do: run_id
  def run_id(nil), do: nil

  @doc "What the exchange's metadata keeps (`ExchangeMetadata`), or nil."
  @spec recorded(t() | nil) :: map() | nil
  def recorded(%__MODULE__{} = simulated),
    do: %{row: simulated.row, sent: simulated.sent?, rule: simulated.rule}

  def recorded(nil), do: nil
end
