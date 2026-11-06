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

  A ticked card is a pipeline left out of the import (and so out of a
  release); a ticked change of a changed pipeline is kept as it is here,
  live or saved. That is how the Workbench's comparison takes things out
  of a ready release. `apply_opts/1` hands both to
  `Importer.apply_import/4`.

  Pure: the state is the page's, the events it handles the page's.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxyWeb.ImportLive.RecordPick
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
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
           taken_out: %{}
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
        taken_out: Map.take(old.taken_out, MapSet.to_list(ids))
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

  def handle("pick_all", _params, state) do
    shown = shown_keys(state)

    left_out =
      if all_left_out?(state),
        do: MapSet.difference(state.left_out, shown),
        else: MapSet.union(state.left_out, shown)

    {:ok, %{state | left_out: left_out}}
  end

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

  def handle(_event, _params, _state), do: :error

  defp entry(state, id), do: Enum.find(state.result.pipelines, &(&1.id == id))

  defp shown_keys(state),
    do: MapSet.new(for entry <- state.result.pipelines, entry.id in state.keys, do: entry.id)

  defp all_left_out?(state) do
    shown = shown_keys(state)
    MapSet.size(shown) > 0 and MapSet.subset?(shown, state.left_out)
  end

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
        all?: all_left_out?(assigns.state),
        notes: notes(assigns.state),
        left_out: MapSet.size(assigns.state.left_out),
        changes:
          assigns.state.taken_out
          |> Enum.reject(fn {key, _set} -> MapSet.member?(assigns.state.left_out, key) end)
          |> Enum.map(fn {_key, set} -> MapSet.size(set) end)
          |> Enum.sum()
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
            /> Tick the pipelines to leave out of the import.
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
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <ReleaseCompareView.pipeline
            :for={entry <- @state.result.pipelines}
            id={"#{@prefix}-pipeline-#{ReleaseCompareView.dom_safe(entry.id)}"}
            entry={entry}
            open={MapSet.member?(@state.open, entry.id)}
            text={Map.get(@state.texts, entry.id)}
            pickable={entry.id in @state.keys}
            picked={MapSet.member?(@state.left_out, entry.id)}
            pick_label={"Leave #{entry.name} out of the import"}
            split={not MapSet.member?(@state.left_out, entry.id)}
            split_hint={"Tick the changes to leave out: they stay as they are #{@here} here."}
            change_label={"Keep this as it is #{@here} here"}
            taken_out={Map.get(@state.taken_out, entry.id)}
            canvas={false}
          />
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
