defmodule Alternera.Plugins.Throttle.Gate do
  @moduledoc """
  The Throttle gate (Alternera Store findings F15 and F33), shared by the
  Throttle step (`Plugins.Throttle`) and the proxy's Throttle containers.

  The proxy reaches it through `Alternera.Pipelines.Guards`, a
  behaviour the proxy declares and names this module for under the
  `:throttle` key of `config :alternera, :guards`: the settings
  vocabulary (`setting_keys/0`, `setting_errors/1`, `default/1`,
  `limit/1`), the prepared settings (`settings/1`), `enter/3`, `leave/2`
  and `refusal/2`. The package does not depend on the proxy, so the
  behaviour is not named here; the proxy checks at boot that every
  callback is exported. The proxy's facade asks every breaker before any
  throttle and gives back what was taken when one refuses; this module
  sees only throttles.

  A container does not gate its body: it is a scope. The runner hands the
  guards of every container around a step to the step, and a step that
  calls out passes each outbound attempt through them: `enter/3` before
  the call, `leave/2` with what came back. A Throttle step in Before uses
  the same gate for the rest of the exchange: it enters its own guard,
  holds the pass, and its Close in After leaves it.

  Each throttle's state is one process per tenant, environment and name on this node
  (`Throttle.Server`), started on first use under
  `Plugins.Throttle.Supervisor` and found through
  `Plugins.Throttle.Registry`, both started by the package's application:
  every container and step of the tenant with the same name shares it,
  and two nodes count apart. A container without a name gets one of its
  own, its pipeline and node id. The settings come with each call, so the
  latest call's settings are the ones in force.
  """

  require Logger

  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Throttle
  alias Alternera.Plugins.Throttle.Server

  # The settings' atoms, for `settings/1`: the keys of
  # `Throttle.settings_schema/0`.
  @atoms %{
    "calls" => :calls,
    "per_ms" => :per_ms,
    "max_concurrent" => :max_concurrent,
    "max_wait_ms" => :max_wait_ms
  }

  @registry Alternera.Plugins.Throttle.Registry
  @supervisor Alternera.Plugins.Throttle.Supervisor

  @type guard :: %{
          required(:kind) => :throttle,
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

  @doc "The settings a Throttle container takes, beside `id`, `type`, `description`, `enabled` and `steps`."
  @spec setting_keys() :: [String.t()]
  def setting_keys, do: Enum.map(Throttle.settings_schema(), & &1.key)

  @doc "A setting's default, nil when it has none or is not a throttle's."
  @spec default(String.t()) :: term()
  def default(key), do: key |> field() |> then(&(&1 && Map.get(&1, :default)))

  @doc "A numeric setting's allowed range, nil for one that is not a throttle's number."
  @spec limit(String.t()) :: Range.t() | nil
  def limit(key) do
    case field(key) do
      %{range: {first, last}} -> first..last
      _none -> nil
    end
  end

  defp field(key), do: Enum.find(Throttle.settings_schema(), &(&1.key == key))

  @doc """
  What is wrong with a stored container's settings (string keys), as
  messages; `[]` when nothing is. The step's schema and rules
  (`Throttle.settings_schema/0`, `settings_rules/0`) check them, so a
  container and a step say the same. Keys that are not a throttle's are
  the container's own, checked where they are read.
  """
  @spec setting_errors(map()) :: [String.t()]
  def setting_errors(node) do
    schema = Throttle.settings_schema()

    case Settings.cast_schema(schema, Map.take(node, setting_keys()),
           rules: Throttle.settings_rules(),
           configurable: []
         ) do
      {:ok, _cast} -> []
      {:error, errors} -> Enum.map(errors, &Settings.message(schema, &1))
    end
  end

  @doc """
  A container's settings as the gate reads them (atom keys, defaults
  filled in), from a stored node. Call only on a node `setting_errors/1`
  passed.
  """
  @spec settings(map()) :: map()
  def settings(node) do
    get = fn key -> Map.get(node, key, Map.get(node, Map.fetch!(@atoms, key))) end

    setting_keys()
    |> List.delete("name")
    |> Map.new(fn key -> {Map.fetch!(@atoms, key), with_default(key, get.(key))} end)
  end

  defp with_default(key, nil), do: default(key)
  defp with_default(_key, value), do: value

  @doc """
  Passes one outbound attempt through `guards`, every one a throttle,
  waiting on each in turn, at most `timeout_ms` in all. `{:ok, passes}`
  lets the call go, and `leave/2` must follow with its outcome;
  `{:error, "throttled", message, retry_in_ms}` refuses it, with when to
  try again (nil when the throttle cannot tell), after giving back the
  turns taken before.

  Options: `owner`, the process the passes belong to, whose exit gives
  them back (default the caller). `hold?`, for a Throttle step's hold on
  the rest of the exchange, changes nothing for a throttle: giving a turn
  back twice is a no-op.
  """
  @spec enter([guard()], non_neg_integer(), keyword()) ::
          {:ok, list()} | {:error, String.t(), String.t(), pos_integer() | nil}
  def enter(guards, timeout_ms, opts \\ [])
  def enter([], _timeout_ms, _opts), do: {:ok, []}

  def enter(guards, timeout_ms, opts) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    acquire(guards, deadline, Keyword.get(opts, :owner, self()), [])
  end

  defp acquire([], _deadline, _owner, passes), do: {:ok, passes}

  defp acquire([guard | rest], deadline, owner, passes) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Server.acquire(guard, left, owner) do
      {:ok, pass} ->
        acquire(rest, deadline, owner, [pass | passes])

      {:error, reason, retry_in_ms} ->
        leave(passes, :not_sent)
        {:error, "throttled", "throttle #{guard.name}: #{reason}", retry_in_ms}
    end
  end

  @doc """
  What a step that the throttle refused fails with besides its type: the
  status the Throttle plugin declares for it (`refuses:`, 429: its limit
  is a rate), and when to try again, which the answer sends as
  `Retry-After` (`Runner.Error`'s `retry_after_ms`).
  """
  @spec refusal(String.t(), pos_integer() | nil) :: %{
          status: 100..599,
          retry_after_ms: pos_integer() | nil
        }
  def refusal("throttled" = type, retry_in_ms),
    do: %{status: Map.fetch!(Throttle.__call__().refuses, type), retry_after_ms: retry_in_ms}

  @doc "Gives back the turns of `passes`, with what the attempt came back with."
  @spec leave(list(), outcome()) :: :ok
  def leave(passes, outcome) do
    Enum.each(passes, fn
      {:throttle, _pid, _ref} = pass ->
        Server.release(pass, outcome)

      # A pass of another gate: skipped, not raised, because it runs where
      # the exchange ends.
      other ->
        Logger.error("[Throttle] leave/2 skipped a pass it does not know: #{inspect(other)}")
    end)
  end

  @doc "The process of a throttle's state, started on first use."
  @spec whereis({String.t() | nil, String.t() | nil, String.t()}) :: pid()
  def whereis(key) do
    case Registry.lookup(@registry, key) do
      [{pid, _value}] ->
        pid

      [] ->
        case DynamicSupervisor.start_child(@supervisor, {Server, key}) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  @doc "The registered name of a throttle's process."
  def via(key), do: {:via, Registry, {@registry, key}}

  @doc """
  Every throttle state of `tenant_id` on this node, for the screens that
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
              kind: :throttle,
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
end
