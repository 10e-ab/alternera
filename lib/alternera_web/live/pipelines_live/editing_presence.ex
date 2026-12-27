defmodule AlterneraWeb.PipelinesLive.EditingPresence do
  @moduledoc """
  Who else is in the pipeline editor's editing session
  (`Alternera.Editing.Session`), as the editor shows it: the header of
  everyone in the session (`header/1`), on a node's card the others in it
  (`node_chips/1`, with `node_accent/2` for the card's bar and ring), on
  a subsection's heading the others in its fields (`in_fields/3` with
  `chips/1`), and on a field the others in it and who is typing in it
  (`in_field/1`). None of it takes room in the page's flow or changes a
  box's size: presence that comes and goes never moves what the user is
  looking at. Nothing is held: every field stays enabled for
  everyone, and the last change wins.

  The functions take `collab`, a map the editor builds once per render:
  `me` (this editor's participant id) and `participants` (the session's participant
  list: `focus` the node a participant is in, `field` the field in it or nil,
  `typing` `%{node, field}` while it is typing there).

  A participant of another instance (`remote: true`) shows like a local one,
  with "on another instance" in its chip's title; the session knows its
  node only, never its field or typing.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.Components.Disclosure, only: [disclosure_chevron: 1]

  # The lines of each side the "changed this" panel's diff compares
  # (`mark_diff/2`).
  @diff_max_lines 400

  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.DiffHelper
  alias Phoenix.LiveView.JS

  # One colour per participant, from a hash of its id: a dot on a neutral chip,
  # a solid chip on a card, a card's left bar (an inset shadow, so the
  # card's box never changes size) and ring. Literal class strings, as
  # Tailwind needs.
  @palette [
    {"bg-sky-500", "bg-sky-600", "shadow-[inset_4px_0_0_0_var(--color-sky-500)]",
     "ring-sky-500/60"},
    {"bg-emerald-500", "bg-emerald-600", "shadow-[inset_4px_0_0_0_var(--color-emerald-500)]",
     "ring-emerald-500/60"},
    {"bg-amber-500", "bg-amber-600", "shadow-[inset_4px_0_0_0_var(--color-amber-500)]",
     "ring-amber-500/60"},
    {"bg-rose-500", "bg-rose-600", "shadow-[inset_4px_0_0_0_var(--color-rose-500)]",
     "ring-rose-500/60"},
    {"bg-violet-500", "bg-violet-600", "shadow-[inset_4px_0_0_0_var(--color-violet-500)]",
     "ring-violet-500/60"},
    {"bg-teal-500", "bg-teal-600", "shadow-[inset_4px_0_0_0_var(--color-teal-500)]",
     "ring-teal-500/60"},
    {"bg-fuchsia-500", "bg-fuchsia-600", "shadow-[inset_4px_0_0_0_var(--color-fuchsia-500)]",
     "ring-fuchsia-500/60"},
    {"bg-lime-600", "bg-lime-700", "shadow-[inset_4px_0_0_0_var(--color-lime-600)]",
     "ring-lime-600/60"},
    {"bg-orange-500", "bg-orange-600", "shadow-[inset_4px_0_0_0_var(--color-orange-500)]",
     "ring-orange-500/60"},
    {"bg-indigo-500", "bg-indigo-600", "shadow-[inset_4px_0_0_0_var(--color-indigo-500)]",
     "ring-indigo-500/60"}
  ]

  # A field's chip: a line of small text, as high as a label's line.
  @field_chip "inline-flex h-4 shrink-0 items-center gap-1 whitespace-nowrap px-1.5 rounded-full text-[11px] leading-none font-medium bg-white border border-gray-200 text-gray-700 shadow-sm dark:bg-gray-800 dark:border-gray-600 dark:text-gray-200"

  @chip "inline-flex items-center gap-1 px-1.5 py-0.5 rounded-full text-xs font-medium bg-white border border-gray-200 text-gray-700 dark:bg-gray-800 dark:border-gray-600 dark:text-gray-200"

  @doc "The dot colour of a participant, stable for its id."
  @spec color(String.t() | nil) :: String.t()
  def color(nil), do: "bg-gray-400"
  def color(id), do: id |> colors() |> elem(0)

  @doc """
  The solid chip colour of a participant (a background class), stable for its
  id: its name chip on a card, and its pointer and caret over the form.
  """
  @spec solid_color(String.t() | nil) :: String.t()
  def solid_color(nil), do: "bg-gray-500"
  def solid_color(id), do: solid(id)

  # The solid chip's background, and the card's border and ring.
  defp solid(id), do: id |> colors() |> elem(1)
  defp accent(id), do: {id |> colors() |> elem(2), id |> colors() |> elem(3)}

  defp colors(id), do: Enum.at(@palette, :erlang.phash2(id, length(@palette)))

  @doc "A field's key as a DOM id part: `<node>-<field>`, anything but a slug character as `_`."
  @spec dom_key(String.t(), String.t()) :: String.t()
  def dom_key(node, field), do: safe(node) <> "-" <> safe(field)

  @doc "A participant id as a DOM id part."
  @spec safe(String.t()) :: String.t()
  def safe(text), do: String.replace(to_string(text), ~r/[^A-Za-z0-9_-]/, "_")

  @doc """
  The dot colour of a person known by name: that of the participant of that
  name when one is in `participants` (so a line matches its author's chip),
  else one stable for the name.
  """
  @spec name_color(String.t() | nil, [map()]) :: String.t()
  def name_color(name, participants \\ [])
  def name_color(nil, _participants), do: color(nil)

  def name_color(name, participants) do
    case Enum.find(participants, &(&1.name == name)) do
      %{id: id} -> color(id)
      nil -> color(name)
    end
  end

  @doc "The solid colour of a person known by name (`name_color/2`'s solid twin)."
  @spec name_solid_color(String.t() | nil, [map()]) :: String.t()
  def name_solid_color(name, participants \\ [])
  def name_solid_color(nil, _participants), do: solid_color(nil)

  def name_solid_color(name, participants) do
    case Enum.find(participants, &(&1.name == name)) do
      %{id: id} -> solid(id)
      nil -> solid(name)
    end
  end

  @doc """
  The others in the session, one chip each, never this participant's own. One row that never wraps: a
  join or a leave must not push the editor under it down. `noun` names
  the document (the tests editor's is `"test"`).

  `places` says where a participant is, by its id: `%{label, title, jump}`, the
  label after its name, a line added to its title and, with `jump` set, the
  value of the `jump` event a click on the chip sends (to `jump_target`).
  The test review uses it for who is on which item.
  """
  attr :participants, :list, required: true
  attr :me, :string, default: nil
  attr :noun, :string, default: "pipeline"
  attr :places, :map, default: %{}
  attr :jump, :string, default: nil
  attr :jump_target, :any, default: nil

  attr :id_prefix, :string,
    default: "editing",
    doc:
      "what the header's DOM ids start with: \"editing\", or the test editor's " <>
        "\"test-editing\", so its header and the pipeline editor's can be on one page"

  def header(assigns) do
    assigns =
      assigns
      |> assign(:chip_class, @chip)
      |> update(:participants, fn participants ->
        Enum.reject(participants, &(&1.id == assigns.me))
      end)

    ~H"""
    <div
      id={"#{@id_prefix}-presence"}
      data-editing-presence
      class="flex h-6 min-w-0 flex-nowrap items-center gap-1.5 overflow-hidden"
      role="group"
      aria-label={"In this #{@noun} now"}
    >
      <.dynamic_tag
        :for={participant <- @participants}
        tag_name={if jump_to(@places, participant, @jump), do: "button", else: "span"}
        {if jump_to(@places, participant, @jump), do: [type: "button"], else: []}
        phx-click={jump_to(@places, participant, @jump) && @jump}
        phx-value-item={jump_to(@places, participant, @jump)}
        phx-target={jump_to(@places, participant, @jump) && @jump_target}
        id={"#{@id_prefix}-participant-" <> safe(participant.id)}
        data-editing-participant={participant.id}
        data-editing-mode={participant.mode}
        data-editing-remote={participant[:remote] && "true"}
        title={place_title(chip_title(participant, @me), @places[participant.id])}
        class={[
          @chip_class,
          "shrink-0 whitespace-nowrap",
          to_string(participant.mode) == "watch" && "opacity-60",
          jump_to(@places, participant, @jump) && "cursor-pointer hover:border-gray-400"
        ]}
      >
        <%!-- The dot pings while this participant is active, and the chip
             pulses when it joins: EditingFocus switches both on and off
             (`data-editing-ping`, `editing-join-pulse`). --%>
        <span class="relative inline-flex w-2 h-2 shrink-0" aria-hidden="true">
          <span
            data-editing-ping
            class={[
              "absolute inline-flex h-full w-full rounded-full opacity-75 hidden",
              color(participant.id)
            ]}
          ></span>
          <span class={["relative inline-flex w-2 h-2 rounded-full", color(participant.id)]}></span>
        </span>
        <.icon
          :if={to_string(participant.participant_kind) == "agent"}
          name="hero-cpu-chip"
          class="w-3 h-3"
        />
        {participant.name}<span
          :if={@places[participant.id]}
          data-editing-place
          class="text-gray-500 dark:text-gray-400"
        >· {@places[participant.id].label}</span>
      </.dynamic_tag>
    </div>
    """
  end

  @doc """
  The others in `node` (its id in the document), on its card header: one
  solid chip in each one's colour, "<name>" or "<name> is typing…". Anyone
  whose focus is on the node counts, in one of its fields or not.
  """
  attr :id, :string, required: true
  attr :node, :string, default: nil
  attr :collab, :map, default: nil

  def node_chips(assigns) do
    marks = node_marks(assigns.collab, assigns.node)
    marked = MapSet.new(marks, & &1.agent)

    assigns =
      assigns
      |> assign(:marks, marks)
      |> assign(
        :participants,
        Enum.reject(in_node(assigns.collab, assigns.node), &MapSet.member?(marked, &1.name))
      )

    ~H"""
    <.mark_pill
      :if={@marks != []}
      id={@id <> "-mark"}
      open_key={"node:" <> @node}
      marks={@marks}
      collab={@collab}
    />
    <.chips id={@id} participants={@participants} node={@node} where="in this step" />
    """
  end

  @doc """
  `node_chips/1` for a place that is itself a button (a node on a canvas),
  which may hold no other: the same pill and chips, not clickable. Opening
  the node opens what changed (`node_mark_panel/1`).
  """
  attr :id, :string, required: true
  attr :node, :string, default: nil
  attr :collab, :map, default: nil

  def node_badges(assigns) do
    marks = node_marks(assigns.collab, assigns.node)
    marked = MapSet.new(marks, & &1.agent)

    assigns =
      assigns
      |> assign(:marks, marks)
      |> assign(:last, List.last(marks))
      |> assign(
        :participants,
        Enum.reject(in_node(assigns.collab, assigns.node), &MapSet.member?(marked, &1.name))
      )

    ~H"""
    <span
      :if={@marks != [] or @participants != []}
      id={@id}
      data-editing-badges
      class="mb-1 flex min-w-0 max-w-full items-center gap-1 self-start"
    >
      <span
        :if={@marks != []}
        data-editing-mark={@last.agent}
        title={"#{@last.agent} changed this — open it to see what changed"}
        class={[
          "inline-flex h-5 min-w-0 shrink-[2] items-center gap-1 whitespace-nowrap rounded-full px-2 text-xs font-semibold leading-none text-white shadow-sm",
          @last.color,
          Enum.any?(@marks, & &1.recent) && "editing-mark-pulse"
        ]}
      >
        <.robot />
        <span class="min-w-0 max-w-[8rem] truncate">{@last.agent}</span>
        <span class="shrink-0 font-normal">changed</span>
      </span>
      <.chips id={@id <> "-chips"} participants={@participants} node={@node} where="here" />
    </span>
    """
  end

  @doc "The robot an agent's mark carries."
  def robot(assigns) do
    ~H"""
    <svg
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="2"
      aria-hidden="true"
    >
      <rect x="4" y="8" width="16" height="12" rx="3" /><path d="M12 4v4" /><circle
        cx="12"
        cy="3"
        r="1"
      />
      <circle cx="9" cy="14" r="1.2" fill="currentColor" /><circle
        cx="15"
        cy="14"
        r="1.2"
        fill="currentColor"
      />
    </svg>
    """
  end

  @doc """
  What an agent changed in a node (a step) and this page's user has not
  seen, opened from its heading's pill (`node_chips/1`): each change's
  before and after, and **Seen**. Rendered under the heading, where the
  heading's row cannot clip it.
  """
  attr :node, :string, default: nil
  attr :collab, :map, default: nil
  attr :id, :string, required: true

  def node_mark_panel(assigns) do
    assigns = assign(assigns, :marks, node_marks(assigns.collab, assigns.node))

    ~H"""
    <.mark_panel
      :if={@marks != [] and @collab.open == "node:" <> @node}
      id={@id}
      marks={@marks}
      collab={@collab}
      class="mt-2"
    />
    """
  end

  # ── what an agent changed, until seen (`EditingFeedback.collab/6`) ──────

  defp node_marks(%{marks: marks}, node) when is_binary(node),
    do: Enum.filter(marks, &(&1.node == node))

  defp node_marks(_collab, _node), do: []

  defp field_marks(%{marks: marks}, node, field) when is_binary(node),
    do: Enum.filter(marks, &(&1.node == node and &1.field == field))

  defp field_marks(_collab, _node, _field), do: []

  # The agent's pill where it changed something: a robot, "<agent>
  # changed", in its colour, pulsing while the change is recent; a click
  # opens what changed (`open_key`).
  attr :id, :string, required: true
  attr :open_key, :string, required: true
  attr :marks, :list, required: true
  attr :collab, :map, required: true

  attr :compact, :boolean,
    default: false,
    doc:
      "a field's: the robot alone (its title and a screen reader have the rest), small enough for any label line"

  defp mark_pill(assigns) do
    last = List.last(assigns.marks)

    assigns =
      assign(assigns,
        agent: last.agent,
        color: last.color,
        recent: Enum.any?(assigns.marks, & &1.recent),
        open?: assigns.collab.open == assigns.open_key
      )

    ~H"""
    <button
      type="button"
      id={@id}
      data-editing-mark={@agent}
      phx-click="editing_mark_open"
      phx-value-key={@open_key}
      phx-target={@collab.target}
      aria-expanded={to_string(@open?)}
      title={"#{@agent} changed this — show what changed"}
      class={[
        "pointer-events-auto inline-flex h-5 min-w-0 shrink-[2] items-center gap-1 whitespace-nowrap rounded-full text-xs font-semibold leading-none text-white shadow-sm hover:brightness-110",
        if(@compact, do: "w-5 justify-center", else: "px-2"),
        @color,
        @recent && "editing-mark-pulse"
      ]}
    >
      <.robot />
      <%!-- In a crowded heading the pill gives way (`min-w-0 shrink-[2]`):
           the name ellipsizes first, the robot and "changed" stay. --%>
      <span :if={not @compact} class="min-w-0 max-w-[8rem] truncate">{@agent}</span>
      <span :if={not @compact} class="shrink-0 font-normal">changed</span>
      <span :if={@compact} class="sr-only">changed by {@agent}</span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :marks, :list, required: true
  attr :collab, :map, required: true
  attr :class, :string, default: nil

  defp mark_panel(assigns) do
    assigns = assign(assigns, :keys, assigns.marks |> Enum.flat_map(& &1.keys) |> Enum.join("|"))

    ~H"""
    <div
      id={@id}
      class={[
        "pointer-events-auto max-h-80 overflow-auto rounded-md border border-gray-200 bg-white p-2 text-xs text-gray-900 shadow-xl dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100",
        @class
      ]}
    >
      <div class="mb-1 flex items-center justify-between gap-2">
        <span class="font-semibold">{List.last(@marks).agent} changed this</span>
        <button
          type="button"
          id={@id <> "-seen"}
          phx-click="editing_mark_seen"
          phx-value-keys={@keys}
          phx-target={@collab.target}
          data-mark-seen={@keys}
          class="rounded bg-gray-100 px-2 py-0.5 font-medium hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600"
        >
          Seen
        </button>
      </div>
      <div
        :for={{change, i} <- @marks |> Enum.flat_map(& &1.changes) |> Enum.with_index()}
        id={"#{@id}-change-#{i}"}
        class="mt-2"
      >
        <div class="font-medium">{change.what}</div>
        <div
          id={"#{@id}-change-#{i}-diff"}
          class="mt-1 overflow-hidden rounded border border-gray-200 dark:border-gray-700"
        >
          <VersionDiff.diff_lines lines={mark_diff(change.from, change.to)} />
        </div>
        <p
          :if={diff_cut?(change.from, change.to)}
          id={"#{@id}-change-#{i}-cut"}
          class="mt-1 text-gray-500 dark:text-gray-400"
        >
          The diff compares the first {diff_max_lines()} lines; Show full before/after has the rest.
        </p>
        <button
          type="button"
          id={"#{@id}-change-#{i}-toggle"}
          phx-click={
            JS.toggle(to: "##{@id}-change-#{i}-full")
            |> JS.toggle_attribute({"data-open", "true"}, to: "##{@id}-change-#{i}-chevron")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"},
              to: "##{@id}-change-#{i}-toggle"
            )
          }
          aria-expanded="false"
          aria-controls={"#{@id}-change-#{i}-full"}
          class="mt-1 inline-flex items-center gap-1 text-blue-600 hover:underline dark:text-blue-400"
        >
          <.disclosure_chevron id={"#{@id}-change-#{i}-chevron"} size={:sm} spin={false} />
          Show full before/after
        </button>
        <div id={"#{@id}-change-#{i}-full"} class="hidden">
          <div class="mt-1 text-gray-500 dark:text-gray-400">Before</div>
          <pre class="whitespace-pre-wrap break-words rounded bg-gray-50 p-1 font-mono dark:bg-gray-900">{mark_text(change.from)}</pre>
          <div class="mt-1 text-gray-500 dark:text-gray-400">After</div>
          <pre class="whitespace-pre-wrap break-words rounded bg-gray-50 p-1 font-mono dark:bg-gray-900">{mark_text(change.to)}</pre>
        </div>
      </div>
    </div>
    """
  end

  # The change as a line diff (`DiffHelper.numbered_diff/2`, what the
  # version history draws) of the whole values, not `mark_text/1`'s cut.
  # A side that had no value is no lines at all: a value that appeared
  # reads as added lines only, one that went as removed lines only.
  #
  # Drawn each time the panel renders (a presence change re-renders it), so
  # each side is cut at `@diff_max_lines` lines first: the diff stays cheap
  # on a large Script, and `diff_cut?/2` says the rest is behind Show full.

  defp mark_diff(nil, to), do: whole_side(:added, to)
  defp mark_diff(from, nil), do: whole_side(:removed, from)

  defp mark_diff(from, to),
    do: DiffHelper.numbered_diff(diff_text(from), diff_text(to))

  defp whole_side(type, value) do
    value
    |> diff_text()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.map(fn {line, n} ->
      {old, new} = if type == :added, do: {nil, n}, else: {n, nil}
      %{type: type, old: old, new: new, segments: [{:eq, line}]}
    end)
  end

  defp diff_max_lines, do: @diff_max_lines

  defp diff_text(value), do: value |> full_text() |> first_lines()

  defp full_text(text) when is_binary(text), do: text
  defp full_text(value), do: Jason.encode!(value, pretty: true)

  defp first_lines(text),
    do:
      text
      |> String.split("\n", parts: @diff_max_lines + 1)
      |> Enum.take(@diff_max_lines)
      |> Enum.join("\n")

  # Whether either side runs past the lines the diff compares.
  defp diff_cut?(from, to),
    do: Enum.any?([from, to], &(&1 != nil and line_count(full_text(&1)) > @diff_max_lines))

  defp line_count(text), do: length(String.split(text, "\n", parts: @diff_max_lines + 2))

  defp mark_text(nil), do: "(none)"
  defp mark_text(text) when is_binary(text), do: String.slice(text, 0, 2000)
  defp mark_text(value), do: value |> Jason.encode!(pretty: true) |> String.slice(0, 2000)

  @doc """
  Solid chips for `participants`, in one row of a fixed height that never
  wraps: a header that shows them keeps its height whoever comes and
  goes. The first participant gets a chip in its colour, its name cut at
  `max-w-[8rem]`; the others are one "+N" (`<id>-more`), and the row's
  title names everyone. The row takes the width its header has left
  (`flex-[0_1000_auto]`, `min-w-0`): beside a title it gives way first,
  so the title stays readable however narrow the header is.

  `node`, when given, adds "is typing…" for a participant typing in it (with
  `fields`, in one of them) and puts a typing participant first. `size: :sm`
  is for a subsection's heading line, under a step heading that already
  names everyone: a dot per participant in its colour (up to three, then
  "+N"), the name in its title and for a screen reader, a typing participant's
  dot pulsing.
  """
  attr :id, :string, required: true
  attr :participants, :list, required: true
  attr :node, :string, default: nil
  attr :fields, :list, default: nil
  attr :where, :string, default: "in this step"
  attr :size, :atom, default: :md, values: [:md, :sm]

  def chips(assigns) do
    %{participants: participants, node: node, fields: fields} = assigns
    typing? = fn participant -> node != nil and typing_in_node?(participant, node, fields) end
    participants = Enum.sort_by(participants, &if(typing?.(&1), do: 0, else: 1))

    assigns =
      assign(assigns,
        first: List.first(participants),
        first_typing?: participants != [] and typing?.(hd(participants)),
        more: length(participants) - 1,
        title:
          Enum.map_join(participants, "; ", fn participant ->
            chip_title(participant, nil) <> if(typing?.(participant), do: ", typing", else: "")
          end) <> " — " <> assigns.where
      )

    ~H"""
    <span
      :if={@first && @size == :sm}
      id={@id}
      title={@title}
      data-editing-count={@more + 1}
      class="flex h-4 shrink-0 flex-nowrap items-center gap-1"
    >
      <span
        :for={participant <- Enum.take(@participants, 3)}
        data-editing-participant={participant.id}
        data-editing-mode={participant.mode}
        data-editing-typing={typing_in_node?(participant, @node, @fields) && @node && "true"}
        title={chip_title(participant, nil)}
        class={[
          "inline-block h-2.5 w-2.5 rounded-full ring-2 ring-white dark:ring-gray-800",
          solid(participant.id),
          to_string(participant.mode) == "watch" && "opacity-70",
          @node && typing_in_node?(participant, @node, @fields) && "animate-pulse"
        ]}
      >
        <span class="sr-only">
          {participant.name}{if @node && typing_in_node?(participant, @node, @fields),
            do: " is typing…"}
        </span>
      </span>
      <span
        :if={length(@participants) > 3}
        id={@id <> "-more"}
        data-editing-more={length(@participants) - 3}
        class="text-[11px] font-semibold text-gray-500 dark:text-gray-400"
      >
        +{length(@participants) - 3}
      </span>
    </span>
    <span
      :if={@first && @size != :sm}
      id={@id}
      title={@title}
      data-editing-count={@more + 1}
      class="flex h-5 min-w-0 flex-[0_1000_auto] flex-nowrap items-center gap-1 overflow-hidden"
    >
      <span
        data-editing-participant={@first.id}
        data-editing-mode={@first.mode}
        data-editing-typing={@first_typing? && "true"}
        class={[
          "inline-flex min-w-0 max-w-[8rem] items-center gap-1 whitespace-nowrap rounded-full leading-none font-semibold text-white shadow-sm",
          "h-5 px-2 text-xs",
          solid(@first.id),
          to_string(@first.mode) == "watch" && "opacity-70"
        ]}
      >
        <.icon name="hero-user" class="w-3 h-3 shrink-0" />
        <span class="truncate">
          {@first.name}<span :if={@first_typing?} class="font-normal">{" is typing…"}</span>
        </span>
      </span>
      <span
        :if={@more > 0}
        id={@id <> "-more"}
        data-editing-more={@more}
        class={[
          "inline-flex shrink-0 items-center whitespace-nowrap rounded-full leading-none font-semibold bg-gray-200 text-gray-700 dark:bg-gray-700 dark:text-gray-200",
          "h-5 px-1.5 text-xs"
        ]}
      >
        +{@more}
      </span>
    </span>
    """
  end

  @doc """
  The others in any of `fields` of `node`, or typing in one of them: who
  a subsection holding those fields (an Id & description, an Advanced, a
  plugin's Configuration) shows on its heading line.
  """
  @spec in_fields(map() | nil, String.t() | nil, [String.t()]) :: [map()]
  def in_fields(%{} = collab, node, fields) when is_binary(node) do
    collab.participants
    |> Enum.reject(&(&1.id == collab.me))
    |> Enum.filter(fn participant ->
      (participant.focus == node and participant[:field] in fields) or
        typing_in_node?(participant, node, fields)
    end)
  end

  def in_fields(_collab, _node, _fields), do: []

  @doc """
  The card classes for a node others are in: a left bar and (unless
  `ring: false`) a ring in the colour of the first of them; nil when
  nobody else is in it. Both are box shadows: the card's box, and so the
  page around it, keeps its size.
  """
  @spec node_accent(map() | nil, String.t() | nil, keyword()) :: String.t() | nil
  def node_accent(collab, node, opts \\ []) do
    case in_node(collab, node) do
      [participant | _] ->
        {bar, ring} = accent(participant.id)

        if Keyword.get(opts, :ring, true),
          do: "#{bar} ring-2 #{ring}",
          else: bar

      [] ->
        nil
    end
  end

  @doc """
  On a field: the others in it, a chip each in their colour, and "<name>
  is typing…" for one whose last change to it is under the session's
  `typing_ms` old. Drawn over the page, never in its flow (`class` places
  it in the field's wrapper, which is `relative`; by default at the right
  of the label row), so a chip that comes or goes moves nothing. With
  `overlay`, over content of its own, it lets clicks through. The field
  stays enabled for everyone; the last change wins.
  """
  attr :node, :string, default: nil
  attr :field, :string, required: true
  attr :collab, :map, default: nil
  attr :class, :string, default: "right-0 top-0"
  attr :overlay, :boolean, default: false

  def in_field(assigns) do
    marks = field_marks(assigns.collab, assigns.node, assigns.field)
    marked = MapSet.new(marks, & &1.agent)

    assigns =
      assign(assigns,
        marks: marks,
        participants:
          assigns.collab
          |> in_field_participants(assigns.node, assigns.field)
          |> Enum.reject(fn {participant, _typing?} ->
            MapSet.member?(marked, participant.name)
          end),
        chip_class: @field_chip,
        open_key: "field:#{assigns.node}:#{assigns.field}",
        # The editor's id prefix (`EditingFeedback.collab/7`).
        id_prefix: Map.get(assigns.collab || %{}, :id_prefix, "editing")
      )

    ~H"""
    <div
      :if={@marks != []}
      id={"#{@id_prefix}-mark-in-" <> dom_key(@node, @field)}
      class={["absolute z-20 flex flex-col items-end gap-1", @class]}
    >
      <.mark_pill
        id={"#{@id_prefix}-mark-" <> dom_key(@node, @field)}
        open_key={@open_key}
        marks={@marks}
        collab={@collab}
        compact
      />
      <.mark_panel
        :if={@collab.open == @open_key}
        id={"#{@id_prefix}-mark-panel-" <> dom_key(@node, @field)}
        marks={@marks}
        collab={@collab}
        class="w-[28rem] max-w-[80vw]"
      />
    </div>
    <div
      :if={@participants != [] and @marks == []}
      id={"#{@id_prefix}-in-" <> dom_key(@node, @field)}
      class={[
        "absolute z-10 flex max-w-[70%] flex-nowrap items-center justify-end gap-1 overflow-hidden",
        @overlay && "pointer-events-none",
        @class
      ]}
    >
      <span
        :for={{participant, typing?} <- @participants}
        data-editing-participant={participant.id}
        data-editing-typing={typing? && "true"}
        title={chip_title(participant, nil) <> ", in this field"}
        class={@chip_class}
      >
        <span
          class={["inline-block w-1.5 h-1.5 rounded-full", color(participant.id)]}
          aria-hidden="true"
        ></span>
        {participant.name}<span :if={typing?} class="text-gray-500 dark:text-gray-400 italic">{" is typing…"}</span>
      </span>
    </div>
    """
  end

  # ── pointers and carets ────────────────────────────────────────────────

  @cursor_name_max 200

  @doc """
  An `editing_cursor` event's kind and position, with only the keys the
  session protocol names (`Editing.Session.cursor/4`): a pointer's
  `rx`/`ry` clamped to 0..1, a caret's `offset` (and `input`, the text
  input's index in its field) a non-negative integer. A nil position is
  no pointer or caret. `{:ok, kind, position}` or `{:error, reason}`.
  """
  @spec cursor_params(map()) :: {:ok, :pointer | :caret, map() | nil} | {:error, String.t()}
  def cursor_params(%{"kind" => kind} = params) when kind in ["pointer", "caret"] do
    kind = String.to_existing_atom(kind)

    case cursor_position(kind, Map.get(params, "position")) do
      {:ok, position} -> {:ok, kind, position}
      :error -> {:error, "bad #{kind} position"}
    end
  end

  def cursor_params(_params), do: {:error, "bad kind"}

  defp cursor_position(_kind, nil), do: {:ok, nil}

  defp cursor_position(:pointer, %{"node" => node, "rx" => rx, "ry" => ry} = position)
       when is_number(rx) and is_number(ry) do
    with {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "rx" => unit(rx), "ry" => unit(ry)}}
    end
  end

  defp cursor_position(:caret, %{"node" => node, "offset" => offset} = position)
       when is_integer(offset) and offset >= 0 do
    input = Map.get(position, "input", 0)

    with true <- is_integer(input) and input >= 0,
         {:ok, node, field} <- cursor_place(node, Map.get(position, "field")) do
      {:ok, %{"node" => node, "field" => field, "offset" => offset, "input" => input}}
    else
      _bad -> :error
    end
  end

  defp cursor_position(_kind, _position), do: :error

  defp cursor_place(node, field)
       when is_binary(node) and node != "" and byte_size(node) <= @cursor_name_max and
              (is_nil(field) or (is_binary(field) and byte_size(field) <= @cursor_name_max)) do
    field = if is_binary(field) and field != "", do: field
    {:ok, node, field}
  end

  defp cursor_place(_node, _field), do: :error

  defp unit(value), do: value |> max(0) |> min(1) |> Kernel.*(1.0)

  # The others whose focus is on `node`.
  defp in_node(%{} = collab, node) when is_binary(node),
    do: Enum.filter(collab.participants, &(&1.focus == node and &1.id != collab.me))

  defp in_node(_collab, _node), do: []

  # The others in `{node, field}`, or typing in it, each with whether it
  # is typing there.
  defp in_field_participants(%{} = collab, node, field) when is_binary(node) do
    collab.participants
    |> Enum.reject(&(&1.id == collab.me))
    |> Enum.map(&{&1, typing_in?(&1, node, field)})
    |> Enum.filter(fn {participant, typing?} ->
      typing? or (participant.focus == node and participant[:field] == field)
    end)
  end

  defp in_field_participants(_collab, _node, _field), do: []

  defp typing_in?(participant, node, field),
    do: match?(%{node: ^node, field: ^field}, participant[:typing])

  # Typing in `node`, in one of `fields` when they are given.
  defp typing_in_node?(participant, node, fields) do
    case participant[:typing] do
      %{node: ^node, field: field} -> is_nil(fields) or field in fields
      %{node: ^node} -> is_nil(fields)
      _other -> false
    end
  end

  defp jump_to(_places, _participant, nil), do: nil

  defp jump_to(places, participant, _jump) do
    case places[participant.id] do
      %{jump: item} when is_binary(item) -> item
      _ -> nil
    end
  end

  defp place_title(title, %{title: place}) when is_binary(place), do: title <> "\n" <> place
  defp place_title(title, _place), do: title

  defp chip_title(participant, me) do
    who = if participant.id == me, do: "You", else: participant.name
    kind = if to_string(participant.participant_kind) == "agent", do: " (an agent)", else: ""
    mode = if to_string(participant.mode) == "watch", do: "watching", else: "editing"
    where = if participant[:remote], do: ", on another instance", else: ""
    "#{who}#{kind}, #{mode}#{where}"
  end
end
