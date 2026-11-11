defmodule AlterneraProxyWeb.PipelinesLive.GuardText do
  @moduledoc """
  What the editors say about a Throttle or a Circuit breaker
  (`Pipelines.Guards`): its name, what it does, the one-line summary a
  card and the canvas show, and the settings its panels edit, each with
  its label, its input type and the default a blank field takes
  (`Guards.default/1`, `Guards.limit/1`). Read from a stored node (string
  keys), so the editor and the flow say the same.
  """

  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.Node

  @type kind :: :throttle | :circuit_breaker

  @failure_labels %{
    "5xx" => "5xx response",
    "4xx" => "4xx response",
    "connection" => "Connection failed",
    "timeout" => "Timeout",
    "unavailable" => "Unavailable",
    "tls" => "TLS failure"
  }

  @doc "A guard kind from its stored type, nil for any other."
  @spec kind(term()) :: kind() | nil
  def kind(type) when type in [:throttle, "throttle"], do: :throttle
  def kind(type) when type in [:circuit_breaker, "circuit_breaker"], do: :circuit_breaker
  def kind(_type), do: nil

  @doc "The container's name: Throttle, Circuit breaker."
  @spec name(kind()) :: String.t()
  def name(:throttle), do: "Throttle"
  def name(:circuit_breaker), do: "Circuit breaker"

  @doc "What the container does, in a sentence, for the add pickers."
  @spec description(kind()) :: String.t()
  def description(:throttle),
    do: "Its steps' outbound calls take turns: so many per period, so many at a time."

  def description(:circuit_breaker),
    do: "Refuses its steps' outbound calls for a while after the partner keeps failing."

  @doc "The help under the panel's title."
  @spec help(kind()) :: String.t()
  def help(:throttle),
    do:
      "Every outbound call of a Request step inside waits its turn: at most Calls per Period, at most Max at a time, or both. " <>
        "A call that gets no turn within Max wait fails throttled and is not sent. " <>
        "Containers with the same Name share their turns across the tenant's pipelines."

  def help(:circuit_breaker),
    do:
      "After Failures failed calls in a row the circuit opens: for Open for, the Request steps inside fail circuit_open without calling. " <>
        "Then Trial calls go through; a success closes it again. " <>
        "Containers with the same Name share one circuit across the tenant's pipelines."

  @doc """
  The settings a panel edits, in order, as `{field, label, input}`:
  `:text`, `:number` (its placeholder the default, else `placeholder`),
  or `:failures` (a checkbox per outcome).
  """
  @spec fields(kind()) :: [{String.t(), String.t(), :text | :number | :failures}]
  def fields(:throttle),
    do: [
      {"name", "Name", :text},
      {"calls", "Calls", :number},
      {"per_ms", "Period (ms)", :number},
      {"max_concurrent", "Max at a time", :number},
      {"max_wait_ms", "Max wait (ms)", :number}
    ]

  def fields(:circuit_breaker),
    do: [
      {"name", "Name", :text},
      {"failures", "Failures", :number},
      {"open_ms", "Open for (ms)", :number},
      {"trial_calls", "Trial calls", :number},
      {"on", "Counts as a failure", :failures}
    ]

  @doc "What a blank field takes, as a placeholder."
  @spec placeholder(kind(), String.t()) :: String.t()
  def placeholder(_kind, "name"), do: "its own"

  def placeholder(_kind, field) do
    case Guards.default(field) do
      nil -> "none"
      value -> to_string(value)
    end
  end

  @doc "A numeric setting's range, `{min, max}` as text, for the input's bounds."
  @spec range(String.t()) :: {String.t(), String.t()}
  def range(field) do
    range = Guards.limit(field)
    {Integer.to_string(range.first), Integer.to_string(range.last)}
  end

  @doc "The outcomes a breaker may count as failures, `{kind, label}`, in order."
  @spec failure_options() :: [{String.t(), String.t()}]
  def failure_options,
    do: Enum.map(Guards.failure_kinds(), &{&1, Map.fetch!(@failure_labels, &1)})

  @doc "The outcomes a breaker counts: its `on`, else the default."
  @spec failures_counted(term()) :: [String.t()]
  def failures_counted([_ | _] = on), do: on
  def failures_counted(_none), do: Guards.default_failures()

  @doc """
  The one-line summary of a stored node (string keys): a throttle's rate
  and concurrency (`25 per 5 s · 5 at a time`), a breaker's trip rule
  (`opens after 5 failures for 30 s`), after the shared name when set.
  nil for a throttle with no limit yet. A number may be text as the
  editor holds it; one that is not a whole number is left out.
  """
  @spec summary(kind(), map()) :: String.t() | nil
  def summary(kind, node) when is_map(node) do
    node = Node.with_settings_inline(node)

    parts =
      case kind do
        :throttle -> throttle_parts(node)
        :circuit_breaker -> [breaker_text(node)]
      end

    name =
      case node["name"] do
        name when is_binary(name) -> if String.trim(name) != "", do: String.trim(name)
        _none -> nil
      end

    case Enum.reject([name | parts], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp throttle_parts(node) do
    rate =
      case {number(node["calls"]), number(node["per_ms"])} do
        {calls, per} when is_integer(calls) and is_integer(per) -> "#{calls} per #{duration(per)}"
        _none -> nil
      end

    concurrent =
      case number(node["max_concurrent"]) do
        max when is_integer(max) -> "#{max} at a time"
        _none -> nil
      end

    [rate, concurrent]
  end

  defp breaker_text(node) do
    failures = integer_or(number(node["failures"]), Guards.default("failures"))
    open_ms = integer_or(number(node["open_ms"]), Guards.default("open_ms"))
    noun = if failures == 1, do: "failure", else: "failures"
    "opens after #{failures} #{noun} for #{duration(open_ms)}"
  end

  defp number(value) when is_integer(value), do: value

  defp number(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} -> integer
      _other -> nil
    end
  end

  defp number(_value), do: nil

  defp integer_or(value, _default) when is_integer(value), do: value
  defp integer_or(_value, default), do: default

  @doc "A duration in milliseconds in words: `250 ms`, `5 s`, `1.5 s`, `2 min`."
  @spec duration(non_neg_integer()) :: String.t()
  def duration(ms) when ms < 1000, do: "#{ms} ms"
  def duration(ms) when rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} min"
  def duration(ms) when rem(ms, 1000) == 0, do: "#{div(ms, 1000)} s"
  def duration(ms), do: "#{Float.round(ms / 1000, 1)} s"
end
