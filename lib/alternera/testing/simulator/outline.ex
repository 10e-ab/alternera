defmodule Alternera.Testing.Simulator.Outline do
  @moduledoc """
  What a simulation's rows and rules mean for its recorded window, for the
  setup page: the requests it would send, by method and host, each with the
  send row that takes it, the rules that would answer it (`answers`), and
  the calls it led to, each with the rule that would answer it.

  It is made from the kept copy grouped in the database by method, host and
  path (`Simulator.Kept`), the #{5_000} most frequent groups, so a window of
  millions of exchanges costs one query. With more groups than that the
  outline is `partial?`. The groups carry no headers: a row or rule with a
  condition on anything but the method, the address and the port is asked
  without it, and the outline is `approximate?`. A path is used to match and
  never shown: it may hold a secret.
  """

  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Kept
  alias Alternera.Testing.Simulator.Loader
  alias Alternera.Testing.Simulator.Rules

  @limit 5_000
  @addressed ~w(method path url host port protocol)

  @type t :: %{
          sent: [map()],
          partial?: boolean(),
          approximate?: boolean(),
          redacted: [%{field: String.t(), count: integer()}]
        }

  @doc "The outline of `simulation` as its rows and rules are now (saved or not)."
  @spec build(map()) :: t()
  def build(simulation) do
    rows = Loader.compile(Enum.filter(simulation.send_rows, &Rows.recorded?/1), %{})
    rest = %{id: Loader.rest(), volume: simulation.rest_volume * 1.0, compiled: nil}
    rules = Rules.compile(simulation.answer_rules)
    with_pipeline = pipelines(simulation)

    requests = Kept.heads(simulation.id, true, @limit)
    calls = Kept.led_to(simulation.id, @limit)

    led_to =
      calls
      |> Enum.group_by(
        &{&1.root_method, &1.root_host, &1.root_path},
        &Map.put(&1, :rule, rule(rules, simulation, &1))
      )

    sent =
      requests
      |> Enum.map(fn group ->
        row = Loader.row_of(rows, rest, Map.put(group, :request_headers, %{}))

        Map.merge(group, %{
          row: row.id,
          volume: row.volume,
          pipeline?: row.id in with_pipeline,
          # What answers the request itself when it is sent.
          rule: rule(rules, simulation, group)
        })
      end)
      |> Enum.group_by(&{&1.method, &1.host, &1.row})
      |> Enum.map(fn {{method, host, row}, groups} ->
        recorded = groups |> Enum.map(& &1.count) |> Enum.sum()
        volume = hd(groups).volume
        left_out = groups |> Enum.map(&left_out(&1)) |> Enum.sum()

        %{
          method: method,
          host: host,
          row: row,
          volume: volume,
          recorded: recorded,
          left_out: left_out,
          to_send: round((recorded - left_out) * volume),
          answers: answers(groups),
          calls:
            groups
            |> Enum.flat_map(&Map.get(led_to, {&1.method, &1.host, &1.path}, []))
            |> calls()
        }
      end)
      |> Enum.sort_by(&{-&1.recorded, &1.host, &1.method})

    %{
      sent: sent,
      partial?: length(requests) >= @limit or length(calls) >= @limit,
      approximate?: approximate?(simulation),
      redacted: Kept.redacted_fields(simulation.id)
    }
  end

  # Redacted requests go when their row has a pipeline, which is to write
  # the values; the others that cannot be sent never do.
  defp left_out(%{pipeline?: true} = group), do: group.unsendable - group.redacted
  defp left_out(group), do: group.unsendable

  defp pipelines(simulation) do
    rows = for row <- simulation.send_rows, Rows.recorded?(row), row["pipeline_id"], do: row["id"]
    if simulation.rest_pipeline_id, do: [Loader.rest() | rows], else: rows
  end

  defp rule(rules, simulation, call) do
    request =
      Loader.matched(%{method: call.method, url: call.url, host: call.host, path: call.path})

    case Rules.find(rules, request) do
      :rest -> %{id: Rules.rest(), answer: rest_answer(simulation)}
      rule -> %{id: rule.id, answer: to_string(rule.answer)}
    end
  end

  # What answers the sent requests of an entry, by rule, the most first.
  defp answers(groups) do
    groups
    |> Enum.group_by(& &1.rule)
    |> Enum.map(fn {rule, groups} ->
      %{
        rule: rule.id,
        answer: rule.answer,
        count: groups |> Enum.map(& &1.count) |> Enum.sum(),
        unanswerable: groups |> Enum.map(& &1.unanswerable) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(&{-&1.count, &1.rule})
  end

  defp rest_answer(%{rest_answer: "recorded"}), do: "recorded"
  defp rest_answer(%{rest_mock_ids: [_ | _]}), do: "mock"
  defp rest_answer(_simulation), do: "none"

  defp calls(calls) do
    calls
    |> Enum.group_by(&{&1.method, &1.host, &1.rule})
    |> Enum.map(fn {{method, host, rule}, groups} ->
      %{
        method: method,
        host: host,
        rule: rule.id,
        answer: rule.answer,
        count: groups |> Enum.map(& &1.count) |> Enum.sum(),
        unanswerable: groups |> Enum.map(& &1.unanswerable) |> Enum.sum()
      }
    end)
    |> Enum.sort_by(&{-&1.count, &1.host, &1.method})
  end

  defp approximate?(simulation) do
    (Enum.filter(simulation.send_rows, &Rows.recorded?/1) ++ simulation.answer_rules)
    |> Enum.flat_map(&types(&1["conditions"]))
    |> Enum.any?(&(&1 not in @addressed))
  end

  defp types(%{"type" => type}) when is_binary(type), do: [type]
  defp types(%{} = node), do: node |> Map.values() |> Enum.flat_map(&types/1)
  defp types(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &types/1)
  defp types(_leaf), do: []
end
