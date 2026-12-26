defmodule Alternera.Specs.Brief do
  @moduledoc """
  A spec as short Markdown for an AI assistant (`Specs.Library.brief/1`):
  its name, summary and participants, its landscape when it has one (the
  flows with their path and pipeline, the data that moves), then each feature with its
  scenarios' sentences, their Given, When and Then when they have them,
  their question when they have one, and one word of proof in brackets
  (`Specs.Proof.word/1`).

  It is fed to a model every time, so it carries no ids, no timestamps and
  no test names.
  """

  alias Alternera.Landscape.FlowPath
  alias Alternera.Specs.Proof

  @doc "The Markdown of a spec as `Specs.Library.get/3` gives it."
  @spec render(map()) :: String.t()
  def render(view) do
    [
      "# #{view.spec.name}",
      view.spec.summary,
      participants(view.participants),
      landscape(view),
      Enum.map(view.features, &feature/1)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp participants([]), do: nil

  defp participants(participants),
    do: "Participants: " <> Enum.map_join(participants, ", ", &participant/1)

  defp participant(%{name: name, role: role, exists?: exists?}) do
    notes = Enum.reject([role, if(!exists?, do: "removed")], &is_nil/1)
    if notes == [], do: name, else: "#{name} (#{Enum.join(notes, ", ")})"
  end

  # Short on purpose: a line a flow, a line a data row.
  defp landscape(view) do
    flows = Map.get(view, :flows, [])
    data = Map.get(view, :data_rows, [])

    if flows == [] and data == [] do
      nil
    else
      pipelines = Map.new(view.pipelines, &{to_string(&1.id), &1.name})
      systems = Map.get(view, :systems, [])

      lines =
        Enum.map(flows, &flow(&1, systems, pipelines)) ++ Enum.map(data, &data_row/1)

      "## Landscape\n\n" <> Enum.join(lines, "\n")
    end
  end

  defp flow(flow, systems, pipelines) do
    built =
      if FlowPath.built?(flow),
        do: "pipeline #{Map.get(pipelines, flow["pipeline_id"], "not linked to the spec")}",
        else: "planned"

    "- Flow #{flow["name"]}: #{FlowPath.path_words(flow, systems, "spec")} (#{built})"
  end

  defp data_row(row) do
    ends =
      case {row["from"], row["to"]} do
        {nil, nil} -> ""
        {from, nil} -> ": from #{from}"
        {nil, to} -> ": to #{to}"
        {from, to} -> ": #{from} → #{to}"
      end

    notes = Enum.reject([row["sensitivity"]], &is_nil/1)

    "- Data #{row["what"]}#{ends}" <>
      if(notes == [], do: "", else: " (#{Enum.join(notes, ", ")})")
  end

  defp feature(%{name: name, scenarios: []}), do: "## #{name}\n\n(no scenarios yet)"

  defp feature(%{name: name, scenarios: scenarios}),
    do: "## #{name}\n\n" <> Enum.map_join(scenarios, "\n", &scenario/1)

  defp scenario(%{scenario: scenario, proof: proof}) do
    [
      "- #{scenario.text} [#{Proof.word(proof)}]",
      part("Given", Enum.join(scenario.given, "; ")),
      part("When", scenario.when),
      part("Then", Enum.join(scenario.then, "; ")),
      part("Question", scenario.question)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp part(_label, text) when text in [nil, ""], do: nil
  defp part(label, text), do: "  #{label}: #{text}"
end
