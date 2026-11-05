defmodule AlterneraProxyWeb.Workbench.ReleaseCompareItem do
  @moduledoc """
  Two sets of a tenant's pipelines compared, as a Workbench item
  (`AlterneraProxyWeb.Workbench.Item`), keyed
  `"release-compare:<from>..<to>"`, each side `live` (what everyone gets
  now), `saved` (what is stored) or a release's id. The Releases tab's
  Compare buttons open it (`workbench_key/2`): a ready release against what is live
  is what its Activate changes, what is live against an earlier release
  what a Roll back to it does.

  `load/2` reads both sides as `Pipelines.Releases.served/2` serves them,
  as the tab's user, who must be able to read the tenant's releases, and
  compares them (`PipelinesLive.ReleaseCompare`): counts, what runs on
  each host before and after, then a card per pipeline that differs, which
  opens to its steps, settings and match, its text diff on demand
  (`FlowHistory.text_diff/2`), and Open on canvas, the pipeline's flow tab
  on History comparing the two revisions. The sides are read once; the
  tab's state keeps which cards are open and the text diffs read.

  Choosing other sides opens another tab, so each comparison is a tab of
  its own and Back goes to the one before.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
  alias AlterneraProxyWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraProxyWeb.PipelinesLive.ReleaseCompare
  alias AlterneraProxyWeb.Workbench

  @log "Workbench.ReleaseCompareItem"

  @doc ~s(The tab's key comparing `from` with `to`: `"live"`, `"saved"` or a release's id.)
  @spec workbench_key(String.t(), String.t()) :: String.t()
  def workbench_key(from, to), do: "release-compare:#{from}..#{to}"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraProxyWeb.Workbench.Item
  def type, do: "release-compare"

  @impl AlterneraProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _from, _to}, parse_id(id))

  defp parse_id(id) do
    with [from, to] <- String.split(id, "..", parts: 2),
         true <- side?(from) and side?(to) and from != to do
      {:ok, from, to}
    else
      _invalid -> :error
    end
  end

  defp side?(side) when side in ["live", "saved"], do: true
  defp side?(side), do: match?({:ok, _uuid}, Ecto.UUID.cast(side))

  @impl AlterneraProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with {:ok, from, to} <- parse_id(id),
         {:ok, releases} <- read_releases(tenant_id, user),
         {:ok, from_side} <- side(from, releases),
         {:ok, to_side} <- side(to, releases),
         {:ok, old, old_unreadable} <- serve(tenant_id, from_side),
         {:ok, new, new_unreadable} <- serve(tenant_id, to_side) do
      current = current_id(releases)

      {:ok,
       %{
         from: from,
         to: to,
         from_label: label(from_side, current),
         to_label: label(to_side, current),
         meaning: meaning(from_side, to_side, current),
         options: options(releases, current),
         control?: Releases.control?(tenant_id),
         result: ReleaseCompare.compare(old, new),
         unreadable: Enum.uniq(old_unreadable ++ new_unreadable),
         open: MapSet.new(),
         lanes_open: MapSet.new(),
         texts: %{}
       }}
    else
      :error -> {:error, "#{id} is not a comparison of tenant #{tenant_id}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_releases(tenant_id, user) do
    case Releases.list(tenant_id, user) do
      {:ok, releases} -> {:ok, releases}
      {:error, error} -> {:error, "releases not readable in #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp side("live", _releases), do: {:ok, :live}
  defp side("saved", _releases), do: {:ok, :saved}

  defp side(id, releases) do
    case Enum.find(releases, &(&1.id == id)) do
      nil -> {:error, "release #{id} is not one of the tenant's"}
      release -> {:ok, release}
    end
  end

  defp serve(tenant_id, side) do
    case Releases.served(tenant_id, side) do
      {:ok, pipelines, unreadable} -> {:ok, pipelines, unreadable}
      :error -> {:error, "the pipelines of #{inspect(label(side, nil))} could not be read"}
    end
  end

  defp current_id(releases) do
    releases
    |> Enum.filter(& &1.activated_at)
    |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      release -> release.id
    end
  end

  defp label(:live, _current), do: "Live"
  defp label(:saved, _current), do: "Saved"

  defp label(release, current) do
    Releases.label(release) <>
      cond do
        is_nil(release.activated_at) -> " (ready)"
        release.id == current -> " (active)"
        true -> ""
      end
  end

  # What the comparison stands for, when it is one of the buttons'.
  defp meaning(:live, %{activated_at: nil} = release, _current),
    do: "What activating release #{release.number} changes for traffic."

  defp meaning(:live, %{id: id} = release, current) when id != current,
    do: "What rolling back to release #{release.number} changes for traffic."

  defp meaning(:live, :saved, _current),
    do: "What releasing everything saved would change for traffic."

  defp meaning(%{activated_at: %DateTime{}} = before, %{activated_at: %DateTime{}} = release, _),
    do: "What changed from release #{before.number} to release #{release.number}."

  defp meaning(_from, _to, _current), do: nil

  defp options(releases, current),
    do: [{"Live", "live"}, {"Saved", "saved"} | Enum.map(releases, &{label(&1, current), &1.id})]

  @impl AlterneraProxyWeb.Workbench.Item
  def title(state), do: "Compare · #{state.from_label} → #{state.to_label}"

  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true

  @impl AlterneraProxyWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <button
      type="button"
      id={Workbench.pane_id("workbench-release-compare-swap", @pane)}
      phx-click="swap"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1.5" /> Swap sides
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :p, assigns.dom_prefix <> "release-compare")

    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key} class="space-y-5">
      <.form
        for={%{}}
        id={"#{@p}-sides"}
        phx-change="sides"
        phx-target={@myself}
        class="flex flex-wrap items-center gap-2 text-sm"
      >
        <label for={"#{@p}-from"} class="text-gray-600 dark:text-gray-300">Compare</label>
        <.input
          type="select"
          id={"#{@p}-from"}
          name="from"
          value={@state.from}
          options={@state.options}
          control_size="sm"
          class="w-64"
        />
        <.icon name="hero-arrow-right" class="w-4 h-4 text-gray-500 dark:text-gray-400" />
        <label for={"#{@p}-to"} class="sr-only">with</label>
        <.input
          type="select"
          id={"#{@p}-to"}
          name="to"
          value={@state.to}
          options={@state.options}
          control_size="sm"
          class="w-64"
        />
      </.form>
      <p :if={@state.meaning} id={"#{@p}-meaning"} class="text-sm text-gray-600 dark:text-gray-300">
        {@state.meaning}
      </p>

      <.callout :if={not @state.control?} kind={:info}>
        Release control is off: what is saved is live.
      </.callout>
      <.callout :if={@state.unreadable != []} kind={:warning}>
        <:title>Left out</:title>
        {length(@state.unreadable)} pipeline(s) of an activated release cannot be read back at their revision.
      </.callout>

      <div id={"#{@p}-counts"} class="grid grid-cols-2 sm:grid-cols-4 gap-3">
        <.count id={"#{@p}-count-added"} label="New" value={@state.result.counts.added} />
        <.count id={"#{@p}-count-changed"} label="Changed" value={@state.result.counts.changed} />
        <.count id={"#{@p}-count-removed"} label="Leaving" value={@state.result.counts.removed} />
        <.count id={"#{@p}-count-same"} label="The same" value={@state.result.counts.same} />
      </div>

      <.alternera_section
        title="What runs, by host"
        description="The pipelines each host pattern runs, in evaluation order. A request also runs what a wider pattern (*.example.com, *) matches."
        padding="compact"
      >
        <p
          :if={@state.result.hosts == []}
          id={"#{@p}-hosts-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          No host runs anything different.
        </p>
        <div :if={@state.result.hosts != []} class="space-y-3">
          <.lane
            :for={{lane, index} <- Enum.with_index(@state.result.hosts)}
            id={"#{@p}-host-#{index}"}
            lane={lane}
            index={index}
            all={MapSet.member?(@state.lanes_open, index)}
            target={@myself}
          />
        </div>
        <p
          :if={@state.result.unchanged_hosts > 0}
          id={"#{@p}-hosts-same"}
          class="mt-3 text-xs text-gray-500 dark:text-gray-400"
        >
          {hosts_same(@state.result.unchanged_hosts)}
        </p>
      </.alternera_section>

      <.alternera_section title="Pipelines" padding="compact">
        <p
          :if={@state.result.pipelines == []}
          id={"#{@p}-pipelines-none"}
          class="text-sm text-gray-500 dark:text-gray-300"
        >
          Both serve the same pipelines at the same revisions.
        </p>
        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <.pipeline
            :for={entry <- @state.result.pipelines}
            id={"#{@p}-pipeline-#{entry.id}"}
            entry={entry}
            open={MapSet.member?(@state.open, entry.id)}
            text={Map.get(@state.texts, entry.id)}
            target={@myself}
          />
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :integer, required: true

  defp count(assigns) do
    ~H"""
    <div id={@id} class="alternera-card p-3">
      <div class="text-xs text-gray-500 dark:text-gray-300">{@label}</div>
      <div class="text-2xl font-medium text-gray-900 dark:text-gray-100">{@value}</div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :lane, :map, required: true
  attr :index, :integer, required: true
  attr :all, :boolean, required: true
  attr :target, :any, required: true

  defp lane(assigns) do
    {before, before_condensed?} = condensed(assigns.lane.before, assigns.lane, assigns.all)
    {now, after_condensed?} = condensed(assigns.lane.after, assigns.lane, assigns.all)

    assigns =
      assign(assigns,
        before: before,
        now: now,
        condensable?: assigns.all or before_condensed? or after_condensed?
      )

    ~H"""
    <div id={@id} class="rounded-md border border-gray-200 dark:border-gray-700 p-3">
      <div class="mb-2 flex flex-wrap items-center gap-2">
        <span :if={@lane.host == :called} class="text-sm font-medium text-gray-900 dark:text-gray-100">
          Private (run only by a Call)
        </span>
        <span
          :if={@lane.host != :called}
          class="font-mono text-sm font-medium text-gray-900 dark:text-gray-100"
        >
          {@lane.host}
        </span>
        <.alternera_badge :if={@lane.reordered?} color="gray">order changed</.alternera_badge>
        <span class="flex-1"></span>
        <button
          :if={@condensable?}
          type="button"
          id={"#{@id}-all"}
          phx-click="lane_all"
          phx-value-index={@index}
          phx-target={@target}
          class="text-xs text-blue-600 hover:underline dark:text-blue-300"
        >
          {if @all,
            do: "Show only what changed",
            else: "Show all #{max(length(@lane.before), length(@lane.after))}"}
        </button>
      </div>
      <div class="grid grid-cols-[3.5rem_minmax(0,1fr)] items-center gap-x-3 gap-y-2 text-xs">
        <span class="text-gray-500 dark:text-gray-400">Before</span>
        <.chain id={"#{@id}-before"} chips={@before} />
        <span class="text-gray-500 dark:text-gray-400">After</span>
        <.chain id={"#{@id}-after"} chips={@now} />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :chips, :list, required: true

  defp chain(assigns) do
    ~H"""
    <div id={@id} class="flex flex-wrap items-center gap-1">
      <span :if={@chips == []} class="italic text-gray-500 dark:text-gray-400">nothing</span>
      <%= for {chip, index} <- Enum.with_index(@chips) do %>
        <.icon
          :if={index > 0}
          name="hero-chevron-right"
          class="w-3 h-3 text-gray-400 dark:text-gray-500"
        />
        <span
          :if={Map.has_key?(chip, :gap)}
          data-gap={chip[:gap]}
          class="italic text-gray-500 dark:text-gray-400"
        >
          {chip[:gap]} the same
        </span>
        <span
          :if={not Map.has_key?(chip, :gap)}
          data-mark={chip.mark}
          class={[
            "inline-flex items-center gap-1 rounded border px-1.5 py-0.5 font-mono",
            chip_class(chip.mark)
          ]}
        >
          {chip.name}
          <span :if={chip.mark} class="font-sans">{chip_word(chip.mark)}</span>
        </span>
      <% end %>
    </div>
    """
  end

  defp condensed(chips, _lane, true), do: {chips, false}
  defp condensed(chips, lane, false), do: ReleaseCompare.condense(chips, lane)

  # Marked chips take the History marks' colours (sky, amber, orange: told
  # apart without red and green) and say their mark in a word.
  defp chip_class(nil),
    do: "border-gray-300 text-gray-700 dark:border-gray-600 dark:text-gray-200"

  defp chip_class(:added),
    do:
      "border-sky-400 bg-sky-50 text-sky-900 dark:border-sky-500 dark:bg-gray-900 dark:text-sky-200"

  defp chip_class(:changed),
    do:
      "border-amber-400 bg-amber-50 text-amber-900 dark:border-amber-500 dark:bg-gray-900 dark:text-amber-200"

  defp chip_class(:removed),
    do:
      "border-orange-400 bg-orange-50 text-orange-900 line-through dark:border-orange-500 dark:bg-gray-900 dark:text-orange-200"

  defp chip_word(:added), do: "new"
  defp chip_word(:changed), do: "changed"
  defp chip_word(:removed), do: "leaves"

  defp hosts_same(1), do: "1 more host runs the same pipelines."
  defp hosts_same(n), do: "#{n} more hosts run the same pipelines."

  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :open, :boolean, required: true
  attr :text, :list, default: nil
  attr :target, :any, required: true

  defp pipeline(assigns) do
    assigns =
      assign(assigns, :marks, assigns.entry.steps |> Enum.map(& &1.mark) |> Enum.frequencies())

    ~H"""
    <div id={@id} class="py-2">
      <button
        type="button"
        id={"#{@id}-toggle"}
        phx-click="toggle"
        phx-value-id={@entry.id}
        phx-target={@target}
        aria-expanded={to_string(@open)}
        class="flex w-full flex-wrap items-center gap-2 text-left"
      >
        <.disclosure_chevron open={@open} size={:sm} class="text-gray-400" />
        <span class="font-medium text-gray-900 dark:text-gray-100">{@entry.name}</span>
        <FlowHistoryPanel.diff_badge mark={status_mark(@entry.status)} />
        <span class="text-xs text-gray-500 dark:text-gray-400">{revisions(@entry)}</span>
        <span class="flex-1"></span>
        <FlowHistoryPanel.diff_badge
          :for={{mark, count} <- Enum.sort(@marks)}
          mark={mark}
          count={count}
        />
        <FlowHistoryPanel.diff_badge
          :if={@entry.removed_steps != []}
          mark={:removed}
          count={length(@entry.removed_steps)}
        />
      </button>

      <div :if={@open} id={"#{@id}-details"} class="mt-2 ml-6 space-y-2 text-sm">
        <p :if={@entry.status == :added} class="text-gray-600 dark:text-gray-300">
          New: {where(@entry)}, {@entry.step_count} step(s).
        </p>
        <p :if={@entry.status == :removed} class="text-gray-600 dark:text-gray-300">
          No longer served: {where(@entry)}.
        </p>
        <p :if={@entry.same_content?} class="text-gray-600 dark:text-gray-300">
          Another revision, the same content.
        </p>

        <ul :if={@entry.status == :changed} class="space-y-1">
          <li :if={@entry.host_change} id={"#{@id}-host"}>
            <.alternera_badge color="gray">host</.alternera_badge>
            <span class="font-mono text-xs">
              {elem(@entry.host_change, 0)} → {elem(@entry.host_change, 1)}
            </span>
          </li>
          <li :if={@entry.private_change} id={"#{@id}-private"}>
            <.alternera_badge color="gray">private</.alternera_badge>
            <span class="text-xs">
              {if elem(@entry.private_change, 1),
                do: "Now private: only a Call runs it.",
                else: "No longer private: requests match it."}
            </span>
          </li>
          <li :if={@entry.conditions?} id={"#{@id}-conditions"}>
            <.alternera_badge color="gray">match</.alternera_badge>
            <span class="text-xs">The conditions changed.</span>
          </li>
          <li :for={setting <- @entry.settings} id={"#{@id}-setting-#{setting.field}"}>
            <.alternera_badge color="gray">setting</.alternera_badge>
            <span class="font-mono text-xs">{setting.field}</span>
            <span
              :if={setting.from && setting.to}
              class="font-mono text-xs text-gray-600 dark:text-gray-300"
            >
              {setting.from} → {setting.to}
            </span>
            <span :if={!(setting.from && setting.to)} class="text-xs text-gray-600 dark:text-gray-300">
              changed
            </span>
          </li>
          <li
            :for={step <- @entry.steps}
            id={"#{@id}-step-#{dom_safe(step.path)}"}
            class="flex flex-wrap items-baseline gap-2"
          >
            <FlowHistoryPanel.diff_badge mark={step.mark} />
            <span class="font-mono text-xs">{step.id}</span>
            <span class="text-xs text-gray-600 dark:text-gray-300">{step.name}</span>
            <span :if={step.summary} class="truncate text-xs text-gray-500 dark:text-gray-400">
              {step.summary}
            </span>
          </li>
          <li
            :for={step <- @entry.removed_steps}
            id={"#{@id}-removed-#{dom_safe(step.id)}"}
            class="flex flex-wrap items-baseline gap-2"
          >
            <FlowHistoryPanel.diff_badge mark={:removed} />
            <span class="font-mono text-xs line-through">{step.id}</span>
            <span class="text-xs text-gray-600 dark:text-gray-300">{step.name}</span>
          </li>
        </ul>

        <div class="flex flex-wrap gap-2 pt-1">
          <button
            :if={@entry.status == :changed}
            type="button"
            id={"#{@id}-text"}
            phx-click="text"
            phx-value-id={@entry.id}
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            {if @text, do: "Hide text diff", else: "Show text diff"}
          </button>
          <button
            type="button"
            id={"#{@id}-canvas"}
            phx-click="canvas"
            phx-value-id={@entry.id}
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            <.icon name="hero-rectangle-group" class="w-3.5 h-3.5 mr-1" /> Open on canvas
          </button>
        </div>

        <div
          :if={@text}
          id={"#{@id}-text-diff"}
          class="rounded-md border border-gray-200 dark:border-gray-700"
        >
          <p :if={@text == []} class="p-2 text-xs text-gray-500 dark:text-gray-400">
            The two revisions read the same.
          </p>
          <VersionDiff.diff_lines :if={@text != []} lines={@text} />
        </div>
      </div>
    </div>
    """
  end

  defp dom_safe(text), do: String.replace(to_string(text), ~r/[^A-Za-z0-9_-]/, "-")

  defp status_mark(:added), do: :added
  defp status_mark(:changed), do: :changed
  defp status_mark(:removed), do: :removed

  defp revisions(%{status: :added, to_revision: revision}), do: "revision #{revision}"
  defp revisions(%{status: :removed, from_revision: revision}), do: "was revision #{revision}"
  defp revisions(entry), do: "revision #{entry.from_revision} → #{entry.to_revision}"

  defp where(%{private?: true}), do: "private, run only by a Call"
  defp where(%{host: host}), do: "matches #{host}"

  # ---- Events --------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def handle_event("sides", %{"from" => from, "to" => to}, socket) do
    state = socket.assigns.state

    cond do
      {from, to} == {state.from, state.to} ->
        {:noreply, socket}

      from == to ->
        {:noreply, socket}

      true ->
        send(self(), {:workbench_open, workbench_key(from, to), socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event("swap", _params, socket) do
    %{from: from, to: to} = socket.assigns.state
    send(self(), {:workbench_open, workbench_key(to, from), socket.assigns.tenant_id})
    {:noreply, socket}
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    open = socket.assigns.state.open

    open = if MapSet.member?(open, id), do: MapSet.delete(open, id), else: MapSet.put(open, id)
    {:noreply, put_state(socket, %{socket.assigns.state | open: open})}
  end

  def handle_event("lane_all", %{"index" => index}, socket) do
    state = socket.assigns.state

    lanes_open =
      case Integer.parse(index) do
        {index, ""} ->
          if MapSet.member?(state.lanes_open, index),
            do: MapSet.delete(state.lanes_open, index),
            else: MapSet.put(state.lanes_open, index)

        _invalid ->
          state.lanes_open
      end

    {:noreply, put_state(socket, %{state | lanes_open: lanes_open})}
  end

  def handle_event("text", %{"id" => id}, socket) do
    state = socket.assigns.state

    texts =
      case {Map.get(state.texts, id), entry(state, id)} do
        {nil, %{status: :changed, from: old, to: new}} ->
          Map.put(state.texts, id, FlowHistory.text_diff(old, new))

        {nil, _not_changed} ->
          state.texts

        {_shown, _entry} ->
          Map.delete(state.texts, id)
      end

    {:noreply, put_state(socket, %{state | texts: texts})}
  end

  def handle_event("canvas", %{"id" => id}, socket) do
    case entry(socket.assigns.state, id) do
      nil ->
        Logger.warning("[#{@log}] Open on canvas for #{id}, which the comparison does not hold")
        {:noreply, socket}

      entry ->
        send(self(), {:workbench_open, canvas_key(entry), socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  defp entry(state, id), do: Enum.find(state.result.pipelines, &(&1.id == id))

  # A changed pipeline opens on History comparing its two revisions; a new
  # or leaving one at the revision the side holds.
  defp canvas_key(%{status: :changed} = entry),
    do: "pipeline-flow:#{entry.id}?compare=#{entry.from_revision},#{entry.to_revision}"

  defp canvas_key(%{status: :added} = entry),
    do: "pipeline-flow:#{entry.id}?revision=#{entry.to_revision}"

  defp canvas_key(%{status: :removed} = entry),
    do: "pipeline-flow:#{entry.id}?revision=#{entry.from_revision}"

  defp put_state(socket, state) do
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    assign(socket, :state, state)
  end
end
