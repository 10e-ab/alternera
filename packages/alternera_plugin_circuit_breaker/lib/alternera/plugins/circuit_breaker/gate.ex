defmodule Alternera.Plugins.CircuitBreaker.Gate do
  @moduledoc """
  The Circuit breaker gate (Alternera Store findings F15 and F33), shared by
  the Circuit breaker step (`Plugins.CircuitBreaker`) and the proxy's
  Circuit breaker containers.

  The proxy reaches it through `Alternera.Pipelines.Guards`, a
  behaviour the proxy declares and names this module for under the
  `:circuit_breaker` key of `config :alternera, :guards`: the
  settings vocabulary (`setting_keys/0`, `setting_errors/1`, `default/1`,
  `limit/1`, `failure_kinds/0`, `default_failures/0`), the prepared
  settings (`settings/1`), `enter/3`, `leave/2` and `refusal/2`. The
  package does not depend on the proxy, so the behaviour is not named
  here; the proxy checks at boot that every callback is exported. The
  proxy's facade asks every breaker before any throttle, so an open
  circuit refuses before a throttle spends a turn on the call; this
  module sees only breakers.

  A container does not gate its body: it is a scope. The runner hands the
  guards of every container around a step to the step, and a step that
  calls out passes each outbound attempt through them: `enter/3` before
  the call, `leave/2` with what came back. A Circuit breaker step in
  Before uses the same gate for the rest of the exchange: it enters its
  own guard, holds the pass, and its Close in After leaves it.

  Each breaker's state is one process per tenant, environment and name on this node
  (`CircuitBreaker.Server`), started on first use under
  `Plugins.CircuitBreaker.Supervisor` and found through
  `Plugins.CircuitBreaker.Registry`, both started by the package's
  application: every container and step of the tenant with the same name
  shares it, and two nodes count apart. A container without a name gets
  one of its own, its pipeline and node id. The settings come with each
  call, so the latest call's settings are the ones in force.
  """

  require Logger

  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.CircuitBreaker
  alias Alternera.Plugins.CircuitBreaker.Server

  # The settings' atoms, for `settings/1`: the keys of
  # `CircuitBreaker.settings_schema/0`.
  @atoms %{
    "failures" => :failures,
    "open_ms" => :open_ms,
    "trial_calls" => :trial_calls,
    "on" => :on
  }

  @registry Alternera.Plugins.CircuitBreaker.Registry
  @supervisor Alternera.Plugins.CircuitBreaker.Supervisor

  @type guard :: %{
          required(:kind) => :circuit_breaker,
          required(:tenant_id) => String.t() | nil,
          optional(:environment_id) => String.t() | nil,
          required(:name) => String.t(),
          required(:settings) => map()
        }

  @typedoc "What an outbound attempt came back with."
  @type outcome ::
          {:response, non_neg_integer(), [{String.t(), String.t()}]}
          | {:error, String.t()}
          | :not_sent

  @doc "The settings a Circuit breaker container takes, beside `id`, `type`, `description`, `enabled` and `steps`."
  @spec setting_keys() :: [String.t()]
  def setting_keys, do: Enum.map(CircuitBreaker.settings_schema(), & &1.key)

  @doc "A setting's default, nil when it has none or is not a breaker's."
  @spec default(String.t()) :: term()
  def default(key), do: key |> field() |> then(&(&1 && Map.get(&1, :default)))

  @doc "A numeric setting's allowed range, nil for one that is not a breaker's number."
  @spec limit(String.t()) :: Range.t() | nil
  def limit(key) do
    case field(key) do
      %{range: {first, last}} -> first..last
      _none -> nil
    end
  end

  defp field(key), do: Enum.find(CircuitBreaker.settings_schema(), &(&1.key == key))

  @doc """
  What is wrong with a stored container's settings (string keys), as
  messages; `[]` when nothing is. The step's schema
  (`CircuitBreaker.settings_schema/0`) and `on_errors/1` check them, so a
  container and a step say the same. Keys that are not a breaker's are the
  container's own, checked where they are read.
  """
  @spec setting_errors(map()) :: [String.t()]
  def setting_errors(node) do
    schema = CircuitBreaker.settings_schema()

    errors =
      case Settings.cast_schema(schema, Map.take(node, setting_keys()), configurable: []) do
        {:ok, cast} -> on_errors(cast.values)
        {:error, errors} -> errors
      end

    Enum.map(errors, &Settings.message(schema, &1))
  end

  @doc """
  What is wrong with the outcomes `on` counts (cast settings, where the
  schema has checked it is a list of text): each must be one of
  `failure_kinds/0`.
  """
  @spec on_errors(map()) :: [SettingError.t()]
  def on_errors(%{"on" => on}) when is_list(on) do
    case Enum.find_index(on, &(&1 not in failure_kinds())) do
      nil ->
        []

      at ->
        [
          SettingError.new(
            ["on"],
            "on must hold outcomes of #{Enum.join(failure_kinds(), ", ")}, not #{inspect(Enum.at(on, at))}"
          )
        ]
    end
  end

  def on_errors(_values), do: []

  @doc """
  A container's settings as the gate reads them (atom keys, defaults
  filled in, `on` at `default_failures/0` when not set), from a stored
  node. Call only on a node `setting_errors/1` passed.
  """
  @spec settings(map()) :: map()
  def settings(node) do
    get = fn key -> Map.get(node, key, Map.get(node, Map.fetch!(@atoms, key))) end

    settings =
      setting_keys()
      |> List.delete("name")
      |> Map.new(fn key -> {Map.fetch!(@atoms, key), with_default(key, get.(key))} end)

    if is_nil(settings.on), do: %{settings | on: default_failures()}, else: settings
  end

  defp with_default(key, nil), do: default(key)
  defp with_default(_key, value), do: value

  @doc "The breaker settings' outcome vocabulary (`on`), as the Request step's retry names them."
  @spec failure_kinds() :: [String.t()]
  def failure_kinds, do: ~w(5xx 4xx connection timeout unavailable tls)

  @doc "The outcomes a breaker counts as failures when its `on` is not set."
  @spec default_failures() :: [String.t()]
  def default_failures, do: ~w(5xx connection timeout)

  @doc """
  Passes one outbound attempt through `guards`, every one a breaker:
  `{:ok, passes}` lets the call go, and `leave/2` must follow with its
  outcome; `{:error, "circuit_open", message, retry_in_ms}` refuses it,
  with when to try again, after giving back the passes taken before. A
  breaker does not wait, so `timeout_ms` is not used.

  Options, for a Circuit breaker step's hold on the rest of the exchange
  (`Plugins.CircuitBreaker`):

    * `owner`: the process the passes belong to, whose exit gives them
      back (default the caller);
    * `hold?`: the passes may be reported more than once, from more than
      one place, and only the first report counts (a breaker keeps even a
      closed pass, `CircuitBreaker.Server`);
    * `answer_ms`: how long each breaker may take to start and answer, at
      most and by default 5 seconds. One that does not lets the call through.
  """
  @spec enter([guard()], non_neg_integer(), keyword()) ::
          {:ok, list()} | {:error, String.t(), String.t(), pos_integer() | nil}
  def enter(guards, timeout_ms, opts \\ [])
  def enter([], _timeout_ms, _opts), do: {:ok, []}

  def enter(guards, _timeout_ms, opts),
    do: permit(guards, opts, [])

  defp permit([], _opts, passes), do: {:ok, passes}

  defp permit([guard | rest], opts, passes) do
    case Server.permit(guard, opts) do
      {:ok, pass} ->
        permit(rest, opts, [pass | passes])

      {:error, :open, retry_in_ms} ->
        leave(passes, :not_sent)

        {:error, "circuit_open",
         "circuit breaker #{guard.name} is open; calls are refused for #{seconds(retry_in_ms)} more",
         retry_in_ms}

      {:error, :half_open, retry_in_ms} ->
        leave(passes, :not_sent)

        {:error, "circuit_open",
         "circuit breaker #{guard.name} is half open and its trial calls are out; " <>
           "calls are refused until they come back", retry_in_ms}
    end
  end

  @doc """
  What a step that the breaker refused fails with besides its type: the
  status the Circuit breaker plugin declares for it (`refuses:`, 503: its
  partner is down), and when to try again, which the answer sends as
  `Retry-After` (`Runner.Error`'s `retry_after_ms`).
  """
  @spec refusal(String.t(), pos_integer() | nil) :: %{
          status: 100..599,
          retry_after_ms: pos_integer() | nil
        }
  def refusal("circuit_open" = type, retry_in_ms),
    do: %{
      status: Map.fetch!(CircuitBreaker.__call__().refuses, type),
      retry_after_ms: retry_in_ms
    }

  @doc "Reports an attempt's outcome to every breaker it passed."
  @spec leave(list(), outcome()) :: :ok
  def leave(passes, outcome) do
    Enum.each(passes, fn
      {:circuit_breaker, _pid, _ref} = pass ->
        Server.report(pass, outcome)

      # A pass of another gate: skipped, not raised, because it runs where
      # the exchange ends.
      other ->
        Logger.error(
          "[CircuitBreaker] leave/2 skipped a pass it does not know: #{inspect(other)}"
        )
    end)
  end

  @doc """
  Whether `outcome` is a failure by a breaker's `on` list: a response by
  its status class, an error by its type. A call that was not sent is
  neither (`nil`).
  """
  @spec failure?(outcome(), [String.t()]) :: boolean() | nil
  def failure?(:not_sent, _on), do: nil

  def failure?({:response, status, _headers}, on),
    do: (status in 500..599 and "5xx" in on) or (status in 400..499 and "4xx" in on)

  def failure?({:error, type}, on), do: type in on

  @doc """
  The process of a breaker's state, started on first use. The supervisor takes
  no time limit, so the start is asked for in a process of its own, waited for
  at most `wait_ms`: one that takes longer goes on, for the next call.
  """
  @spec whereis({String.t() | nil, String.t() | nil, String.t()}, non_neg_integer()) ::
          {:ok, pid()} | {:error, term()}
  def whereis(key, wait_ms \\ 5_000) do
    case Registry.lookup(@registry, key) do
      [{pid, _value}] -> {:ok, pid}
      [] -> start(key, wait_ms)
    end
  end

  defp start(key, wait_ms) do
    {starter, monitor} =
      spawn_monitor(fn ->
        exit({:started, DynamicSupervisor.start_child(@supervisor, {Server, key})})
      end)

    receive do
      {:DOWN, ^monitor, :process, ^starter, {:started, {:ok, pid}}} ->
        {:ok, pid}

      {:DOWN, ^monitor, :process, ^starter, {:started, {:error, {:already_started, pid}}}} ->
        {:ok, pid}

      {:DOWN, ^monitor, :process, ^starter, reason} ->
        {:error, reason}
    after
      wait_ms ->
        Process.demonitor(monitor, [:flush])
        {:error, :start_timeout}
    end
  end

  @doc "The registered name of a breaker's process."
  def via(key), do: {:via, Registry, {@registry, key}}

  @doc """
  Every breaker state of `tenant_id` on this node, for the screens that
  show them: `%{kind, tenant_id, environment_id, name, state}`, one per
  environment a name is used in.
  """
  @spec list(String.t() | nil) :: [map()]
  def list(tenant_id) do
    @registry
    |> Registry.select([
      {{{:"$1", :"$2", :"$3"}, :"$4", :_}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ])
    |> Enum.filter(fn {tenant, _environment, _name, _pid} -> tenant == tenant_id end)
    |> Enum.flat_map(fn {tenant, environment, name, pid} ->
      case Server.info(pid) do
        {:ok, state} ->
          [
            %{
              kind: :circuit_breaker,
              tenant_id: tenant,
              environment_id: environment,
              name: name,
              state: state
            }
          ]

        :gone ->
          []
      end
    end)
    |> Enum.sort_by(&{&1.name, &1.environment_id || ""})
  end

  defp seconds(ms) when ms < 1000, do: "#{ms} ms"
  defp seconds(ms), do: "#{Float.round(ms / 1000, 1)} s"
end
