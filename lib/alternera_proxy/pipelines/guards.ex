defmodule AlterneraProxy.Pipelines.Guards do
  @moduledoc """
  What the proxy needs of the Throttle and Circuit breaker gates, which live
  in the `alternera_plugin_guards` package with the two step plugins
  (`AlterneraProxy.Plugins.Guards.Gate`): a behaviour the proxy declares,
  and the facade through which the containers reach the implementation.

  A Throttle or Circuit breaker container (`type: throttle |
  circuit_breaker`) does not gate its body: it is a scope. The runner hands
  the guards of every container around a step to the step
  (`context.guards`, innermost first, `Pipelines.Runner`), across Call and
  For each, and a step that calls out (`Plugins.Request`) passes each
  outbound attempt through them: `enter/3` before the call, `leave/2` with
  what came back. `Pipelines.FlowCheck` checks a container's settings with
  the vocabulary (`setting_keys/1`, `setting_errors/2`), and
  `Runner.Prepare` prepares them (`settings/2`).

  The implementation is named by `config :alternera_proxy, :guards`, which
  `config/config.exs` sets: the package is shipped, and a build without it
  is not a supported one, because the containers need its gates. The
  package depends on the SDK alone, so it implements these callbacks
  without naming the behaviour; `load!/0`, at boot, refuses a module that
  is missing one. `retry_after_ms/1` is the proxy's own: the Request
  step's reading of a partner's Retry-After.
  """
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

  # The settings vocabulary, at save time and for the editors.
  @doc "The settings a container of `kind` takes, beside `id`, `type`, `description`, `enabled` and `steps`."
  @callback setting_keys(kind()) :: [String.t()]

  @doc """
  What is wrong with a stored container's settings (string keys), as
  messages; `[]` when nothing is.
  """
  @callback setting_errors(kind(), map()) :: [String.t()]

  @doc "A setting's default, nil when it has none."
  @callback default(String.t()) :: term()

  @doc "A numeric setting's allowed range."
  @callback limit(String.t()) :: Range.t()

  @doc "The breaker settings' outcome vocabulary (`on`), as the Request step's retry names them."
  @callback failure_kinds() :: [String.t()]

  @doc "The outcomes a breaker counts as failures when its `on` is not set."
  @callback default_failures() :: [String.t()]

  # The prepared settings.
  @doc """
  A container's settings as the gates read them, from a stored node that
  `setting_errors/2` passed.
  """
  @callback settings(kind(), map()) :: map()

  # The gates.
  @doc """
  Passes one outbound attempt through `guards`, waiting at most
  `timeout_ms` in all: `{:ok, passes}`, which `leave/2` must follow, or a
  refusal with when to try again. Options: `owner`, the process whose exit
  gives the passes back, and `hold?`, for a pass reported from more than one
  place.
  """
  @callback enter([guard()], non_neg_integer(), keyword()) :: {:ok, list()} | refused()

  @doc "Reports an attempt's outcome to every guard it passed, and gives back its turn."
  @callback leave(list(), outcome()) :: :ok

  @doc """
  What a refused step fails with besides its type: the status (429 for
  `throttled`, 503 for `circuit_open`) and when to try again
  (`Runner.Error`'s `retry_after_ms`).
  """
  @callback refusal(String.t(), pos_integer() | nil) :: %{
              status: 100..599,
              retry_after_ms: pos_integer() | nil
            }

  @doc """
  Reads the implementation from `config :alternera_proxy, :guards` and
  checks it exports every callback; raises otherwise, so a build without the
  gates stops at boot instead of failing the first container.
  """
  @spec load!() :: :ok
  def load! do
    module = Application.get_env(:alternera_proxy, :guards)

    unless is_atom(module) and module != nil and Code.ensure_loaded?(module) do
      raise ArgumentError,
            "config :alternera_proxy, :guards names #{inspect(module)}, which is not a " <>
              "loaded module: the Throttle and Circuit breaker containers need the " <>
              "alternera_plugin_guards package"
    end

    case Enum.reject(__MODULE__.behaviour_info(:callbacks), fn {name, arity} ->
           function_exported?(module, name, arity)
         end) do
      [] ->
        :persistent_term.put(__MODULE__, module)

      missing ->
        raise ArgumentError,
              "#{inspect(module)} under :alternera_proxy, :guards lacks " <>
                Enum.map_join(missing, ", ", fn {name, arity} -> "#{name}/#{arity}" end)
    end
  end

  # Before `load!/0` has run, at compile time (the MCP tool descriptions
  # list the container fields) or in a task that does not start the
  # application, the configured module answers unchecked.
  defp impl do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> Application.fetch_env!(:alternera_proxy, :guards)
      module -> module
    end
  end

  @doc "See `c:setting_keys/1`."
  @spec setting_keys(kind()) :: [String.t()]
  def setting_keys(kind), do: impl().setting_keys(kind)

  @doc "See `c:setting_errors/2`."
  @spec setting_errors(kind(), map()) :: [String.t()]
  def setting_errors(kind, node), do: impl().setting_errors(kind, node)

  @doc "See `c:default/1`."
  @spec default(String.t()) :: term()
  def default(key), do: impl().default(key)

  @doc "See `c:limit/1`."
  @spec limit(String.t()) :: Range.t()
  def limit(key), do: impl().limit(key)

  @doc "See `c:failure_kinds/0`."
  @spec failure_kinds() :: [String.t()]
  def failure_kinds, do: impl().failure_kinds()

  @doc "See `c:default_failures/0`."
  @spec default_failures() :: [String.t()]
  def default_failures, do: impl().default_failures()

  @doc "See `c:settings/2`."
  @spec settings(kind(), map()) :: map()
  def settings(kind, node), do: impl().settings(kind, node)

  @doc "See `c:enter/3`."
  @spec enter([guard()], non_neg_integer(), keyword()) :: {:ok, list()} | refused()
  def enter(guards, timeout_ms, opts \\ [])
  def enter([], _timeout_ms, _opts), do: {:ok, []}
  def enter(guards, timeout_ms, opts), do: impl().enter(guards, timeout_ms, opts)

  @doc "See `c:leave/2`."
  @spec leave(list(), outcome()) :: :ok
  def leave([], _outcome), do: :ok
  def leave(passes, outcome), do: impl().leave(passes, outcome)

  @doc "See `c:refusal/2`."
  @spec refusal(String.t(), pos_integer() | nil) :: %{
          status: 100..599,
          retry_after_ms: pos_integer() | nil
        }
  def refusal(type, retry_in_ms), do: impl().refusal(type, retry_in_ms)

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
