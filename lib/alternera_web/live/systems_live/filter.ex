defmodule AlterneraWeb.SystemsLive.Filter do
  @moduledoc """
  What the Systems page's filter keeps, for the list and the map alike.

  Each system becomes an entry with its figures over the window: the calls
  Alternera made to it (`calls_out`, `failed_out`), the calls its clients
  and sites made to Alternera (`calls_in`, `failed_in`; `ExternalSystem`'s
  `callers`), the pipelines those calls went through, and its state:

    * `"warn"`, something to look at: an open alert about it, or at least
      5% of at least 20 calls failed, either way;
    * `"quiet"`, no calls in the window;
    * `"ok"`, working normally.

  The filters are `find` (name, key, a host, the owner), `kind`, `owner`
  (a person's id, or `"none"`), `state`, `direction` (`"in"`: it calls
  Alternera, `"out"`: Alternera calls it) and `pipeline` (an id, or
  `"direct"` for calls no pipeline touched).

  The map keeps a call (a caller, a pipeline, a system called) when its
  pipeline passes and either end is a system the filter keeps; a caller
  that is no system's client or site is kept by `find` alone. A system the
  filter keeps that no kept call reaches is drawn too, on the right with
  no arrow, so the map shows every system the filter counts (not when a
  pipeline is picked: that asks for its calls). A side with
  more than #{8} nodes groups its systems into one node per kind (and the
  plain clients and sites into one), unless that group was opened.
  """

  import AlterneraWeb.SystemsLive.Components, only: [kind_label: 1, compact: 1, badge: 1]

  alias Alternera.Landscape.Avatar
  alias AlterneraWeb.Components.Picture

  alias Alternera.Landscape.Systems

  @group_above 8
  @days 7

  @empty %{
    "find" => "",
    "kind" => "",
    "owner" => "",
    "state" => "",
    "direction" => "",
    "pipeline" => ""
  }

  @doc "The filters with nothing set."
  def empty, do: @empty

  @doc "The filters of the address or of a change event's `filters`; unknown keys and values that are no text dropped."
  def from_params(params) when is_map(params) do
    given =
      for {key, value} <- params, is_map_key(@empty, key), is_binary(value), do: {key, value}

    Map.merge(@empty, Map.new(given))
  end

  @doc "The address's query for the filters: those that hold a value."
  def to_query(filters), do: Map.reject(filters, fn {_key, value} -> value in [nil, ""] end)

  @doc "How many filters hold a value."
  def count(filters), do: Enum.count(filters, fn {_key, value} -> value not in [nil, ""] end)

  @doc "A side of the map with more nodes than this is grouped."
  def group_above, do: @group_above

  # ── entries ─────────────────────────────────────────────────────────

  @doc """
  One entry per system, figures from `overview` (`{:ok, …}`, else none),
  open alerts from `open_alerts` (system id to count).
  """
  def entries(systems, overview, open_alerts \\ %{}) do
    rows = rows(overview)

    Enum.map(systems, fn system ->
      out = Enum.filter(rows, &(&1.system_id == system.id))
      callers = system.callers || []
      ins = Enum.filter(rows, &(caller_key(&1) in callers))
      calls_out = sum(out, :calls)
      failed_out = sum(out, :failed)
      calls_in = sum(ins, :calls)
      failed_in = sum(ins, :failed)

      %{
        system: system,
        owner: owner_of(system),
        calls_out: calls_out,
        failed_out: failed_out,
        calls_in: calls_in,
        failed_in: failed_in,
        calls: calls_out + calls_in,
        failed: failed_out + failed_in,
        in?: callers != [],
        out?: system.endpoints != [] or calls_out > 0,
        pipelines: MapSet.new(out ++ ins, & &1.pipeline_id),
        open_alerts: Map.get(open_alerts, system.id, 0),
        state:
          if(Map.get(open_alerts, system.id, 0) > 0,
            do: "warn",
            else: state(overview, calls_out, failed_out, calls_in, failed_in)
          )
      }
    end)
  end

  defp state({:ok, _overview}, calls_out, failed_out, calls_in, failed_in) do
    cond do
      failing?(calls_out, failed_out) or failing?(calls_in, failed_in) -> "warn"
      calls_out + calls_in == 0 -> "quiet"
      true -> "ok"
    end
  end

  defp state(_overview, _calls_out, _failed_out, _calls_in, _failed_in), do: nil

  defp failing?(calls, failed), do: calls >= 20 and failed / calls >= 0.05

  @doc "The words and badge colour of a state."
  def state_words("warn"), do: {"Something to look at", "orange"}
  def state_words("quiet"), do: {"No calls in #{@days} days", "gray"}
  def state_words("ok"), do: {"Working normally", "sky"}
  def state_words(_none), do: {"No figures", "gray"}

  @doc "The entries the filters keep, busiest first."
  def keep(entries, filters, overview) do
    entries
    |> Enum.filter(&passes?(&1, filters, overview))
    |> Enum.sort_by(&{-&1.calls, String.downcase(&1.system.name)})
  end

  defp passes?(entry, filters, overview) do
    find?(entry, filters["find"]) and kind?(entry, filters["kind"]) and
      owner?(entry, filters["owner"]) and
      state?(entry, filters["state"]) and direction?(entry, filters["direction"]) and
      pipeline?(entry, filters["pipeline"], overview)
  end

  defp find?(entry, find) do
    needle = String.downcase(String.trim(find || ""))
    system = entry.system

    needle == "" or
      Enum.any?(
        [
          system.name,
          system.key,
          system.description,
          entry.owner && entry.owner.name | Enum.map(system.endpoints, & &1.host_pattern)
        ],
        &(is_binary(&1) and String.contains?(String.downcase(&1), needle))
      )
  end

  defp kind?(_entry, blank) when blank in [nil, ""], do: true
  defp kind?(entry, kind), do: to_string(entry.system.kind) == kind

  defp owner?(_entry, blank) when blank in [nil, ""], do: true
  defp owner?(entry, "none"), do: is_nil(entry.owner)
  defp owner?(%{owner: nil}, _owner), do: false
  defp owner?(entry, owner), do: to_string(entry.owner.id) == owner

  defp state?(_entry, blank) when blank in [nil, ""], do: true
  defp state?(entry, state), do: entry.state == state

  defp direction?(_entry, blank) when blank in [nil, ""], do: true
  defp direction?(entry, "in"), do: entry.in?
  defp direction?(entry, "out"), do: entry.out?

  defp pipeline?(_entry, blank, _overview) when blank in [nil, ""], do: true
  defp pipeline?(entry, "direct", _overview), do: MapSet.member?(entry.pipelines, nil)
  defp pipeline?(entry, id, _overview), do: Enum.any?(entry.pipelines, &(to_string(&1) == id))

  # ── choices ─────────────────────────────────────────────────────────

  @doc "The filters' choices: kinds, owners, and the pipelines the calls went through."
  def options(systems, overview) do
    owners =
      systems
      |> Enum.map(&owner_of/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(&String.downcase(&1.name))
      |> Enum.map(&{&1.name, to_string(&1.id)})

    pipelines =
      case overview do
        {:ok, %{pipeline_names: names}} ->
          overview
          |> rows()
          |> Enum.map(& &1.pipeline_id)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.map(&{Map.get(names, &1, "A pipeline"), to_string(&1)})
          |> Enum.sort_by(&String.downcase(elem(&1, 0)))

        _other ->
          []
      end

    %{
      kinds:
        systems
        |> Enum.map(& &1.kind)
        |> Enum.uniq()
        |> Enum.map(&{kind_label(&1), to_string(&1)})
        |> Enum.sort(),
      owners: owners ++ [{"Nobody yet", "none"}],
      states: [
        {"Something to look at", "warn"},
        {"Working normally", "ok"},
        {"No calls in #{@days} days", "quiet"}
      ],
      directions: [{"Calls Alternera", "in"}, {"Is called through Alternera", "out"}],
      pipelines: pipelines ++ [{"No pipeline", "direct"}]
    }
  end

  # ── the map ─────────────────────────────────────────────────────────

  @doc """
  The map of what the filters keep: `%{left, right, flows, grouped?}` for
  `Picture.landscape/1`. `open` is the set of group keys opened.
  """
  def map(_systems, entries, overview, filters, open)

  def map(systems, entries, {:ok, data} = overview, filters, open) do
    by_id = Map.new(entries, &{&1.system.id, &1})

    kept =
      entries
      |> keep(Map.drop(filters, ["pipeline", "direction"]), overview)
      |> MapSet.new(& &1.system.id)

    direction = filters["direction"]
    plain_ok? = count(Map.drop(filters, ["find", "pipeline"])) == 0

    rows =
      overview
      |> rows()
      |> Enum.map(&Map.put(&1, :caller_system, Systems.of_caller(systems, caller_key(&1))))
      |> Enum.filter(fn row ->
        pipeline_row?(row, filters["pipeline"]) and
          ((direction != "in" and MapSet.member?(kept, row.system_id)) or
             (direction != "out" and caller_kept?(row, kept, plain_ok?, filters["find"], data)))
      end)

    left =
      rows
      |> Enum.group_by(&left_id/1)
      |> Enum.map(fn {id, rows} -> left_node(id, rows, by_id, data) end)

    right =
      rows
      |> Enum.group_by(& &1.system_id)
      |> Enum.flat_map(fn {id, rows} -> List.wrap(right_node(id, rows, by_id)) end)

    # Kept systems no kept call reaches: drawn with no arrow, on the side
    # they would be on with calls (the mockup's quiet systems): one that is
    # called through Alternera on the right, one that only calls it on the
    # left, never as called when nothing calls it.
    drawn = MapSet.new(left ++ right, & &1.id)

    quiet =
      if filters["pipeline"] in [nil, ""] do
        for entry <- keep(entries, Map.delete(filters, "pipeline"), overview),
            id = entry.system.id,
            not MapSet.member?(drawn, "system:" <> id),
            not MapSet.member?(drawn, "from:" <> id),
            do: entry
      else
        []
      end

    {quiet_left, quiet_right} = Enum.split_with(quiet, &calls_side?(&1, direction))
    left = left ++ Enum.map(quiet_left, &left_node("from:" <> &1.system.id, [], by_id, data))
    right = right ++ Enum.flat_map(quiet_right, &List.wrap(right_node(&1.system.id, [], by_id)))

    {left, left_ids} = group(left, "left", open)
    {right, right_ids} = group(right, "right", open)

    flows =
      rows
      |> Enum.group_by(& &1.pipeline_id)
      |> Enum.map(fn {pipeline_id, rows} ->
        %{
          id: pipeline_id || "direct",
          name:
            if(pipeline_id,
              do: Map.get(data.pipeline_names, pipeline_id, "A pipeline"),
              else: "No pipeline"
            ),
          from: rows |> Enum.map(&Map.fetch!(left_ids, left_id(&1))) |> Enum.uniq(),
          to:
            rows
            |> Enum.map(&Map.get(right_ids, "system:" <> &1.system_id))
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq(),
          calls: sum(rows, :calls)
        }
      end)
      |> Enum.sort_by(&(-&1.calls))
      |> Enum.take(8)

    %{
      left: left,
      right: right,
      flows: flows,
      grouped?: Enum.any?(left ++ right, & &1[:open]),
      systems: (Enum.filter(left, &String.starts_with?(&1.id, "from:")) ++ right) |> length()
    }
  end

  def map(_systems, _entries, _overview, _filters, _open),
    do: %{left: [], right: [], flows: [], grouped?: false, systems: 0}

  defp pipeline_row?(_row, blank) when blank in [nil, ""], do: true
  defp pipeline_row?(row, "direct"), do: is_nil(row.pipeline_id)
  defp pipeline_row?(row, id), do: to_string(row.pipeline_id) == id

  defp caller_kept?(%{caller_system: %{id: id}}, kept, _plain_ok?, _find, _data),
    do: MapSet.member?(kept, id)

  defp caller_kept?(row, _kept, plain_ok?, find, data) do
    needle = String.downcase(String.trim(find || ""))

    plain_ok? and needle != "" and
      String.contains?(String.downcase(caller_name(row, data)), needle)
  end

  # Whether a quiet system belongs with the callers: the direction filter
  # asks for them, or it calls Alternera and is not called through it.
  defp calls_side?(_entry, "in"), do: true
  defp calls_side?(_entry, "out"), do: false
  defp calls_side?(entry, _any), do: not entry.out?

  defp left_id(%{caller_system: %{id: id}}), do: "from:" <> id
  defp left_id(row), do: caller_key(row) || "name:" <> (row.client_name || "unknown")

  defp left_node("from:" <> id = node_id, rows, by_id, _data) do
    entry = Map.fetch!(by_id, id)
    calls = sum(rows, :calls)

    %{
      id: node_id,
      name: entry.system.name,
      badge: badge(entry.system.name),
      picture: Avatar.of(entry.system),
      owners: Picture.owners_of(entry.system),
      sub:
        "#{kind_label(entry.system.kind)} · " <>
          if(calls == 0,
            do: "no calls in #{@days} d",
            else: "#{compact(calls)} calls / #{@days} d"
          ),
      href: "/systems/#{entry.system.key}",
      kind: kind_label(entry.system.kind),
      warn: entry.state == "warn",
      calls: calls
    }
  end

  defp left_node(node_id, rows, _by_id, data) do
    name = caller_name(hd(rows), data)
    calls = sum(rows, :calls)

    %{
      id: node_id,
      name: name,
      badge: badge(name),
      sub: "client · #{compact(calls)} calls / #{@days} d",
      kind: nil,
      calls: calls
    }
  end

  defp right_node(id, rows, by_id) do
    case Map.get(by_id, id) do
      nil ->
        nil

      entry ->
        hosts = length(entry.system.endpoints)
        calls = sum(rows, :calls)

        %{
          id: "system:" <> id,
          name: entry.system.name,
          badge: badge(entry.system.name),
          picture: Avatar.of(entry.system),
          owners: Picture.owners_of(entry.system),
          sub:
            "#{hosts} #{if hosts == 1, do: "host", else: "hosts"} · " <>
              if(calls == 0,
                do: "no calls in #{@days} d",
                else: "#{compact(calls)} calls / #{@days} d"
              ),
          href: "/systems/#{entry.system.key}",
          kind: kind_label(entry.system.kind),
          warn: entry.state == "warn",
          calls: calls
        }
    end
  end

  # A side's nodes, busiest first, grouped by kind when there are more than
  # `@group_above` (a group of one stays itself), and where each node id
  # went: itself, or its group's id.
  defp group(nodes, side, open) do
    nodes = Enum.sort_by(nodes, &{-&1.calls, &1.name})

    if length(nodes) <= @group_above do
      {nodes, Map.new(nodes, &{&1.id, &1.id})}
    else
      nodes
      |> Enum.group_by(&(&1.kind || "Clients and sites"))
      |> Enum.sort_by(fn {_kind, members} -> -sum(members, :calls) end)
      |> Enum.reduce({[], %{}}, fn {kind, members}, {shown, ids} ->
        key = "#{side}:#{kind}"

        if length(members) == 1 or MapSet.member?(open, key) do
          {shown ++ members, Enum.reduce(members, ids, &Map.put(&2, &1.id, &1.id))}
        else
          calls = sum(members, :calls)

          node = %{
            id: "group:" <> key,
            name: "#{kind} · #{length(members)}",
            badge: to_string(length(members)),
            sub: "#{compact(calls)} calls · click to open",
            open: key,
            warn: Enum.any?(members, & &1[:warn]),
            calls: calls
          }

          {shown ++ [node], Enum.reduce(members, ids, &Map.put(&2, &1.id, node.id))}
        end
      end)
    end
  end

  # ── the calls ───────────────────────────────────────────────────────

  # Every caller-pipeline-system row of the calls in the window.
  defp rows({:ok, overview}) do
    Enum.flat_map(overview.calls.systems, fn {system_id, summary} ->
      Enum.map(summary.clients, &Map.put(&1, :system_id, system_id))
    end)
  end

  defp rows(_overview), do: []

  @doc "A call row's caller as a system keeps it: `client:<id>`, `site:<id>`, or nil."
  def caller_key(%{reverse_site_id: site}) when is_binary(site), do: "site:" <> site
  def caller_key(%{client_ref: "client:" <> _ = ref}), do: ref
  def caller_key(_row), do: nil

  defp caller_name(%{reverse_site_id: site}, data) when is_binary(site),
    do: Map.get(data.site_names, site, "A site")

  defp caller_name(%{client_name: name}, _data) when is_binary(name), do: name
  defp caller_name(_row, _data), do: "Unknown client"

  defp sum(rows, key), do: rows |> Enum.map(&(Map.get(&1, key) || 0)) |> Enum.sum()

  defp owner_of(system),
    do: Enum.find_value(system.roles || [], &(&1.part == :decides && &1.person))
end
