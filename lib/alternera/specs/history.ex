defmodule Alternera.Specs.History do
  @moduledoc """
  What changed on a spec, read from the versions its resources keep
  (`Spec.Version`, `Scenario.Version`, `Link.Version`: a snapshot after
  each change, with who made it).

  A version holds the whole record, so a change is the difference between
  a version and the one before it of the same record. The changes are then
  put together into **entries**, newest first: the versions one person (or
  one API key) wrote with less than a second between one and the next are
  one entry, which is how a single call reads as one change (a renamed
  heading and its scenarios, a whole-document write, a scenario added and
  its neighbours renumbered). The versions carry no transaction id, so
  two edits by one person within the same second are one entry too.

  A change that a built request brought (`Specs.Change`) carries that
  request's id and name on its versions. Such versions are an entry of
  their own, apart from what the same person wrote by hand around them,
  and the entry says so in `reason`: `%{request_id:, request_name:}`, nil
  for every other entry. `reason_words/1` says it ("from the request
  Orders to the ERP").

  Within an entry what merely follows from another change is left out: the
  scenarios a renamed heading takes with it, and the renumbering of the
  neighbours of a scenario that was added, removed or moved. Scenarios
  that only changed place under a heading are one change.

  Which tests prove a scenario (`ScenarioTest`) is not versioned, so a test
  linked to a scenario or taken off it is not in the history.

  A spec's flows and data rows are lists on the spec, so a change to them
  is read by comparing the two lists row by row, by the rows' ids: a row
  added, removed or changed is a change each; the same rows in another
  order are none.

  A person reads **topic** where the code says heading, so the words of a
  change (`what`) say topic.

  Five to eight queries whatever the number of entries: the spec, its
  three kinds of versions, the people, and the names of what the links
  point at and the flows name (one for each kind that was ever linked;
  a flow's systems and pipeline are read with the linked ones). Every version of the
  spec is read, since a change is known only against the version before
  it; `limit` cuts the entries given back.
  """

  import Ash.Expr, only: [ref: 1]

  require Ash.Query

  alias Alternera.Accounts.User
  alias Alternera.Specs.Link
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Targets
  alias Alternera.Specs.Writing

  @typedoc """
  One thing that changed: `kind`, `what` (a few words), `before` and
  `after` where there is wording, `details` (`{label, before, after}` for
  Given, When and Then) and `data`, what `History.Undo` needs.
  """
  @type change :: %{
          kind: atom(),
          what: String.t(),
          before: String.t() | nil,
          after: String.t() | nil,
          details: [{String.t(), String.t() | nil, String.t() | nil}],
          data: map()
        }

  @type entry :: %{
          id: String.t(),
          at: DateTime.t(),
          who: String.t(),
          changes: [change()],
          undoable?: boolean(),
          reason: %{request_id: String.t(), request_name: String.t() | nil} | nil
        }

  @default_limit 100
  @content ~w(text given when then question)a
  @detail_labels [given: "Given", when: "When", then: "Then"]
  @follows_from ~w(scenario_added scenario_removed scenario_moved)a
  @flow_ends ~w(from comes_through goes_through to)

  # A spec's landscape rows: the words of a change and the labels of a
  # row's parts, in the order they are said.
  @rows %{
    flows: %{
      word: "flow",
      main: "name",
      kinds: {:flow_added, :flow_removed, :flow_changed},
      labels: [
        {"name", "Name"},
        {"starts_when", "Starts when"},
        {"does", "Does"},
        {"from", "From"},
        {"comes_through", "Comes through"},
        {"goes_through", "Goes through"},
        {"to", "To"},
        {"no_caller", "No known caller"},
        {"pipeline_id", "Pipeline"}
      ]
    },
    data_rows: %{
      word: "data row",
      main: "what",
      kinds: {:data_row_added, :data_row_removed, :data_row_changed},
      labels: [
        {"what", "What"},
        {"from", "From"},
        {"to", "To"},
        {"sensitivity", "Sensitivity"},
        {"note", "Note"}
      ]
    }
  }

  @doc "How many entries `read/4` gives unless told otherwise."
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc """
  The spec's entries, newest first; at most `limit` of them (`:all` for
  every one). `{:error, :not_found}` when the actor reads no such spec.
  """
  @spec read(String.t(), term(), String.t(), keyword()) :: {:ok, [entry()]} | {:error, term()}
  def read(tenant_id, actor, spec_id, opts \\ []) do
    # The versions are read past their policies, so the spec is read as the
    # actor first: who may read the spec may read what happened to it.
    with {:ok, spec} <- Writing.fetch(Spec, tenant_id, actor, spec_id),
         {:ok, spec_rows} <- versions(Spec.Version, tenant_id, :version_source_id, spec.id),
         {:ok, scenario_rows} <- versions(Scenario.Version, tenant_id, :spec_id, spec.id),
         {:ok, link_rows} <- versions(Link.Version, tenant_id, :spec_id, spec.id),
         {:ok, people} <- people(spec_rows ++ scenario_rows ++ link_rows),
         {:ok, names} <- target_names(tenant_id, link_rows, spec_rows) do
      changes =
        raw(spec_rows, &spec_changes(&1, &2, names)) ++
          raw(scenario_rows, &scenario_changes/2) ++
          raw(link_rows, &link_changes(&1, &2, names))

      entries =
        changes
        |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.version_id})
        |> group()
        |> Enum.map(&entry(&1, people))
        |> Enum.reject(&(&1.changes == []))
        |> Enum.reverse()

      {:ok, limited(entries, Keyword.get(opts, :limit, @default_limit))}
    end
  end

  defp limited(entries, :all), do: entries
  defp limited(entries, limit), do: Enum.take(entries, limit)

  defp versions(resource, tenant_id, key, spec_id) do
    resource
    |> Ash.Query.filter(^ref(key) == ^spec_id)
    |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
    |> Ash.read(tenant: tenant_id, authorize?: false)
  end

  defp people(rows) do
    case rows |> Enum.map(& &1.user_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        {:ok, %{}}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :name, :email])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} -> {:ok, Map.new(users, &{&1.id, person(&1)})}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp person(%{name: name}) when is_binary(name) and name != "", do: name
  defp person(%{email: email}), do: to_string(email)

  defp target_names(tenant_id, link_rows, spec_rows) do
    flows = Enum.flat_map(spec_rows, &(get(&1.changes, :flows) || []))
    systems = for flow <- flows, key <- @flow_ends, id <- List.wrap(flow[key]), do: id
    pipelines = for %{"pipeline_id" => id} <- flows, do: id

    link_rows
    |> Enum.group_by(&kind(&1.changes), &get(&1.changes, :target_id))
    |> Map.update(:system, systems, &(&1 ++ systems))
    |> Map.update(:pipeline, pipelines, &(&1 ++ pipelines))
    |> Enum.reject(fn {_kind, ids} -> ids == [] end)
    |> Enum.reduce_while({:ok, %{}}, fn {kind, ids}, {:ok, names} ->
      case Targets.names(tenant_id, kind, Enum.uniq(ids)) do
        {:ok, found} -> {:cont, {:ok, Map.put(names, kind, found)}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # ── from versions to changes ───────────────────────────────────────

  # Each record's versions in order, each against the one before it.
  defp raw(rows, changes) do
    rows
    |> Enum.group_by(& &1.version_source_id)
    |> Enum.flat_map(fn {_source, versions} ->
      versions
      |> Enum.zip([nil | Enum.map(versions, & &1.changes)])
      |> Enum.flat_map(fn {version, before} ->
        version |> changes.(before) |> Enum.map(&stamp(&1, version))
      end)
    end)
  end

  defp stamp(change, version) do
    Map.merge(
      %{before: nil, after: nil, details: [], data: %{}},
      Map.merge(change, %{
        at: version.version_inserted_at,
        version_id: version.id,
        user_id: version.user_id,
        api_key_name: Map.get(version, :api_key_name),
        request_id: Map.get(version, :request_id),
        request_name: Map.get(version, :request_name)
      })
    )
  end

  defp spec_changes(%{version_action_type: :create} = version, _before, _names),
    do: [%{kind: :spec_created, what: "Created the spec", after: get(version.changes, :name)}]

  defp spec_changes(%{version_action_type: :destroy}, _before, _names), do: []
  defp spec_changes(_version, nil, _names), do: []

  defp spec_changes(version, before, names) do
    now = version.changes

    worded(:name_changed, "Renamed the spec", :name, before, now) ++
      worded(:summary_changed, "Changed the summary", :summary, before, now) ++
      heading_changes(get(before, :headings) || [], get(now, :headings) || []) ++
      row_changes(:flows, before, now, names) ++
      row_changes(:data_rows, before, now, names)
  end

  # The rows of one list against the list before, by id. A row from before
  # rows had ids has none and is compared whole.
  defp row_changes(field, before, now, names) do
    was = get(before, field) || []
    is = get(now, field) || []

    if was == is do
      []
    else
      %{word: word, main: main, kinds: {added, removed, changed}} = Map.fetch!(@rows, field)
      key = &(&1["id"] || &1)
      was_by = Map.new(was, &{key.(&1), &1})
      is_by = Map.new(is, &{key.(&1), &1})

      gone =
        for {row, index} <- Enum.with_index(was), not is_map_key(is_by, key.(row)) do
          %{
            kind: removed,
            what: "Removed the #{word}",
            before: row[main],
            data: %{field: field, row: row, index: index}
          }
        end

      new =
        for {row, index} <- Enum.with_index(is), not is_map_key(was_by, key.(row)) do
          %{
            kind: added,
            what: "Added the #{word}",
            after: row[main],
            data: %{field: field, id: row["id"], row: row, index: index}
          }
        end

      edited =
        for row <- is, old = was_by[key.(row)], old != nil and old != row do
          %{
            kind: changed,
            what: "Changed the #{word} #{old[main]}",
            details: row_details(field, old, row, names),
            data: %{field: field, id: row["id"], from: old, to: row}
          }
        end

      gone ++ new ++ edited
    end
  end

  defp row_details(field, old, row, names) do
    for {key, label} <- Map.fetch!(@rows, field).labels, old[key] != row[key] do
      {label, row_value(field, key, old[key], names), row_value(field, key, row[key], names)}
    end
  end

  defp row_value(_field, _key, nil, _names), do: nil

  defp row_value(:flows, key, ids, names) when key in ["from", "to"] and is_list(ids) do
    if ids == [],
      do: "Alternera itself",
      else: Enum.map_join(ids, ", ", &named(names, :system, &1))
  end

  defp row_value(:flows, key, id, names) when key in ["comes_through", "goes_through"],
    do: named(names, :system, id)

  defp row_value(:flows, "pipeline_id", id, names), do: named(names, :pipeline, id)
  defp row_value(:flows, "no_caller", "true", _names), do: "Yes"
  defp row_value(_field, _key, value, _names) when is_binary(value), do: value
  defp row_value(_field, _key, value, _names), do: inspect(value)

  defp named(names, kind, id), do: get_in(names, [kind, id]) || gone(Targets.word(kind))

  defp worded(kind, what, field, before, now) do
    case {get(before, field), get(now, field)} do
      {same, same} ->
        []

      {from, to} ->
        [%{kind: kind, what: what, before: from, after: to, data: %{from: from, to: to}}]
    end
  end

  defp heading_changes(same, same), do: []

  defp heading_changes(from, to) do
    case {from -- to, to -- from} do
      {[], []} ->
        [
          %{
            kind: :headings_reordered,
            what: "Put the topics in another order",
            before: Enum.join(from, ", "),
            after: Enum.join(to, ", "),
            data: %{from: from, to: to}
          }
        ]

      {[old], [new]} when length(from) == length(to) ->
        [
          %{
            kind: :heading_renamed,
            what: "Renamed a topic",
            before: old,
            after: new,
            data: %{from: old, to: new}
          }
        ]

      {removed, added} ->
        Enum.map(removed, &heading(:heading_removed, "Removed the topic", :before, &1, from)) ++
          Enum.map(added, &heading(:heading_added, "Added the topic", :after, &1, to))
    end
  end

  defp heading(kind, what, side, name, headings) do
    index = Enum.find_index(headings, &(&1 == name))
    Map.put(%{kind: kind, what: what, data: %{name: name, index: index}}, side, name)
  end

  defp scenario_changes(%{version_action_type: :create} = version, _before) do
    now = version.changes

    [
      %{
        kind: :scenario_added,
        what: "Added a scenario to #{get(now, :heading)}",
        after: get(now, :text),
        data: %{id: version.version_source_id, snapshot: snapshot(now)}
      }
    ]
  end

  defp scenario_changes(%{version_action_type: :destroy} = version, before) do
    was = before || version.changes

    [
      %{
        kind: :scenario_removed,
        what: "Removed a scenario from #{get(was, :heading)}",
        before: get(was, :text),
        data: %{snapshot: snapshot(was)}
      }
    ]
  end

  defp scenario_changes(_version, nil), do: []

  defp scenario_changes(version, before) do
    now = version.changes
    id = version.version_source_id

    reworded(id, before, now) ++
      detail(id, before, now) ++ question(id, before, now) ++ placed(id, before, now)
  end

  defp reworded(id, before, now) do
    case {get(before, :text), get(now, :text)} do
      {same, same} ->
        []

      {from, to} ->
        [
          %{
            kind: :scenario_reworded,
            what: "Reworded a scenario",
            before: from,
            after: to,
            data: %{id: id, text: to, fields: %{text: {from, to}}}
          }
        ]
    end
  end

  defp detail(id, before, now) do
    changed =
      for {field, label} <- @detail_labels,
          from = value(before, field),
          to = value(now, field),
          from != to,
          do: {field, label, from, to}

    case changed do
      [] ->
        []

      changed ->
        [
          %{
            kind: :scenario_detail_changed,
            what: "Changed how a scenario is understood",
            after: get(now, :text),
            details:
              Enum.map(changed, fn {_field, label, from, to} -> {label, said(from), said(to)} end),
            data: %{
              id: id,
              text: get(now, :text),
              fields: Map.new(changed, fn {field, _label, from, to} -> {field, {from, to}} end)
            }
          }
        ]
    end
  end

  defp question(id, before, now) do
    case {get(before, :question), get(now, :question)} do
      {same, same} ->
        []

      {from, to} ->
        {kind, what} = question_words(from, to)
        data = %{id: id, text: get(now, :text), fields: %{question: {from, to}}}
        [%{kind: kind, what: what, before: from, after: to, data: data}]
    end
  end

  defp question_words(nil, _to), do: {:question_asked, "Asked a question about a scenario"}

  defp question_words(_from, nil),
    do: {:question_cleared, "Marked a scenario's question as answered"}

  defp question_words(_from, _to), do: {:question_changed, "Changed a scenario's question"}

  defp placed(id, before, now) do
    text = get(now, :text)
    from = %{heading: get(before, :heading), position: get(before, :position)}
    to = %{heading: get(now, :heading), position: get(now, :position)}
    data = %{id: id, text: text, from: from, to: to}

    cond do
      from.heading != to.heading ->
        [
          %{
            kind: :scenario_moved,
            what: "Moved a scenario from #{from.heading} to #{to.heading}",
            after: text,
            data: data
          }
        ]

      from.position != to.position ->
        [%{kind: :scenario_reordered, what: "", data: data}]

      true ->
        []
    end
  end

  defp link_changes(version, before, names) do
    now = version.changes
    kind = kind(now)
    target = get(now, :target_id)
    word = Targets.word(kind)
    name = get_in(names, [kind, target]) || gone(word)
    data = %{kind: kind, target_id: target, name: name}

    case version.version_action_type do
      :create ->
        role = get(now, :role)
        change = %{kind: :linked, what: "Linked the #{word}", after: with_role(name, role)}
        [Map.put(change, :data, Map.put(data, :role, role))]

      :destroy ->
        role = get(before || now, :role)
        change = %{kind: :unlinked, what: "Unlinked the #{word}", before: with_role(name, role)}
        [Map.put(change, :data, Map.put(data, :role, role))]

      :update ->
        role_change(before, now, name, data)
    end
  end

  defp role_change(nil, _now, _name, _data), do: []

  defp role_change(before, now, name, data) do
    case {get(before, :role), get(now, :role)} do
      {same, same} ->
        []

      {from, to} ->
        [
          %{
            kind: :role_changed,
            what: "Changed the role of #{name}",
            before: role_words(from) || "No role",
            after: role_words(to) || "No role",
            data: Map.merge(data, %{from: from, to: to})
          }
        ]
    end
  end

  defp with_role(name, nil), do: name
  defp with_role(name, role), do: "#{name} (#{role_words(role)})"

  # A role as a person reads it elsewhere; one written freely before the
  # six roles stays as it was written.
  @role_words %{
    "sends" => "Sends",
    "receives" => "Receives",
    "sends_receives" => "Sends and receives",
    "looked_up" => "Looked up",
    "between" => Alternera.Landscape.FlowPath.between_label(),
    "other" => "Takes part"
  }

  defp role_words(nil), do: nil
  defp role_words(role), do: Map.get(@role_words, role, role)

  defp gone("API definition" = word), do: "An #{word} that is gone"
  defp gone(word), do: "A #{word} that is gone"

  # ── from changes to entries ────────────────────────────────────────

  # Changes in time order: one actor's, with less than a second from one
  # to the next, are one entry.
  defp group(changes) do
    Enum.chunk_while(changes, [], &chunk/2, fn
      [] -> {:cont, []}
      chunk -> {:cont, Enum.reverse(chunk), []}
    end)
  end

  defp chunk(change, []), do: {:cont, [change]}

  defp chunk(change, [last | _] = chunk) do
    if same_actor?(change, last) and DateTime.diff(change.at, last.at, :millisecond) < 1000,
      do: {:cont, [change | chunk]},
      else: {:cont, Enum.reverse(chunk), [change]}
  end

  defp same_actor?(one, other),
    do:
      one.user_id == other.user_id and one.api_key_name == other.api_key_name and
        one.request_id == other.request_id

  defp entry(changes, people) do
    last = List.last(changes)
    folded = fold(changes)

    %{
      id: last.version_id,
      at: last.at,
      who: Map.get(people, last.user_id) || last.api_key_name || "Someone",
      changes: Enum.map(folded, &Map.take(&1, [:kind, :what, :before, :after, :details, :data])),
      undoable?: Enum.any?(folded, &(&1.kind != :spec_created)),
      reason: reason(last)
    }
  end

  defp reason(%{request_id: nil}), do: nil
  defp reason(%{request_id: id, request_name: name}), do: %{request_id: id, request_name: name}

  @doc "Why an entry was written, in words (\"from the request Orders to the ERP\"), or nil when it gives no reason."
  @spec reason_words(entry()) :: String.t() | nil
  def reason_words(%{reason: %{request_name: name}}) when is_binary(name) and name != "",
    do: "from the request #{name}"

  def reason_words(%{reason: %{}}), do: "from a request"
  def reason_words(_entry), do: nil

  defp fold(changes) do
    renames = for %{kind: :heading_renamed, data: data} <- changes, do: {data.from, data.to}
    follows? = Enum.any?(changes, &(&1.kind in @follows_from))

    changes
    |> Enum.reject(fn
      %{kind: :scenario_moved, data: data} -> {data.from.heading, data.to.heading} in renames
      %{kind: :scenario_reordered} -> follows?
      _change -> false
    end)
    |> reordered()
  end

  # The scenarios that only changed place, as one change for each heading.
  defp reordered(changes) do
    {places, others} = Enum.split_with(changes, &(&1.kind == :scenario_reordered))

    folded =
      places
      |> Enum.group_by(& &1.data.to.heading)
      |> Enum.map(fn {heading, [first | _] = moved} ->
        items =
          Enum.map(
            moved,
            &%{id: &1.data.id, from: &1.data.from.position, to: &1.data.to.position}
          )

        Map.merge(first, %{
          kind: :scenarios_reordered,
          what: "Put the scenarios of #{heading} in another order",
          data: %{heading: heading, items: items}
        })
      end)

    others ++ folded
  end

  # ── snapshots ──────────────────────────────────────────────────────

  @doc "The content of a scenario (`text`, `given`, `when`, `then`, `question`) as its versions hold it."
  @spec content(map()) :: map()
  def content(record), do: Map.new(@content, &{&1, value(record, &1)})

  defp snapshot(changes) do
    changes
    |> content()
    |> Map.merge(%{heading: get(changes, :heading), position: get(changes, :position)})
  end

  defp value(record, field) when field in [:given, :then], do: get(record, field) || []
  defp value(record, field), do: get(record, field)

  defp said(nil), do: nil
  defp said([]), do: nil
  defp said(lines) when is_list(lines), do: Enum.join(lines, "; ")
  defp said(text), do: text

  defp kind(changes) do
    case get(changes, :kind) do
      kind when is_binary(kind) -> Targets.parse_kind(kind)
      kind -> kind
    end
  end

  # A snapshot is a map under string keys; a record has atom keys.
  defp get(nil, _field), do: nil

  defp get(map, field) do
    case Map.fetch(map, Atom.to_string(field)) do
      {:ok, value} -> value
      :error -> Map.get(map, field)
    end
  end
end
