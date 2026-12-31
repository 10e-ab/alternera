defmodule Alternera.Landscape.FlowPath do
  @moduledoc """
  Where a flow goes, among the systems of what holds it (a request, or a
  spec): what the picture draws, the flow tables show and the Markdown
  says. `Alternera.Intakes.FlowPath` is this for a request; a spec's
  brief calls it with `"spec"` as the owner, the word its sentences use.

  A flow's `from` and `to` are lists of system ids. Left out, `from` is
  every system that sends and `to` every system on the far side (all but
  the senders and the systems in between), as for a flow written before
  them; an empty list is none, the flow starting or ending in Alternera
  itself. Any system of the request but one in between may be named on
  either side: a sender named in `to` is drawn a second time on the far
  side, as a system that both sends and receives, so a line never runs
  back across Alternera.

  `comes_through` and `goes_through` each name one system in between
  (role `between`): on the way in, between the senders and Alternera, and
  on the way out, between Alternera and the receivers. A flow may use
  either, both or neither. A flow with a `pipeline_id` names the
  pipeline that runs it; any other is planned.

  `no_caller` ("true") marks a flow that nothing is known to start: an
  operation offered that no system calls yet. It has no start, whatever
  `from` holds, and its path begins "No known caller".
  """

  @between "In between"

  @doc "The label of the `between` role, as the request page and these sentences show it."
  @spec between_label() :: String.t()
  def between_label, do: @between

  @doc """
  Whether a system with this role sends: `sends`, or `sends_receives`, a
  system the data both comes from and goes to (one that sends records and
  is sent reports back, say). A flow that names no start starts at these.
  """
  @spec sends?(String.t() | nil) :: boolean()
  def sends?(role), do: role in ["sends", "sends_receives"]

  @doc "Whether nothing is known to start a flow (its `no_caller` mark)."
  def no_caller?(flow), do: flow["no_caller"] in ["true", true]

  @doc """
  Whether a flow names the pipeline that runs it. Whether that one works is
  another matter (`Alternera.Intakes.FlowStates`).
  """
  def named?(flow), do: is_binary(flow["pipeline_id"]) and flow["pipeline_id"] != ""

  @doc """
  Where a flow goes, among the request's `systems` (`%{id:, name:, role:}`):
  `from` and `to` (system maps), `comes_through` and `goes_through` (a
  system in between, or nil) and `off`, sentences on what the flow names
  but cannot be drawn: a system no longer in the request, a system in
  between named as where it starts or goes, or a `comes_through` or
  `goes_through` that is not a system in between. That part is left out
  of the picture (a middle system left out, the flow goes straight).
  """
  def flow_ends(flow, systems, owner \\ "request") do
    by_id = Map.new(systems, &{&1.id, &1})
    senders = Enum.filter(systems, &sends?(&1.role))
    others = Enum.reject(systems, &(&1.role in ["sends", "between"]))

    {from, from_off} =
      if no_caller?(flow),
        do: {[], []},
        else: side(flow["from"], by_id, senders, "starts at", owner)

    {to, to_off} = side(flow["to"], by_id, others, "goes to", owner)
    {comes, comes_off} = through(flow["comes_through"], by_id, "comes through", owner)
    {goes, goes_off} = through(flow["goes_through"], by_id, "goes through", owner)

    %{
      from: from,
      to: to,
      comes_through: comes,
      goes_through: goes,
      off: from_off ++ comes_off ++ goes_off ++ to_off
    }
  end

  defp side(ids, by_id, all, verb, owner) do
    if is_nil(ids) or ids == "" do
      {all, []}
    else
      ids = ids(ids)
      found = for id <- ids, %{role: role} = system <- [by_id[id]], role != "between", do: system
      gone = Enum.count(ids, &is_nil(by_id[&1]))
      between = for id <- ids, %{role: "between"} = system <- [by_id[id]], do: system.name

      off =
        if(gone > 0,
          do: ["#{verb} #{count(gone, "system")} no longer in this #{owner}"],
          else: []
        ) ++
          Enum.map(between, &"#{verb} #{&1}, which is #{@between}: pick it as what it passes")

      {found, off}
    end
  end

  defp through(id, by_id, verb, owner) when is_binary(id) and id != "" do
    case by_id[id] do
      %{role: "between"} = system -> {system, []}
      nil -> {nil, ["#{verb} a system no longer in this #{owner}"]}
      system -> {nil, ["#{verb} #{system.name}, which is not #{@between}"]}
    end
  end

  defp through(_none, _by_id, _verb, _owner), do: {nil, []}

  @doc "A flow's `from` or `to` as a list of ids: a list, or one id written by hand."
  def ids(ids) when is_list(ids), do: Enum.filter(ids, &(is_binary(&1) and &1 != ""))
  def ids(id) when is_binary(id) and id != "", do: [id]
  def ids(_none), do: []

  @doc """
  A flow's path in words, Alternera in its place:
  "Profisee → Message queue → Alternera → Shofia". A side left out is
  "Every sender" or "every system it reaches"; an empty one is Alternera
  itself, said once. A flow nothing is known to start begins "No known
  caller".
  """
  def path_words(flow, systems, owner \\ "request") do
    ends = flow_ends(flow, systems, owner)

    from =
      cond do
        no_caller?(flow) -> ["No known caller"]
        is_nil(flow["from"]) or flow["from"] == "" -> ["Every sender"]
        ids(flow["from"]) == [] -> []
        true -> [names_or(ends.from, "no system in the #{owner}")]
      end

    to =
      cond do
        is_nil(flow["to"]) or flow["to"] == "" -> ["every system it reaches"]
        ids(flow["to"]) == [] -> []
        true -> [names_or(ends.to, "no system in the #{owner}")]
      end

    Enum.join(
      from ++
        name_of(ends.comes_through) ++ ["Alternera"] ++ name_of(ends.goes_through) ++ to,
      " → "
    )
  end

  defp name_of(nil), do: []
  defp name_of(system), do: [system.name]

  defp names_or([], none), do: none
  defp names_or(systems, _none), do: Enum.map_join(systems, ", ", & &1.name)

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"
end
