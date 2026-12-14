defmodule AlterneraWeb.PipelinesLive.ReleaseCompareView do
  @moduledoc """
  The parts of a release comparison (`PipelinesLive.ReleaseCompare`) as
  function components, drawn by the Workbench's comparison
  (`Workbench.ReleaseCompareItem`) and the import of a release
  (`ImportLive`): the counts, a host's lane, and a pipeline's card.

  The events they send go to `target`, or the LiveView when it is nil:
  `lane_all` (`index`), `toggle`, `text`, `canvas` and `pick` (`id`, the
  entry's), `take_out` (`id`, `pick`), and, with a ready release's `edit`,
  `pin_revision` and `remove_changes`.
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraWeb.PipelinesLive.ReleaseCompare

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :integer, required: true

  def count(assigns) do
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
  attr :target, :any, default: nil

  def lane(assigns) do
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

  def chain(assigns) do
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

  @doc "The line under the lanes counting the hosts that run the same."
  def hosts_same(1), do: "1 more host runs the same pipelines."
  def hosts_same(n), do: "#{n} more hosts run the same pipelines."

  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :open, :boolean, required: true
  attr :text, :list, default: nil
  attr :pickable, :boolean, default: false
  attr :picked, :boolean, default: false
  attr :pick_label, :string, default: nil, doc: "the card tick's label for a screen reader"
  attr :split, :boolean, default: false, doc: "whether each change has a tick of its own"
  attr :split_hint, :string, default: nil
  attr :change_label, :string, default: nil, doc: "a change tick's label for a screen reader"
  attr :taken_out, :any, default: nil, doc: "the changes ticked (a MapSet of picks)"

  attr :ticks_take, :boolean,
    default: false,
    doc: "a change's tick shows it taken (the import's), not taken out (a release's)"

  attr :edit, :map, default: nil, doc: "a ready release's revision picker and Remove button"
  attr :canvas, :boolean, default: true

  attr :watchers, :map,
    default: %{},
    doc: "step id => how many alert rules watch it (`Alerts.ReleaseCheck.watchers/2`)"

  attr :target, :any, default: nil

  def pipeline(assigns) do
    %{entry: entry} = assigns

    assigns =
      assigns
      |> assign(:marks, entry.steps |> Enum.map(& &1.mark) |> Enum.frequencies())
      |> assign(:split?, assigns.split and entry.status == :changed)
      |> assign(:taken_out, assigns.taken_out || MapSet.new())

    ~H"""
    <div id={@id} class="flex items-start gap-2 py-2">
      <input
        :if={@pickable}
        type="checkbox"
        id={"#{@id}-pick"}
        checked={@picked}
        phx-click="pick"
        phx-value-id={@entry.id}
        phx-target={@target}
        aria-label={@pick_label}
        class="alternera-check mt-1"
      />
      <div class="min-w-0 flex-1">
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

        <.form
          :if={@edit}
          for={%{}}
          id={"#{@id}-pin"}
          phx-change="pin_revision"
          phx-target={@target}
          class="mt-1 ml-6 flex flex-wrap items-center gap-2 text-xs"
        >
          <input type="hidden" name="pipeline_id" value={@entry.id} />
          <label for={"#{@id}-revision"} class="text-gray-500 dark:text-gray-400">
            Release {@edit.ref} holds
          </label>
          <select
            id={"#{@id}-revision"}
            name="revision"
            disabled={not @edit.can_write?}
            class="alternera-input-xs w-56"
          >
            <option
              :for={revision <- @edit.revisions}
              value={revision}
              selected={revision == @edit.revision}
            >
              {revision_option(revision, @edit)}
            </option>
            <option value="none">Not in this release</option>
          </select>
        </.form>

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

          <p
            :if={@split? and @split_hint}
            id={"#{@id}-changes-hint"}
            class="text-xs text-gray-600 dark:text-gray-300"
          >
            {@split_hint}
          </p>
          <ul :if={@entry.status == :changed} class="space-y-1">
            <li :if={@entry.host_change} id={"#{@id}-host"}>
              <.keep
                :if={@split?}
                id={@id}
                pick="host"
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <.alternera_badge color="gray">host</.alternera_badge>
              <span class="font-mono text-xs">
                {elem(@entry.host_change, 0)} → {elem(@entry.host_change, 1)}
              </span>
            </li>
            <li :if={@entry.private_change} id={"#{@id}-private"}>
              <.keep
                :if={@split?}
                id={@id}
                pick="private"
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <.alternera_badge color="gray">private</.alternera_badge>
              <span class="text-xs">
                {if elem(@entry.private_change, 1),
                  do: "Now private: only a Call runs it.",
                  else: "No longer private: requests match it."}
              </span>
            </li>
            <li :if={@entry.conditions?} id={"#{@id}-conditions"}>
              <.keep
                :if={@split?}
                id={@id}
                pick="conditions"
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <.alternera_badge color="gray">match</.alternera_badge>
              <span class="text-xs">The conditions changed.</span>
            </li>
            <li :for={setting <- @entry.settings} id={"#{@id}-setting-#{setting.field}"}>
              <.keep
                :if={@split?}
                id={@id}
                pick={"setting:#{setting.field}"}
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <.alternera_badge color="gray">setting</.alternera_badge>
              <span class="font-mono text-xs">{setting.field}</span>
              <span
                :if={setting.from && setting.to}
                class="font-mono text-xs text-gray-600 dark:text-gray-300"
              >
                {setting.from} → {setting.to}
              </span>
              <span
                :if={!(setting.from && setting.to)}
                class="text-xs text-gray-600 dark:text-gray-300"
              >
                changed
              </span>
            </li>
            <li
              :for={step <- @entry.steps}
              id={"#{@id}-step-#{dom_safe(step.path)}"}
              class="flex flex-wrap items-baseline gap-2"
            >
              <.keep
                :if={@split? and step.step_id != nil and step.mark in [:added, :changed]}
                id={@id}
                pick={"step:#{step.step_id}"}
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <FlowHistoryPanel.diff_badge mark={step.mark} />
              <span class="font-mono text-xs">{step.id}</span>
              <span class="text-xs text-gray-600 dark:text-gray-300">{step.name}</span>
              <span :if={step.summary} class="truncate text-xs text-gray-500 dark:text-gray-400">
                {step.summary}
              </span>
              <.watched_by :if={step.mark == :changed} count={Map.get(@watchers, step.step_id, 0)} />
            </li>
            <li
              :for={step <- @entry.removed_steps}
              id={"#{@id}-removed-#{dom_safe(step.id)}"}
              class="flex flex-wrap items-baseline gap-2"
            >
              <.keep
                :if={@split?}
                id={@id}
                pick={"removed:#{step.id}"}
                taken_out={@taken_out}
                ticks_take={@ticks_take}
                entry={@entry}
                label={@change_label}
                target={@target}
              />
              <FlowHistoryPanel.diff_badge mark={:removed} />
              <span class="font-mono text-xs line-through">{step.id}</span>
              <span class="text-xs text-gray-600 dark:text-gray-300">{step.name}</span>
              <.watched_by count={Map.get(@watchers, to_string(step.id), 0)} />
            </li>
          </ul>

          <div class="flex flex-wrap gap-2 pt-1">
            <button
              :if={@split? and @edit}
              type="button"
              id={"#{@id}-remove-changes"}
              phx-click="remove_changes"
              phx-value-id={@entry.id}
              phx-target={@target}
              disabled={not @edit.can_write? or MapSet.size(@taken_out) == 0}
              data-confirm={"Take #{MapSet.size(@taken_out)} change(s) out of release #{@edit.ref}? The release will hold a new save of #{@entry.name} without them; what is saved keeps them."}
              class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
            >
              Remove from release ({MapSet.size(@taken_out)})
            </button>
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
              :if={@canvas}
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

          <.text_diff :if={@text} id={"#{@id}-text-diff"} text={@text} />
        </div>
      </div>
    </div>
    """
  end

  attr :count, :integer, required: true

  # How many alert rules watch a changed or removed step.
  defp watched_by(assigns) do
    ~H"""
    <.alternera_badge :if={@count > 0} color="orange">
      {if @count == 1, do: "1 rule watches this", else: "#{@count} rules watch this"}
    </.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :pick, :string, required: true
  attr :taken_out, :any, required: true
  attr :ticks_take, :boolean, default: false
  attr :entry, :map, required: true
  attr :label, :string, default: nil
  attr :target, :any, default: nil

  # A change's tick, `take_out` with the card's id and the change.
  defp keep(assigns) do
    ~H"""
    <input
      type="checkbox"
      id={"#{@id}-change-#{dom_safe(@pick)}"}
      checked={MapSet.member?(@taken_out, @pick) != @ticks_take}
      phx-click="take_out"
      phx-value-id={@entry.id}
      phx-value-pick={@pick}
      phx-target={@target}
      aria-label={@label}
      class="alternera-check mr-1 align-middle"
    />
    """
  end

  defp revision_option(revision, edit) do
    notes =
      [
        revision == edit.head && "latest save",
        revision == edit.revision && "held"
      ]
      |> Enum.filter(& &1)

    if notes == [],
      do: "revision #{revision}",
      else: "revision #{revision} (#{Enum.join(notes, ", ")})"
  end

  attr :id, :string, required: true
  attr :entry, :map, required: true, doc: "a `ReleaseContracts` entry"
  attr :text, :any, default: nil, doc: "its text diff once read, or `:error`"
  attr :target, :any, required: true

  @doc """
  A schema or API definition whose revision differs between the sides,
  with its text diff on demand (`"contract_text"`).
  """
  def contract(assigns) do
    ~H"""
    <div id={@id} class="py-2">
      <div class="flex flex-wrap items-center gap-2">
        <.alternera_badge color="gray">
          {if @entry.kind == :schema, do: "schema", else: "API definition"}
        </.alternera_badge>
        <span class="font-medium text-gray-900 dark:text-gray-100 break-all">{@entry.name}</span>
        <FlowHistoryPanel.diff_badge mark={status_mark(@entry.status)} />
        <span class="text-xs text-gray-500 dark:text-gray-400">{revisions(@entry)}</span>
        <span class="flex-1"></span>
        <button
          type="button"
          id={"#{@id}-text"}
          phx-click="contract_text"
          phx-value-id={@entry.id}
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          {if @text, do: "Hide text diff", else: "Show text diff"}
        </button>
      </div>
      <.text_diff :if={@text} id={"#{@id}-text-diff"} text={@text} class="mt-2" />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :text, :any, required: true, doc: "the diff's lines, or `:error` when it could not be read"
  attr :class, :string, default: nil

  # The two revisions' text diff under a card or a row.
  defp text_diff(assigns) do
    ~H"""
    <div id={@id} class={["rounded-md border border-gray-200 dark:border-gray-700", @class]}>
      <p :if={@text == :error} class="p-2 text-xs text-gray-500 dark:text-gray-400">
        A revision could not be read, so there is no text diff.
      </p>
      <p :if={@text == []} class="p-2 text-xs text-gray-500 dark:text-gray-400">
        The two revisions read the same.
      </p>
      <VersionDiff.diff_lines :if={is_list(@text) and @text != []} lines={@text} />
    </div>
    """
  end

  @doc "`text` fit for a DOM id."
  def dom_safe(text), do: String.replace(to_string(text), ~r/[^A-Za-z0-9_-]/, "-")

  defp status_mark(:added), do: :added
  defp status_mark(:changed), do: :changed
  defp status_mark(:removed), do: :removed

  # A side that is no stored revision (an import's file) has none.
  defp revisions(%{status: :added, to_revision: nil}), do: "from the file"
  defp revisions(%{status: :added, to_revision: revision}), do: "revision #{revision}"
  defp revisions(%{status: :removed, from_revision: revision}), do: "was revision #{revision}"
  defp revisions(%{to_revision: nil} = entry), do: "revision #{entry.from_revision} → the file"
  defp revisions(entry), do: "revision #{entry.from_revision} → #{entry.to_revision}"

  defp where(%{private?: true}), do: "private, run only by a Call"
  defp where(%{host: host}), do: "matches #{host}"
end
