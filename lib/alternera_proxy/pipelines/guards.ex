defmodule AlterneraProxy.Pipelines.Guards do
  @moduledoc """
  What the proxy needs of the Throttle and Circuit breaker gates, which live
  in two packages, each with its step plugin: `alternera_plugin_throttle`
  (`AlterneraProxy.Plugins.Throttle.Gate`) and
  `alternera_plugin_circuit_breaker`
  (`AlterneraProxy.Plugins.CircuitBreaker.Gate`). A behaviour the proxy
  declares, which each kind's gate implements, and the facade through
  which the containers reach them.

  A Throttle or Circuit breaker container (`type: throttle |
  circuit_breaker`) does not gate its body: it is a scope. `Runner.Prepare`
  prepares its settings (`settings/2`) and its kind's step plugin, an
  around plugin, as its wrapper; the runner hands the wrappers of every
  container around a step to the step (`context.guards`, innermost first,
  `Pipelines.Runner`), across Call and For each, and a step that calls out
  (`Plugins.Request`, `Pipelines.OutboundCall`) enters them around each
  outbound attempt (`Plugin.CallAdapter.enter_all/2` and `leave_all/3`).
  `Pipelines.FlowCheck` checks a container's settings with the vocabulary
  (`setting_keys/1`, `setting_errors/2`).

  `enter/3`, `leave/2` and `refusal/2` are not on that path. Their order
  across the two kinds is the one the plugins' ranks give: `enter/3` asks every
  breaker first, so an open circuit refuses before a throttle spends a turn
  on the call, then waits on every throttle in turn, in the time left; a
  throttle's refusal gives the breakers' passes back as not sent. A pass is
  tagged with its kind (`{:throttle, pid, ref}`, `{:circuit_breaker, pid,
  ref}`), and `leave/2` hands each to its own gate.

  The implementations are named by `config :alternera_proxy, :guards`, a
  map with one module per kind, which `config/config.exs` sets: the
  packages are shipped, and a build without them is not a supported one,
  because the containers need their gates. The packages depend on the SDK
  alone, so they implement these callbacks without naming the behaviour;
  `load!/0`, at boot, refuses a kind with no module or a module that is
  missing one. `retry_after_ms/1` is the proxy's own: the Request step's
  reading of a partner's Retry-After.
  """
  require Logger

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

  @typedoc "A refused attempt: `{:error, type, message, retry_in_ms}`."
  @type refused :: {:error, String.t(), String.t(), pos_integer() | nil}

  @kinds [:circuit_breaker, :throttle]

  # The type each kind refuses with.
  @refusals %{"throttled" => :throttle, "circuit_open" => :circuit_breaker}

  # The settings vocabulary, at save time and for the editors.
  @doc "The settings a container of the kind takes, beside `id`, `type`, `description`, `enabled` and `steps`."
  @callback setting_keys() :: [String.t()]

  @doc """
  What is wrong with a stored container's settings (string keys), as
  messages; `[]` when nothing is.
  """
  @callback setting_errors(map()) :: [String.t()]

  @doc "A setting's default, nil when it has none or is not the kind's."
  @callback default(String.t()) :: term()

  @doc "A numeric setting's allowed range, nil for a key that is not one of the kind's numbers."
  @callback limit(String.t()) :: Range.t() | nil

  @doc "The breaker settings' outcome vocabulary (`on`), as the Request step's retry names them. A breaker's only."
  @callback failure_kinds() :: [String.t()]

  @doc "The outcomes a breaker counts as failures when its `on` is not set. A breaker's only."
  @callback default_failures() :: [String.t()]

  @optional_callbacks failure_kinds: 0, default_failures: 0

  # The prepared settings.
  @doc """
  A container's settings as the gate reads them, from a stored node that
  `setting_errors/1` passed.
  """
  @callback settings(map()) :: map()

  # The gate.
  @doc """
  Passes one outbound attempt through `guards`, all of the kind, waiting
  at most `timeout_ms` in all: `{:ok, passes}`, which `leave/2` must
  follow, or a refusal with when to try again, after giving back what was
  taken. Options: `owner`, the process whose exit gives the passes back,
  and `hold?`, for a pass reported from more than one place.
  """
  @callback enter([guard()], non_neg_integer(), keyword()) :: {:ok, list()} | refused()

  @doc "Reports an attempt's outcome to every guard of the kind it passed, and gives back its turn."
  @callback leave(list(), outcome()) :: :ok

  @doc """
  What a step the kind refused fails with besides its type: the status
  (429 for `throttled`, 503 for `circuit_open`) and when to try again
  (`Runner.Error`'s `retry_after_ms`).
  """
  @callback refusal(String.t(), pos_integer() | nil) :: %{
              status: 100..599,
              retry_after_ms: pos_integer() | nil
            }

  @doc """
  Reads the implementations from `config :alternera_proxy, :guards` and
  checks each exports every callback its kind needs (a breaker's
  vocabulary too); raises otherwise, so a build without the gates stops at
  boot instead of failing the first container.
  """
  @spec load!() :: :ok
  def load! do
    modules = Application.get_env(:alternera_proxy, :guards)

    unless is_map(modules) do
      raise ArgumentError,
            "config :alternera_proxy, :guards is #{inspect(modules)}, not a map naming a " <>
              "module for each of #{inspect(@kinds)}: the Throttle and Circuit breaker " <>
              "containers need the alternera_plugin_throttle and " <>
              "alternera_plugin_circuit_breaker packages"
    end

    loaded = Map.new(@kinds, &{&1, checked!(&1, Map.get(modules, &1))})
    :persistent_term.put(__MODULE__, loaded)
  end

  defp checked!(kind, module) do
    unless is_atom(module) and module != nil and Code.ensure_loaded?(module) do
      raise ArgumentError,
            "config :alternera_proxy, :guards names #{inspect(module)} for #{kind}, which is " <>
              "not a loaded module: the #{kind} containers need the " <>
              "alternera_plugin_#{kind} package"
    end

    needed =
      if kind == :circuit_breaker,
        do: __MODULE__.behaviour_info(:callbacks),
        else: __MODULE__.behaviour_info(:callbacks) -- [failure_kinds: 0, default_failures: 0]

    case Enum.reject(needed, fn {name, arity} -> function_exported?(module, name, arity) end) do
      [] ->
        module

      missing ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera_proxy, :guards for #{kind} lacks " <>
                Enum.map_join(missing, ", ", fn {name, arity} -> "#{name}/#{arity}" end)
    end
  end

  # Before `load!/0` has run, at compile time (the MCP tool descriptions
  # list the container fields) or in a task that does not start the
  # application, the configured modules answer unchecked.
  defp impl(kind) do
    modules =
      case :persistent_term.get(__MODULE__, nil) do
        nil -> Application.fetch_env!(:alternera_proxy, :guards)
        modules -> modules
      end

    Map.fetch!(modules, kind)
  end

  @doc "See `c:setting_keys/0`."
  @spec setting_keys(kind()) :: [String.t()]
  def setting_keys(kind) when kind in @kinds, do: impl(kind).setting_keys()

  @doc "See `c:setting_errors/1`."
  @spec setting_errors(kind(), map()) :: [String.t()]
  def setting_errors(kind, node) when kind in @kinds, do: impl(kind).setting_errors(node)

  @doc "See `c:default/1`: the first kind's default for `key`, nil when neither has one."
  @spec default(String.t()) :: term()
  def default(key), do: Enum.find_value(@kinds, &impl(&1).default(key))

  @doc "See `c:limit/1`: the range of the kind whose number `key` is; raises for any other key."
  @spec limit(String.t()) :: Range.t()
  def limit(key) do
    Enum.find_value(@kinds, &impl(&1).limit(key)) ||
      raise ArgumentError, "#{inspect(key)} is not a numeric guard setting"
  end

  @doc "See `c:failure_kinds/0`."
  @spec failure_kinds() :: [String.t()]
  def failure_kinds, do: impl(:circuit_breaker).failure_kinds()

  @doc "See `c:default_failures/0`."
  @spec default_failures() :: [String.t()]
  def default_failures, do: impl(:circuit_breaker).default_failures()

  @doc "See `c:settings/1`."
  @spec settings(kind(), map()) :: map()
  def settings(kind, node) when kind in @kinds, do: impl(kind).settings(node)

  @doc """
  Passes one outbound attempt through `guards`, waiting at most
  `timeout_ms` in all: every breaker first, then every throttle in the
  time left (see the moduledoc). `{:ok, passes}`, which `leave/2` must
  follow, or a refusal with when to try again.
  """
  @spec enter([guard()], non_neg_integer(), keyword()) :: {:ok, list()} | refused()
  def enter(guards, timeout_ms, opts \\ [])
  def enter([], _timeout_ms, _opts), do: {:ok, []}

  def enter(guards, timeout_ms, opts) do
    {breakers, throttles} = Enum.split_with(guards, &(&1.kind == :circuit_breaker))
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    with {:ok, held} <- enter_kind(:circuit_breaker, breakers, timeout_ms, opts) do
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      case enter_kind(:throttle, throttles, left, opts) do
        {:ok, turns} ->
          {:ok, held ++ turns}

        {:error, _type, _message, _retry_in_ms} = refused ->
          leave(held, :not_sent)
          refused
      end
    end
  end

  defp enter_kind(_kind, [], _timeout_ms, _opts), do: {:ok, []}
  defp enter_kind(kind, guards, timeout_ms, opts), do: impl(kind).enter(guards, timeout_ms, opts)

  @doc "See `c:leave/2`: hands each pass to the gate of its kind."
  @spec leave(list(), outcome()) :: :ok
  def leave([], _outcome), do: :ok

  def leave(passes, outcome) do
    {known, unknown} = Enum.split_with(passes, &(pass_kind(&1) in @kinds))

    # A pass of no kind the proxy knows: skipped, not raised, because it
    # runs where the exchange ends.
    Enum.each(unknown, fn pass ->
      Logger.error("[Guards] leave/2 skipped a pass it does not know: #{inspect(pass)}")
    end)

    known
    |> Enum.group_by(&pass_kind/1)
    |> Enum.each(fn {kind, kind_passes} -> impl(kind).leave(kind_passes, outcome) end)
  end

  defp pass_kind({kind, _pid, _ref}), do: kind
  defp pass_kind(_other), do: nil

  @doc "See `c:refusal/2`: asks the kind that refuses with `type`."
  @spec refusal(String.t(), pos_integer() | nil) :: %{
          status: 100..599,
          retry_after_ms: pos_integer() | nil
        }
  def refusal(type, retry_in_ms) when is_map_key(@refusals, type),
    do: impl(Map.fetch!(@refusals, type)).refusal(type, retry_in_ms)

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
end
