defmodule Alternera.Testing.Simulator.Rules do
  @moduledoc """
  A run's answer rules, ready to ask: which rule a request falls under.

  The first rule whose host pattern (`Alternera.HostPattern`) and conditions
  (`Alternera.Matching`) hold for the request decides, on the request as it
  arrived: the host the client named and the head it sent, before a pipeline
  changes either. A request no rule matches falls under the rest, answered by
  the mocks chosen for it, by the recording, or by nothing.

  A rule answers with mocks, lets the request through to the real system, or
  answers with what was recorded for the call (`Simulator.Answers`).
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.Matching

  @rest "rest"

  @type rule :: %{
          id: String.t(),
          host: term(),
          conditions: [map()],
          answer: :mock | :real | :recorded,
          time_factor: float(),
          allow_writes: boolean()
        }

  @doc "The id the rest goes by in a run's result."
  @spec rest() :: String.t()
  def rest, do: @rest

  @doc "The stored `answer_rules` ready for `find/3`. The rows were checked when they were saved."
  @spec compile([map()]) :: [rule()]
  def compile(rows) do
    Enum.map(rows, fn row ->
      {:ok, host} = HostPattern.parse(row["host_pattern"])

      %{
        id: row["id"],
        host: host,
        conditions: Matching.conditions(row["conditions"]),
        answer: answer(row["answer"]),
        # How much of the recorded time a recorded answer takes.
        time_factor: (row["time_factor"] || 1) * 1.0,
        allow_writes: row["allow_writes"] == true
      }
    end)
  end

  defp answer("real"), do: :real
  defp answer("recorded"), do: :recorded
  defp answer(_mock), do: :mock

  @doc """
  The rule `request` falls under, or `:rest`. `variables` are what a
  `{{NAME}}` in a condition reads.
  """
  @spec find([rule()], map(), map()) :: rule() | :rest
  def find(rules, request, variables \\ %{}) do
    host = HostPattern.normalize(Map.get(request, :host) || "")

    Enum.find(rules, :rest, fn rule ->
      HostPattern.match?(rule.host, host) and conditions_hold?(rule, request, variables)
    end)
  end

  # `Matching` raises on a value it cannot read. `Simulation.Rows` refuses
  # those when they are saved; one that got past it matches nothing, rather
  # than end the connection its request came on.
  defp conditions_hold?(rule, request, variables) do
    Matching.all?(rule.conditions, request, variables: variables)
  rescue
    error ->
      Logger.error(
        "[Simulator] rule #{rule.id} matches nothing, its conditions could not be read: " <>
          inspect(error)
      )

      false
  end

  @doc """
  What of the requests in `sent`, `{host, method}` each, no rule covers. A
  rule, given as its parsed host and its conditions, covers a request when its
  host does, unless a condition on the method alone rules it out; `method` is
  set then. Other conditions cannot be judged by so little, and count as holding.
  """
  @spec uncovered([{term(), [map()]}], [{String.t(), String.t()}]) :: [
          %{host: String.t(), method: String.t() | nil, count: pos_integer()}
        ]
  def uncovered(rules, sent) do
    rules = for {host, conditions} <- rules, do: {host, method_conditions(conditions)}

    places =
      for {host, method} <- sent,
          on_host = Enum.filter(rules, fn {pattern, _} -> HostPattern.match?(pattern, host) end),
          not Enum.any?(on_host, fn {_, conditions} ->
            Matching.all?(conditions, %{method: method})
          end) do
        {host, if(on_host != [], do: method)}
      end

    for {host, method} = place <- Enum.uniq(places),
        do: %{host: host, method: method, count: Enum.count(places, &(&1 == place))}
  end

  defp method_conditions(conditions) do
    for %{"type" => "method"} = condition <- conditions,
        not Matching.needs_variables?([condition]),
        do: condition
  end

  @doc """
  Whether a request with `method` changes something at the other end, by the
  method alone: anything but GET, HEAD, OPTIONS and TRACE.
  """
  @spec write?(String.t()) :: boolean()
  def write?(method), do: method not in ["GET", "HEAD", "OPTIONS", "TRACE"]
end
