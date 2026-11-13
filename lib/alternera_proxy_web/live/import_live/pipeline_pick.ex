defmodule AlterneraProxyWeb.ImportLive.PipelinePick do
  @moduledoc """
  Choosing what of a file's pipelines to import, on the import page's
  preview: the file compared with what it is written over
  (`Importer.pick_sides/3`, `PipelinesLive.ReleaseCompare`), drawn with the
  comparison's own parts (`PipelinesLive.ReleaseCompareView`).

  A release file is compared with what is live, which activating it
  changes; any other file with what is saved here, under the page's import
  mode (Create only shows only the pipelines it creates: it skips the
  others whole).

  A ticked card is a pipeline the import writes, an unticked one is left
  out (and so out of a release); an unticked change of a changed pipeline
  is kept as it is here, live or saved. Every card and change starts
  ticked. The state holds what is left out (`left_out`, `taken_out`), the
  way the Workbench's comparison takes things out of a ready release,
  where a tick means "take out"; only the ticks read the other way.
  `apply_opts/1` hands both to `Importer.apply_import/4`.

  The cards stand in a tree by default, grouped as the Pipelines page's
  tree is by default (the tenant's Tree views setting, else the host), so a
  whole group can be ticked or unticked at once; a List view shows them flat. A group
  that is the only one at its level starts open, the others closed.

  Pure: the state is the page's, the events it handles the page's.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Settings
  alias AlterneraProxyWeb.Components.PickTree
  alias AlterneraProxyWeb.ImportLive.RecordPick
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
  alias AlterneraProxyWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraProxyWeb.PipelinesLive.ReleaseCompare
  alias AlterneraProxyWeb.PipelinesLive.ReleaseCompareView

  @type t :: map()

  @doc """
  The pick state for a file under `mode`, nothing ticked; `{:ok, nil}`
  for a file that holds no pipelines (a release always has its section);
  `{:error, message}` when the two sides cannot be read (logged where they
  are read).
  """
  @spec load(binary(), String.t(), term(), keyword()) :: {:ok, t() | nil} | {:error, String.t()}
  def load(data, tenant_id, actor, opts) do
    case Importer.pick_sides(data, tenant_id,
           actor: actor,
           keep_access: Keyword.get(opts, :keep_access, false),
           mode: Keyword.get(opts, :mode, :create_only)
         ) do
      {:ok, %{kind: :pipelines, names: names}} when map_size(names) == 0 ->
        {:ok, nil}

      {:ok, sides} ->
        {:ok,
         %{
           kind: sides.kind,
           mode: sides.mode,
           result: compare(sides),
           keys: MapSet.new(sides.keys),
           names: sides.names,
           calls: sides.calls,
           drafts: sides.drafts,
           open: MapSet.new(),
           lanes_open: MapSet.new(),
           texts: %{},
           left_out: MapSet.new(),
           taken_out: %{},
           view: :tree,
           group_by: Settings.get_default_pipeline_organize_by(tenant_id),
           groups_flipped: MapSet.new()
         }}

      {:error, errors} ->
        {:error, Enum.join(List.wrap(errors), " ")}
    end
  end

  # The cards and counts compare every pipeline the import writes, the
  # disabled ones of a plain file too (`:base_all`, `:file_all`); what runs
  # on each host compares only what is served. A plain file's pipeline it
  # turns off is changed, not leaving: it is counted under `:removed`
  # (Turned off) and not under `:changed`.
  defp compare(sides) do
    all = ReleaseCompare.compare(sides.base_all, as_base(sides.base_all, sides.file_all))
    served = ReleaseCompare.compare(sides.base, as_base(sides.base, sides.file))
    all = %{all | hosts: served.hosts, unchanged_hosts: served.unchanged_hosts}

    if sides.kind == :release do
      all
    else
      off =
        Enum.count(all.pipelines, fn entry ->
          entry.status == :changed and entry.from.enabled != false and entry.to.enabled == false
        end)

      %{all | counts: %{all.counts | changed: all.counts.changed - off, removed: off}}
    end
  end

  # The file holds no revisions, so a pipeline it holds as it is here would
  # count as changed ("another revision, the same content"): it takes the
  # revision here, and counts as the same.
  defp as_base(base, file) do
    revisions = Map.new(base, &{to_string(&1.id), &1.revision})

    same =
      for %{status: :changed, same_content?: true, id: id} <-
            ReleaseCompare.compare(base, file).pipelines,
          into: MapSet.new(),
          do: id

    Enum.map(file, fn record ->
      id = to_string(record.id)
      if id in same, do: %{record | revision: revisions[id]}, else: record
    end)
  end

  @doc "`fresh` with what `old` had ticked and open that it still holds."
  @spec carry_over(t() | nil, t() | nil) :: t() | nil
  def carry_over(nil, _old), do: nil
  def carry_over(fresh, nil), do: fresh

  def carry_over(fresh, old) do
    ids = MapSet.new(fresh.result.pipelines, & &1.id)

    %{
      fresh
      | open: MapSet.intersection(old.open, ids),
        left_out: MapSet.intersection(old.left_out, fresh.keys),
        taken_out: Map.take(old.taken_out, MapSet.to_list(ids)),
        view: old.view,
        groups_flipped: old.groups_flipped
    }
  end

  @doc "`:leave_out` and `:picks` for `Importer.apply_import/4`."
  @spec apply_opts(t() | nil) :: keyword()
  def apply_opts(nil), do: []

  def apply_opts(state) do
    picks =
      for {key, set} <- state.taken_out,
          not MapSet.member?(state.left_out, key),
          MapSet.size(set) > 0,
          into: %{},
          do: {key, MapSet.to_list(set)}

    [leave_out: MapSet.to_list(state.left_out), picks: picks]
  end

  @doc """
  Whether every pipeline of a release is left out, which would be a release
  of nothing. A plain file may leave out all of its pipelines.
  """
  @spec nothing_kept?(t() | nil) :: boolean()
  def nothing_kept?(%{kind: :release} = state), do: MapSet.subset?(state.keys, state.left_out)
  def nothing_kept?(_state), do: false

  # ---- Events --------------------------------------------------------------

  @doc "The state after one of the comparison's events; `:error` for one it does not know."
  @spec handle(String.t(), map(), t()) :: {:ok, t()} | :error
  def handle("toggle", %{"id" => id}, state),
    do: {:ok, %{state | open: RecordPick.flip(state.open, id)}}

  def handle("lane_all", %{"index" => index}, state) do
    case Integer.parse(index) do
      {index, ""} -> {:ok, %{state | lanes_open: RecordPick.flip(state.lanes_open, index)}}
      _invalid -> {:ok, state}
    end
  end

  def handle("text", %{"id" => id}, state) do
    texts =
      case {Map.get(state.texts, id), entry(state, id)} do
        {nil, %{status: :changed, from: old, to: new}} ->
          Map.put(state.texts, id, FlowHistory.text_diff(old, new))

        {nil, _not_changed} ->
          state.texts

        {_shown, _entry} ->
          Map.delete(state.texts, id)
      end

    {:ok, %{state | texts: texts}}
  end

  def handle("pick", %{"id" => id}, state) do
    if MapSet.member?(state.keys, id),
      do: {:ok, %{state | left_out: RecordPick.flip(state.left_out, id)}},
      else: {:ok, state}
  end

  # Tick all: every pipeline imported, or, when every one already is, all
  # left out.
  def handle("pick_all", _params, state),
    do:
      {:ok,
       %{
         state
         | left_out: PickTree.flip_group_out(state.left_out, MapSet.to_list(shown_keys(state)))
       }}

  # An opener and its Close go together (`ReleaseCompare` pairs them): a
  # pipeline holding one without the other is refused on save.
  def handle("take_out", %{"id" => id, "pick" => pick}, state) do
    set = Map.get(state.taken_out, id, MapSet.new())
    together = [pick | Map.get((entry(state, id) || %{pairs: %{}}).pairs, pick, [])]

    set =
      if MapSet.member?(set, pick),
        do: Enum.reduce(together, set, &MapSet.delete(&2, &1)),
        else: Enum.reduce(together, set, &MapSet.put(&2, &1))

    {:ok, %{state | taken_out: Map.put(state.taken_out, id, set)}}
  end

  def handle("pick_view", %{"view" => view}, state) when view in ~w(tree list),
    do: {:ok, %{state | view: String.to_existing_atom(view)}}

  def handle("pick_group_toggle", %{"path" => path}, state),
    do: {:ok, %{state | groups_flipped: RecordPick.flip(state.groups_flipped, path)}}

  def handle("pick_groups_open", %{"open" => open}, state),
    do: {:ok, %{state | groups_flipped: PickTree.flip_all(tree(state), open == "true")}}

  # A group's tick: all of its pipelines imported, or all left out when
  # they all are imported.
  def handle("pick_group", %{"path" => path}, state) do
    case PickTree.find(tree(state), path) do
      nil ->
        {:ok, state}

      group ->
        {:ok,
         %{state | left_out: PickTree.flip_group_out(state.left_out, group_keys(group, state))}}
    end
  end

  def handle(_event, _params, _state), do: :error

  defp entry(state, id), do: Enum.find(state.result.pipelines, &(&1.id == id))

  defp shown_keys(state),
    do: MapSet.new(for entry <- state.result.pipelines, entry.id in state.keys, do: entry.id)

  defp all_imported?(state) do
    shown = shown_keys(state)
    MapSet.size(shown) > 0 and MapSet.disjoint?(shown, state.left_out)
  end

  # ---- Tree ----------------------------------------------------------------

  @doc """
  The comparison's pipelines as a `PickTree`, grouped by the tenant's
  default keys that some pipeline carries, else the host. `host` and
  `name` are read as the Pipelines tree reads them: the `host` label,
  else the host pattern; the name.
  """
  @spec tree(t()) :: [PickTree.tree_node()]
  def tree(state) do
    entries = state.result.pipelines
    PickTree.build(entries, tree_keys(state), &label_value/2)
  end

  defp tree_keys(state),
    do: PickTree.keys(Map.get(state, :group_by), state.result.pipelines, &label_value/2, "host")

  @doc "An entry's value for a grouping key, read off the side the import writes."
  @spec label_value(map(), String.t()) :: String.t() | nil
  def label_value(entry, "name"), do: entry.name
  def label_value(entry, key), do: record_label(entry.to || entry.from || %{}, key)

  @doc "A pipeline record's value for a grouping key, as the Pipelines tree reads it."
  @spec record_label(map(), String.t()) :: String.t() | nil
  def record_label(record, "host") do
    Enum.find(
      [(Map.get(record, :labels) || %{})["host"], Map.get(record, :host_pattern)],
      &(&1 not in [nil, ""])
    )
  end

  def record_label(record, "name"), do: Map.get(record, :name)

  def record_label(record, key) do
    case (Map.get(record, :labels) || %{})[key] do
      nil -> nil
      value -> to_string(value)
    end
  end

  defp group_keys(group, state), do: for(e <- group.items, e.id in state.keys, do: e.id)

  # ---- Notes ---------------------------------------------------------------

  @doc """
  What to know before importing what is ticked: a kept pipeline of a
  release whose save here is not what is live, which the import writes
  over, and a kept one that calls one left out.
  """
  @spec notes(t()) :: [String.t()]
  def notes(state) do
    kept = MapSet.difference(state.keys, state.left_out)

    drafts =
      for {key, revision} <- Enum.sort(state.drafts), key in kept do
        "#{state.names[key]}: what is saved here (revision #{revision}) is not what is live; " <>
          "the import writes over it."
      end

    calls =
      for {key, called} <- Enum.sort(state.calls),
          key in kept,
          callee <- called,
          callee in state.left_out do
        "#{state.names[key]} calls #{state.names[callee]}, which is left out: " <>
          cond do
            String.starts_with?(callee, "name:") or not uuid?(callee) ->
              "the call finds nothing until it is imported."

            state.kind == :release ->
              "the call runs what is live of it here."

            true ->
              "the call runs the one here as it is."
          end
      end

    drafts ++ calls
  end

  defp uuid?(key), do: match?({:ok, _uuid}, Ecto.UUID.cast(key))

  # ---- Component -----------------------------------------------------------

  attr :state, :map, required: true

  @doc "The comparison with its ticks, under the import's preview."
  def section(assigns) do
    assigns =
      assign(assigns,
        prefix:
          if(assigns.state.kind == :release, do: "import-release", else: "import-pipelines"),
        here: if(assigns.state.kind == :release, do: "live", else: "saved"),
        all?: all_imported?(assigns.state),
        view: Map.get(assigns.state, :view, :tree),
        notes: notes(assigns.state),
        left_out: MapSet.size(assigns.state.left_out),
        changes:
          assigns.state.taken_out
          |> Enum.reject(fn {key, _set} -> MapSet.member?(assigns.state.left_out, key) end)
          |> Enum.map(fn {_key, set} -> MapSet.size(set) end)
          |> Enum.sum()
      )

    nodes =
      if assigns.view == :tree,
        do: tree(assigns.state),
        else: Enum.map(assigns.state.result.pipelines, &{:item, &1})

    assigns =
      assign(assigns,
        nodes: nodes,
        grouped?: match?([{:group, _} | _], nodes),
        tree_keys: tree_keys(assigns.state)
      )

    ~H"""
    <div id={"#{@prefix}-pick"} class="space-y-4 mb-6">
      <p class="text-sm text-gray-600 dark:text-gray-300">{intro(@state)}</p>

      <div id={"#{@prefix}-counts"} class="grid grid-cols-2 sm:grid-cols-4 gap-3">
        <ReleaseCompareView.count
          id={"#{@prefix}-count-added"}
          label="New"
          value={@state.result.counts.added}
        />
        <ReleaseCompareView.count
          id={"#{@prefix}-count-changed"}
          label="Changed"
          value={@state.result.counts.changed}
        />
        <ReleaseCompareView.count
          id={"#{@prefix}-count-removed"}
          label={if @state.kind == :release, do: "Leaving", else: "Turned off"}
          value={@state.result.counts.removed}
        />
        <ReleaseCompareView.count
          id={"#{@prefix}-count-same"}
          label="The same"
          value={@state.result.counts.same}
        />
      </div>

      <.alternera_section
        title="What runs, by host"
        description={lanes_text(@state)}
        padding="compact"
      >
        <p
          :if={@state.result.hosts == []}
          id={"#{@prefix}-hosts-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          No host runs anything different.
        </p>
        <div :if={@state.result.hosts != []} class="space-y-3">
          <ReleaseCompareView.lane
            :for={{lane, index} <- Enum.with_index(@state.result.hosts)}
            id={"#{@prefix}-host-#{index}"}
            lane={lane}
            index={index}
            all={MapSet.member?(@state.lanes_open, index)}
          />
        </div>
        <p
          :if={@state.result.unchanged_hosts > 0}
          class="mt-3 text-xs text-gray-500 dark:text-gray-400"
        >
          {ReleaseCompareView.hosts_same(@state.result.unchanged_hosts)}
        </p>
      </.alternera_section>

      <.alternera_section title="Pipelines" padding="compact">
        <div
          :if={@state.result.pipelines != []}
          id={"#{@prefix}-edit"}
          class="mb-3 flex flex-wrap items-center gap-2 text-sm"
        >
          <label class="inline-flex items-center gap-2 text-gray-600 dark:text-gray-300">
            <input
              type="checkbox"
              id={"#{@prefix}-pick-all"}
              checked={@all?}
              phx-click="pick_all"
              class="alternera-check"
            /> Tick the pipelines to import; untick one to leave it out.
          </label>
          <span class="flex-1"></span>
          <span id={"#{@prefix}-left-out"} class="text-xs text-gray-500 dark:text-gray-400">
            {left_out_text(@left_out, @changes, @here)}
          </span>
        </div>
        <p
          :if={@state.result.pipelines == []}
          id={"#{@prefix}-pipelines-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          {none_text(@state)}
        </p>
        <PickTree.view_bar
          :if={@state.result.pipelines != []}
          id={"#{@prefix}-view"}
          view={@view}
          grouped={@grouped?}
          keys={@tree_keys}
          view_event="pick_view"
          open_event="pick_groups_open"
        />
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <.tree_nodes nodes={@nodes} state={@state} prefix={@prefix} here={@here} />
        </div>
      </.alternera_section>

      <.callout :if={@notes != []} id={"#{@prefix}-notes"} kind={:warning}>
        <ul class="list-disc pl-5 space-y-1">
          <li :for={note <- @notes}>{note}</li>
        </ul>
      </.callout>
    </div>
    """
  end

  attr :nodes, :list, required: true
  attr :state, :map, required: true
  attr :prefix, :string, required: true
  attr :here, :string, required: true

  defp tree_nodes(assigns) do
    ~H"""
    <%= for node <- @nodes do %>
      <%= case node do %>
        <% {:item, entry} -> %>
          <ReleaseCompareView.pipeline
            id={"#{@prefix}-pipeline-#{ReleaseCompareView.dom_safe(entry.id)}"}
            entry={entry}
            open={MapSet.member?(@state.open, entry.id)}
            text={Map.get(@state.texts, entry.id)}
            pickable={entry.id in @state.keys}
            picked={not MapSet.member?(@state.left_out, entry.id)}
            pick_label={"Import #{entry.name}"}
            split={not MapSet.member?(@state.left_out, entry.id)}
            split_hint={"Untick a change to leave it out: it stays as it is #{@here} here."}
            change_label="Import this change"
            taken_out={Map.get(@state.taken_out, entry.id)}
            ticks_take
            canvas={false}
          />
        <% {:group, group} -> %>
          <% keys = group_keys(group, @state) %>
          <PickTree.group_row
            id={"#{@prefix}-group-#{group.dom_id}"}
            group={group}
            open={PickTree.open?(group, @state.groups_flipped)}
            tickable={length(keys)}
            ticked={Enum.count(keys, &(not MapSet.member?(@state.left_out, &1)))}
            tick_label={"Import every pipeline with #{group.key} #{group.value}"}
            tick_event="pick_group"
            toggle_event="pick_group_toggle"
            ticked_word="imported"
          >
            <:badges>
              <FlowHistoryPanel.diff_badge
                :for={{status, count} <- statuses(group)}
                mark={status}
                count={count}
              />
            </:badges>
            <.tree_nodes nodes={group.children} state={@state} prefix={@prefix} here={@here} />
          </PickTree.group_row>
      <% end %>
    <% end %>
    """
  end

  defp statuses(group),
    do: group.items |> Enum.map(& &1.status) |> Enum.frequencies() |> Enum.sort()

  defp intro(%{kind: :release}),
    do:
      "What activating the imported release changes for traffic here, compared with what is live."

  defp intro(%{mode: :create_only}),
    do:
      "The pipelines the import creates, compared with what is saved here. " <>
        "Create only skips the pipelines this tenant has already."

  defp intro(_state),
    do: "What the import writes over the pipelines saved here, under the import mode below."

  defp lanes_text(%{kind: :release}),
    do:
      "The pipelines each host pattern runs, in evaluation order, with all of the file imported."

  defp lanes_text(_state),
    do:
      "The pipelines each host pattern runs as saved, in evaluation order, " <>
        "before and after the import."

  defp none_text(%{kind: :release}),
    do: "The file holds what is live here: importing changes nothing for traffic."

  defp none_text(%{mode: :create_only}),
    do: "The file has no pipeline this tenant does not have: Create only skips them all."

  defp none_text(_state), do: "The file holds what is saved here: importing changes no pipeline."

  defp left_out_text(0, 0, _here), do: "Everything is imported."
  defp left_out_text(pipelines, 0, _here), do: "#{pipelines} pipeline(s) left out."
  defp left_out_text(0, changes, here), do: "#{changes} change(s) kept as #{here}."

  defp left_out_text(pipelines, changes, here),
    do: "#{pipelines} pipeline(s) left out, #{changes} change(s) kept as #{here}."
end
