defmodule AlterneraProxy.Pipelines.Guards do
  @moduledoc """
  The Throttle and Circuit breaker containers' gates (Alternera Store
  findings F15 and F33).

  A container does not gate its body: it is a scope. The runner hands the
  guards of every container around a step to the step (`context.guards`,
  innermost first, `Pipelines.Runner`), across Call and For each, and a
  step that calls out (`Plugins.Request`) passes each outbound attempt
  through them: `enter/3` before the call, `leave/2` with what came back.
  A retry and a redirect hop are attempts of their own, so they wait their
  turn and count as calls; a step inside the container that does not call
  out holds nothing.

  A Throttle or Circuit breaker step in Before uses the same gates for the
  rest of the exchange (`Plugins.ExchangeGuard`): it enters its own guard,
  holds the passes, and its Close in After leaves them.

  `enter/3` asks every breaker first, so an open circuit refuses before a
  throttle spends a turn on the call, then waits on every throttle in
  turn. A refusal gives back what was taken. A call the guards refuse
  fails `circuit_open` or `throttled` and never reaches the partner.

  Each guard's state is one process per tenant and name on this node
  (`Guards.Throttle`, `Guards.CircuitBreaker`), started on first use under
  `Guards.Supervisor` and found through `Guards.Registry`: every
  container of the tenant with the same name shares it, and two nodes
  count apart. A container without a name gets one of its own, its
  pipeline and node id. The settings come with each call, so the latest
  call's settings are the ones in force.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Guards.CircuitBreaker
  alias AlterneraProxy.Pipelines.Guards.Throttle

  @type kind :: :throttle | :circuit_breaker
  @type guard :: %{
          required(:kind) => kind(),
          required(:tenant_id) => String.t() | nil,
          required(:name) => String.t(),
          required(:settings) => map()
        }

  @typedoc "What an outbound attempt came back with."
  @type outcome ::
          {:response, non_neg_integer(), [{String.t(), String.t()}]}
          | {:error, String.t()}
          | :not_sent

  @throttle_keys ~w(name calls per_ms max_concurrent max_wait_ms)
  @breaker_keys ~w(name failures open_ms trial_calls on)
  @atoms Map.new(@throttle_keys ++ @breaker_keys, &{&1, String.to_atom(&1)})

  @limits %{
    "calls" => 1..10_000,
    "per_ms" => 1..3_600_000,
    "max_concurrent" => 1..10_000,
    "max_wait_ms" => 0..300_000,
    "failures" => 1..1_000,
    "open_ms" => 100..3_600_000,
    "trial_calls" => 1..100
  }

  @defaults %{
    "max_wait_ms" => 10_000,
    "failures" => 5,
    "open_ms" => 30_000,
    "trial_calls" => 1
  }

  @doc "The settings a container of `kind` takes, beside `id`, `type`, `description`, `enabled` and `steps`."
  @spec setting_keys(kind()) :: [String.t()]
  def setting_keys(:throttle), do: @throttle_keys
  def setting_keys(:circuit_breaker), do: @breaker_keys

  @doc "A setting's default, nil when it has none."
  def default(key), do: Map.get(@defaults, key)

  @doc "A numeric setting's allowed range."
  def limit(key), do: Map.fetch!(@limits, key)

  @doc """
  What is wrong with a stored container's settings (string keys), as
  messages; `[]` when nothing is.
  """
  @spec setting_errors(kind(), map()) :: [String.t()]
  def setting_errors(kind, node) do
    numbers =
      for key <- setting_keys(kind),
          Map.has_key?(@limits, key),
          value = Map.get(node, key),
          not is_nil(value),
          not (is_integer(value) and value in @limits[key]) do
        range = @limits[key]
        "#{key} is a whole number from #{range.first} to #{range.last}"
      end

    numbers ++ name_errors(node) ++ own_errors(kind, node)
  end

  defp name_errors(node) do
    case Map.get(node, "name") do
      nil -> []
      name when is_binary(name) and byte_size(name) in 1..100 -> []
      _other -> ["name is text of 1 to 100 characters"]
    end
  end

  defp own_errors(:throttle, node) do
    calls? = not is_nil(Map.get(node, "calls"))
    per? = not is_nil(Map.get(node, "per_ms"))

    [
      if(calls? != per?, do: "calls and per_ms go together"),
      if(not calls? and not per? and is_nil(Map.get(node, "max_concurrent")),
        do: "a throttle needs calls with per_ms, max_concurrent or both"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp own_errors(:circuit_breaker, node) do
    case Map.get(node, "on") do
      nil ->
        []

      [_ | _] = on when is_list(on) ->
        if Enum.all?(on, &(&1 in failure_kinds())),
          do: [],
          else: ["on lists outcomes of #{Enum.join(failure_kinds(), ", ")}"]

      _other ->
        ["on lists outcomes of #{Enum.join(failure_kinds(), ", ")}"]
    end
  end

  @doc """
  A container's settings as the gates read them (atom keys, defaults
  filled in), from a stored node. Call only on a node `setting_errors/2`
  passed.
  """
  @spec settings(kind(), map()) :: map()
  def settings(kind, node) do
    get = fn key -> Map.get(node, key, Map.get(node, Map.fetch!(@atoms, key))) end

    kind
    |> setting_keys()
    |> List.delete("name")
    |> Map.new(fn key -> {Map.fetch!(@atoms, key), with_default(key, get.(key))} end)
    |> then(fn settings ->
      if kind == :circuit_breaker and is_nil(settings.on),
        do: %{settings | on: default_failures()},
        else: settings
    end)
  end

  defp with_default(key, nil), do: default(key)
  defp with_default(_key, value), do: value

  @doc "The breaker settings' outcome vocabulary (`on`), as the Request step's retry names them."
  def failure_kinds, do: ~w(5xx 4xx connection timeout unavailable tls)

  @doc "The outcomes a breaker counts as failures when its `on` is not set."
  def default_failures, do: ~w(5xx connection timeout)

  @doc """
  Passes one outbound attempt through `guards`, waiting at most
  `timeout_ms` in all. `{:ok, passes}` lets the call go, and `leave/2`
  must follow with its outcome; `{:error, type, message, retry_in_ms}`
  refuses it, with when to try again (nil when the guard cannot tell).

  Options, for a Throttle or Circuit breaker step's hold on the rest of
  the exchange (`Plugins.ExchangeGuard`):

    * `owner`: the process the passes belong to, whose exit gives them
      back (default the caller);
    * `hold?`: the passes may be reported more than once, from more than
      one place, and only the first report counts (a breaker keeps even a
      closed pass, `CircuitBreaker`).
  """
  @spec enter([guard()], non_neg_integer(), keyword()) ::
          {:ok, list()} | {:error, String.t(), String.t(), pos_integer() | nil}
  def enter(guards, timeout_ms, opts \\ [])
  def enter([], _timeout_ms, _opts), do: {:ok, []}

  def enter(guards, timeout_ms, opts) do
    {breakers, throttles} = Enum.split_with(guards, &(&1.kind == :circuit_breaker))
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    owner = Keyword.get(opts, :owner, self())
    hold? = Keyword.get(opts, :hold?, false)

    with {:ok, passes} <- permit(breakers, owner, hold?, []) do
      acquire(throttles, deadline, owner, passes)
    end
  end

  defp permit([], _owner, _hold?, passes), do: {:ok, passes}

  defp permit([guard | rest], owner, hold?, passes) do
    case CircuitBreaker.permit(guard, owner, hold?) do
      {:ok, pass} ->
        permit(rest, owner, hold?, [pass | passes])

      {:error, retry_in_ms} ->
        leave(passes, :not_sent)

        {:error, "circuit_open",
         "circuit breaker #{guard.name} is open; calls are refused for #{seconds(retry_in_ms)} more",
         retry_in_ms}
    end
  end

  defp acquire([], _deadline, _owner, passes), do: {:ok, passes}

  defp acquire([guard | rest], deadline, owner, passes) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Throttle.acquire(guard, left, owner) do
      {:ok, pass} ->
        acquire(rest, deadline, owner, [pass | passes])

      {:error, reason, retry_in_ms} ->
        leave(passes, :not_sent)
        {:error, "throttled", "throttle #{guard.name}: #{reason}", retry_in_ms}
    end
  end

  @doc """
  What a step that the guards refused fails with besides its type: the
  status, 429 for a throttle (its limit is a rate) and 503 for an open
  circuit (its partner is down), and when to try again, which the answer
  sends as `Retry-After` (`Runner.Error`'s `retry_after_ms`).
  """
  @spec refusal(String.t(), pos_integer() | nil) :: %{
          status: 429 | 503,
          retry_after_ms: pos_integer() | nil
        }
  def refusal(type, retry_in_ms),
    do: %{status: if(type == "throttled", do: 429, else: 503), retry_after_ms: retry_in_ms}

  @doc "Reports an attempt's outcome to every guard it passed, and gives back its turn."
  @spec leave(list(), outcome()) :: :ok
  def leave(passes, outcome) do
    Enum.each(passes, fn
      {:throttle, _pid, _ref} = pass ->
        Throttle.release(pass, outcome)

      {:circuit_breaker, _pid, _ref} = pass ->
        CircuitBreaker.report(pass, outcome)

      # A hold the runner took from another plugin's step: skipped, not
      # raised, because it runs where the exchange ends.
      other ->
        Logger.error("[Guards] leave/2 skipped a pass it does not know: #{inspect(other)}")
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
  The pause a 429 or 503 asks for in its Retry-After, in milliseconds
  (the Request step's own retry waits it out, `Plugins.Request`): a
  delay in seconds or an HTTP date (RFC 9110 §10.2.3). nil when the
  response asks for none or the header cannot be read.
  """
  @spec retry_after_ms(outcome()) :: non_neg_integer() | nil
  def retry_after_ms({:response, status, headers}) when status in [429, 503] do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == "retry-after", do: parse_retry_after(String.trim(value))
    end)
  end

  def retry_after_ms(_outcome), do: nil

  defp parse_retry_after(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 ->
        seconds * 1000

      _other ->
        with {:ok, at} <- http_date(value) do
          max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0)
        end
    end
  end

  defp http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{_y, _m, _d}, {_h, _min, _s}} = erl ->
        {:ok, erl |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")}

      _bad ->
        nil
    end
  rescue
    _error -> nil
  end

  @doc "The process of a guard's state, started on first use."
  @spec whereis(module(), {String.t() | nil, String.t()}) :: pid()
  def whereis(module, key) do
    case Registry.lookup(__MODULE__.Registry, {module, key}) do
      [{pid, _value}] ->
        pid

      [] ->
        spec = {module, key}

        case DynamicSupervisor.start_child(__MODULE__.Supervisor, spec) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  @doc "The registered name of a guard's process."
  def via(module, key), do: {:via, Registry, {__MODULE__.Registry, {module, key}}}

  @doc """
  Every guard state on this node, for the screens that show them:
  `%{kind, tenant_id, name, state}` with the state each kind reports.
  """
  @spec list(String.t() | nil) :: [map()]
  def list(tenant_id) do
    __MODULE__.Registry
    |> Registry.select([
      {{{:"$1", {:"$2", :"$3"}}, :"$4", :_}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ])
    |> Enum.filter(fn {_module, tenant, _name, _pid} -> tenant == tenant_id end)
    |> Enum.flat_map(fn {module, tenant, name, pid} ->
      case module.info(pid) do
        {:ok, state} -> [%{kind: module.kind(), tenant_id: tenant, name: name, state: state}]
        :gone -> []
      end
    end)
    |> Enum.sort_by(&{&1.kind, &1.name})
  end

  defp seconds(ms) when ms < 1000, do: "#{ms} ms"
  defp seconds(ms), do: "#{Float.round(ms / 1000, 1)} s"
end
