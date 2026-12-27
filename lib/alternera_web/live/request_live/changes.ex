defmodule AlterneraWeb.RequestLive.Changes do
  @moduledoc """
  The parts of a request's page that follow it changing
  (`Alternera.Intakes.Versions`): the notices above the answers (a yes a
  change made stale, what changed since it was built), the line under an
  answer, the **Changes** tab (one timeline of the edits, grouped per
  person, and what happened to the request on the way: submitted, a yes
  given or gone stale, moved, built), the **Changes** rail card, **Not
  built yet**, and what a built thing still lacks.

  Every change is saved as it is made, so nothing here saves or throws
  away. People see dates and names; a version number only where the
  request was built (`Intake.build_number`). The revision numbers stay
  internal.

  Every event they send (`changes_filter`, `open_reschedule`,
  `reschedule`, `withdraw_coming`) is handled by `RequestLive.Show`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Callout, only: [callout: 1]
  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Versions
  alias AlterneraWeb.Components.RecordPage
  alias Phoenix.LiveView.JS

  # ---- Who decides --------------------------------------------------------

  @doc """
  The deciders around a key the type marks "changes the decision": `yes`
  whose yes stands, `waits` whose yes a later change made stale, `asked`
  everyone a change to it asks again. All empty for any other key.
  """
  def deciders_of(request, asks, key) do
    if Versions.decision_keys(request, [key]) == [] do
      %{yes: [], waits: [], asked: []}
    else
      %{
        yes: for(ask <- asks, ask.yes, uniq: true, do: ask.decider),
        waits: for(ask <- asks, is_nil(ask.yes) and ask.earlier, uniq: true, do: ask.decider),
        asked: for(ask <- asks, uniq: true, do: ask.decider)
      }
    end
  end

  @doc "The deciders the request waits for again: a later change made their yes stale."
  def waits_for(asks),
    do: for(ask <- asks, is_nil(ask.yes) and ask.earlier, uniq: true, do: ask.decider)

  defp first_decider(asks) do
    Enum.find_value(asks, fn ask -> (ask.yes || ask.earlier) && ask.decider end)
  end

  defp labels(keys, fields), do: Enum.map(keys, &Versions.label(&1, fields))

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  defp built_names(links),
    do: links |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.join(", ")

  # The changes after the first submit, newest first, that still change
  # something (a change put back folds to nothing).
  defp edits(versions),
    do: Enum.filter(versions.saved, &((&1.number || 0) > 1 and &1.changes != %{}))

  # The changes not built yet: after the revision it was built as of.
  defp since_built(versions, request) do
    if request.built_version,
      do: Enum.filter(edits(versions), &(&1.number > request.built_version)),
      else: []
  end

  defp at(version), do: version.applied_at || version.inserted_at

  @doc "When a yes was given, or nil."
  def yes_at(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> time
      _ -> nil
    end
  end

  def yes_at(_yes), do: nil

  # ---- Above the answers --------------------------------------------------

  attr :request, :map, required: true
  attr :versions, :map, required: true
  attr :waits, :list, default: []
  attr :links, :list, default: []
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

  @doc """
  What stands above the answers: the deciders a change asks again. What
  changed since the request was built is the Next step card's
  (`next_step/1`).
  """
  def change_notices(assigns) do
    request = assigns.request

    assigns =
      assign(assigns,
        decision: Enum.find(assigns.versions.saved, &(&1.number == request.decision_version))
      )

    ~H"""
    <.callout
      :if={@waits != [] and @request.status not in [:draft, :declined]}
      kind={:warning}
      id="request-waits-yes"
      class="mb-4"
    >
      <:title>
        Waits for {Enum.join(@waits, " and ")}'s yes again
      </:title>
      <p>
        <span :if={@decision && @decision.decision_keys != []}>
          {Enum.join(labels(@decision.decision_keys, @fields), " and ")} changed{if @request.decision_changed_at,
            do: " on #{day(@request.decision_changed_at)}"}, after {Enum.join(@waits, " and ")} said yes, so they were asked again.
        </span>
        Work can go on{if @links != [], do: ": #{built_names(@links)} keeps running what was built"}, and a release with the change cannot be activated before the yes.
      </p>
    </.callout>
    """
  end

  # ---- Under an answer ----------------------------------------------------

  attr :key, :string, required: true
  attr :marks, :map, required: true
  attr :request, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}
  attr :asks, :list, default: []
  attr :editable, :boolean, default: false

  @doc "The marks under an answer (`Components.change_mark/1`)."
  def mark_line(assigns) do
    assigns =
      assign(assigns,
        mark: Map.get(assigns.marks, assigns.key),
        yes_from: deciders_of(assigns.request, assigns.asks, assigns.key).asked
      )

    ~H"""
    <span :if={@mark} class="block" id={"mark-#{@key}"}>
      <.change_mark
        key={@key}
        marks={@marks}
        request={@request}
        fields={@fields}
        names={@names}
        yes_from={@yes_from}
      />
    </span>
    """
  end

  # ---- The Changes tab ----------------------------------------------------

  @doc """
  The request's timeline, newest first: each change (one person's edits
  folded together, with what each key was before and after), and the
  milestones between them: the moves of its status (Built with the
  version it stamped), and each decider's yes, marked when a later change
  made it stale. `filter` is `"all"`, `"built"` (since the latest build)
  or `"yes"` (since the first decider's yes).
  """
  def timeline(request, versions, asks, events, filter) do
    built_events =
      events
      |> Enum.filter(&(&1.kind == :status and &1.to_status == :built))
      |> Enum.sort_by(& &1.inserted_at, DateTime)

    yeses = yes_entries(asks)

    changes =
      for version <- edits(versions), do: %{kind: :change, at: at(version), version: version}

    since = since(filter, built_events, yeses)

    (changes ++ moves(request, events, built_events) ++ yeses)
    |> Enum.filter(&(since == nil or DateTime.compare(&1.at, since) == :gt))
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
  end

  # Each status move, a move to built numbered with the build it stamped
  # (counted back from the request's `build_number`).
  defp moves(request, events, built_events) do
    total = length(built_events)

    builds =
      built_events
      |> Enum.with_index(1)
      |> Map.new(fn {event, i} -> {event.id, (request.build_number || 0) - (total - i)} end)

    for event <- events, event.kind == :status do
      %{kind: :move, at: event.inserted_at, event: event, build: Map.get(builds, event.id)}
    end
  end

  # Each decider's yes, the current one or the earlier one a change made
  # stale.
  defp yes_entries(asks) do
    for ask <- asks,
        yes = ask.yes || ask.earlier,
        time = yes_at(yes),
        time != nil do
      %{kind: :yes, at: time, ask: ask, yes: yes, stale: ask.yes == nil}
    end
  end

  defp since("built", built_events, _yeses),
    do: built_events |> List.last() |> then(&(&1 && &1.inserted_at))

  defp since("yes", _built_events, yeses),
    do: yeses |> Enum.map(& &1.at) |> Enum.min(DateTime, fn -> nil end)

  defp since(_filter, _built_events, _yeses), do: nil

  attr :request, :map, required: true
  attr :versions, :map, required: true
  attr :asks, :list, default: []
  attr :events, :list, default: []
  attr :filter, :string, default: "all"
  attr :view, :string, default: "side", doc: "how a change is drawn: \"side\" or \"inline\""
  attr :rescheduling, :string, default: nil
  attr :editable, :boolean, default: false
  attr :fields, :list, default: []
  attr :names, :map, default: %{}
  attr :links, :list, default: []

  @doc """
  The Changes tab: the coming changes, then the timeline (`timeline/5`),
  filtered to what happened since it was built or since a decider's yes.
  """
  def changes_tab(assigns) do
    assigns =
      assign(assigns,
        entries:
          timeline(
            assigns.request,
            assigns.versions,
            assigns.asks,
            assigns.events,
            assigns.filter
          ),
        decider: first_decider(assigns.asks),
        deciders: for(ask <- assigns.asks, uniq: true, do: ask.decider)
      )

    ~H"""
    <%!-- The tab's intro and filter in a card of their own, so the column
         starts with a card like the ones beside it. --%>
    <div class="alternera-card mb-3.5" id="changes-head">
      <RecordPage.card_head
        title="Changes"
        sub="Every change since it was submitted, newest first, and what happened to the request on the way. One person's edits close together show as one."
        help={:request_changes}
      >
        <:actions>
          <div class="alternera-change-filter">
            <div
              class="alternera-segmented"
              role="radiogroup"
              aria-label="How a change is shown"
              id="changes-view"
              phx-hook="ChangesView"
              data-view={@view}
            >
              <button
                :for={{value, words} <- [{"side", "Side by side"}, {"inline", "Inline"}]}
                type="button"
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@view == value)}
                phx-click="changes_view"
                phx-value-view={value}
                id={"changes-view-#{value}"}
              >
                {words}
              </button>
            </div>
            <div
              :if={@request.build_number > 0 or @decider}
              class="alternera-segmented"
              role="radiogroup"
              aria-label="Which changes"
              id="changes-filter"
            >
              <button
                type="button"
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@filter == "all")}
                phx-click="changes_filter"
                phx-value-filter="all"
              >
                All
              </button>
              <button
                :if={@request.build_number > 0}
                type="button"
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@filter == "built")}
                phx-click="changes_filter"
                phx-value-filter="built"
              >
                Since version {@request.build_number} was built
              </button>
              <button
                :if={@decider}
                type="button"
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@filter == "yes")}
                phx-click="changes_filter"
                phx-value-filter="yes"
              >
                Since {@decider}'s yes
              </button>
            </div>
          </div>
        </:actions>
      </RecordPage.card_head>
    </div>

    <div class="grid gap-3.5" id="changes-list">
      <article
        :for={coming <- @versions.coming}
        class="alternera-card alternera-change-card"
        data-coming
        id={"change-coming-#{coming.id}"}
      >
        <header>
          <span class="alternera-change-n">Coming</span>
          <span class="alternera-pill alternera-pill-blue">Starts {day(coming.starts_on)}</span>
          <span :if={coming.why} class="alternera-change-why">{coming.why}</span>
          <time>Planned {day(coming.inserted_at)}{if coming.author_name,
            do: " by #{coming.author_name}"}</time>
          <button
            :if={@editable and @rescheduling != coming.id}
            type="button"
            id={"change-coming-#{coming.id}-date"}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
            phx-click="open_reschedule"
            phx-value-id={coming.id}
          >
            Change the date
          </button>
        </header>
        <form
          :if={@editable and @rescheduling == coming.id}
          id={"change-coming-#{coming.id}-form"}
          phx-submit="reschedule"
          class="alternera-change-body flex flex-wrap items-center gap-2"
        >
          <input type="hidden" name="coming[id]" value={coming.id} />
          <label class="alternera-change-src" for={"change-coming-#{coming.id}-day"}>Starts on</label>
          <input
            type="date"
            id={"change-coming-#{coming.id}-day"}
            name="coming[starts_on]"
            value={Date.to_iso8601(coming.starts_on)}
            class="alternera-input-sm"
          />
          <button type="submit" class="alternera-btn alternera-btn-primary alternera-btn-xs">Move it</button>
          <button
            type="button"
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
            phx-click="withdraw_coming"
            phx-value-id={coming.id}
            data-confirm="Withdraw this coming change? It is never made."
          >
            Withdraw it
          </button>
          <button type="button" class="alternera-link-btn" phx-click="close_reschedule">Cancel</button>
          <span class="alternera-change-src w-full">A day that is not after today makes the change now.</span>
        </form>
        <div class="alternera-change-body">
          <.change_rows
            changes={coming.changes}
            fields={@fields}
            names={@names}
            view={@view}
            id={"change-coming-#{coming.id}"}
          />
          <div class="alternera-change-src">
            {source_sentence(coming.source)}{ahead_sentence(@request, coming)} It is made on {day(
              coming.starts_on
            )}.
          </div>
        </div>
      </article>

      <%= for entry <- @entries do %>
        <%= case entry.kind do %>
          <% :change -> %>
            <% version = entry.version %>
            <article
              class="alternera-card alternera-change-card"
              data-now={version.number == @request.version}
              id={"change-version-#{version.number}"}
            >
              <header>
                <span class="alternera-change-n">{version.author_name || "Someone"}</span>
                <span
                  :if={not_built?(@request, version.number)}
                  class="alternera-pill alternera-pill-amber"
                >
                  Not built yet
                </span>
                <span
                  :if={version.decision_keys != [] and @deciders != []}
                  class="alternera-pill alternera-pill-orange"
                >
                  Asked for a yes again
                </span>
                <span :if={version.why} class="alternera-change-why">{version.why}</span>
                <time>{when_text(version)}</time>
              </header>
              <div class="alternera-change-body">
                <.change_rows
                  changes={version.changes}
                  fields={@fields}
                  names={@names}
                  view={@view}
                  id={"change-version-#{version.number}"}
                />
                <div class="alternera-change-src flex items-center gap-3">
                  <span class="grow">
                    {source_sentence(version.source)}{yes_sentence(version, @deciders)}
                  </span>
                  <% steps = undo_steps(version) %>
                  <button
                    :if={@editable and version.changes != %{}}
                    type="button"
                    id={"change-version-#{version.number}-undo"}
                    class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
                    phx-click="undo_version"
                    phx-value-number={version.number}
                    data-confirm="Undo this change? Each answer it changed goes back to what it was before it, as a new change. The changes after it stay."
                  >
                    <.icon name="hero-arrow-uturn-left" class="w-3.5 h-3.5" />
                    {if length(steps) > 1, do: "Undo all", else: "Undo this change"}
                  </button>
                  <button
                    :if={@editable and version.number < @request.version}
                    type="button"
                    id={"change-version-#{version.number}-restore"}
                    class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
                    phx-click="restore_version"
                    phx-value-number={version.number}
                    data-confirm={"Restore version #{version.number}? The request goes back to how it was right after this change, and every change after it is undone, as one new change. The history keeps them all."}
                  >
                    <.icon name="hero-clock" class="w-3.5 h-3.5" /> Restore this version
                  </button>
                </div>
                <%!-- Saves folded into this card, each with its own undo. --%>
                <details
                  :if={length(undo_steps(version)) > 1}
                  class="alternera-change-steps"
                  id={"change-version-#{version.number}-steps"}
                >
                  <summary>{length(undo_steps(version))} steps in this change</summary>
                  <div
                    :for={{step, index} <- undo_steps(version)}
                    class="alternera-change-step"
                    id={"change-version-#{version.number}-step-#{index}"}
                  >
                    <div class="alternera-change-step-head">
                      <span class="min-w-0">
                        <span class="alternera-change-step-what">
                          {step_summary(step["changes"], @fields, @names)}
                        </span>
                        <span class="ml-1.5">{step_time(step["at"])}</span>
                      </span>
                      <button
                        :if={@editable}
                        type="button"
                        id={"change-version-#{version.number}-step-#{index}-undo"}
                        class="alternera-btn alternera-btn-outline alternera-btn-xs"
                        phx-click="undo_step"
                        phx-value-number={version.number}
                        phx-value-step={index}
                        data-confirm="Undo this step? What it changed goes back to what it was before it, as a new change."
                      >
                        <.icon name="hero-arrow-uturn-left" class="w-3.5 h-3.5" /> Undo
                      </button>
                    </div>
                    <.change_rows
                      changes={step["changes"]}
                      fields={@fields}
                      names={@names}
                      view="inline"
                      id={"change-version-#{version.number}-step-#{index}-rows"}
                    />
                  </div>
                </details>
              </div>
            </article>
          <% :move when is_binary(entry.event.note) and entry.event.note != "" -> %>
            <%!-- A move with a message (a hand-over's, sent to the
                 requester) is a card like a change, the message as
                 Markdown under its line. --%>
            <article
              class="alternera-card alternera-change-card"
              id={"change-move-#{entry.event.id}"}
              data-built={entry.event.to_status == :built}
            >
              <header class="alternera-change-milestone">
                <span class="alternera-change-dot"></span>
                <b>{move_words(entry)}</b>
                <span>{day_time(entry.at)} · {person_name(entry.event.actor, "Alternera")}</span>
              </header>
              <div
                id={"change-move-#{entry.event.id}-note"}
                class="alternera-change-note alternera-md"
              >
                {AlterneraWeb.Markdown.prose(entry.event.note)}
              </div>
            </article>
          <% :move -> %>
            <div
              class="alternera-change-milestone"
              id={"change-move-#{entry.event.id}"}
              data-built={entry.event.to_status == :built}
            >
              <span class="alternera-change-dot"></span>
              <b>{move_words(entry)}</b>
              <span>{day_time(entry.at)} · {person_name(entry.event.actor, "Alternera")}</span>
            </div>
          <% :yes -> %>
            <div
              class="alternera-change-milestone"
              id={"change-yes-#{entry.ask.system_id}"}
              data-stale={entry.stale}
            >
              <span class="alternera-change-dot"></span>
              <b>{entry.ask.decider} said yes for {entry.ask.system}</b>
              <span>{day_time(entry.at)}{if entry.yes["by"] && entry.yes["by"] != entry.ask.decider,
                do: " · recorded by #{entry.yes["by"]}"}</span>
              <span :if={entry.stale} class="alternera-pill alternera-pill-orange">No longer counts: a later change asks again</span>
            </div>
        <% end %>
      <% end %>

      <p :if={@entries == [] and @versions.coming == []} class="alternera-page-note">
        Nothing changed in that time.
      </p>
    </div>
    """
  end

  defp move_words(%{event: %{to_status: :built}, build: n}) when is_integer(n) and n > 0,
    do: "Built · version #{n}"

  defp move_words(%{event: %{to_status: :submitted, from_status: from}})
       when from in [nil, :draft],
       do: "Submitted"

  defp move_words(%{event: event}), do: "Moved to #{String.downcase(Flow.label(event.to_status))}"

  defp day_time(time), do: Calendar.strftime(time, "%-d %b, %H:%M")

  # One person's edits may span a while: from the first to the last.
  defp when_text(version) do
    first = version.inserted_at
    last = at(version)

    if DateTime.diff(last, first) < 60,
      do: day_time(last),
      else: "#{day_time(first)}–#{Calendar.strftime(last, "%H:%M")}"
  end

  attr :changes, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

  attr :view, :string,
    default: "side",
    doc: "\"side\" (before and after side by side) or \"inline\""

  attr :id, :string,
    default: "change",
    doc: "the card's id, which the side-by-side folds' ids start with"

  @doc """
  The changed answers of a version, a coming change or a suggestion
  (`changes`: key => `%{"from", "to"}`), side by side or inline.
  """
  def change_rows(%{view: "side"} = assigns) do
    ~H"""
    <div
      :for={{key, change} <- Enum.sort_by(@changes, &elem(&1, 0))}
      class="alternera-change-side"
      id={"#{@id}-#{key}"}
    >
      <div class="alternera-change-side-key">{Versions.label(key, @fields)}</div>
      <div class="alternera-change-side-grid">
        <div class="alternera-change-side-head">Before</div>
        <div class="alternera-change-side-head" data-after>After</div>
        <%= for {row, index} <- Enum.with_index(side_rows(key, change, @fields, @names)) do %>
          <%= case row do %>
            <% {:fold, lines} -> %>
              <%!-- The button stays: it opens the lines and closes them again. --%>
              <button
                type="button"
                class="alternera-change-side-fold"
                id={"#{@id}-#{key}-fold-#{index}"}
                aria-expanded="false"
                aria-controls={"#{@id}-#{key}-folded-#{index}"}
                phx-click={
                  JS.toggle_class("hidden",
                    to:
                      "##{@id}-#{key}-folded-#{index}, ##{@id}-#{key}-fold-#{index} [data-fold-words]"
                  )
                  |> JS.toggle_attribute({"aria-expanded", "true", "false"})
                }
              >
                <span data-fold-words>
                  {count(length(lines), "unchanged line", "unchanged lines")} · show
                </span>
                <span data-fold-words class="hidden">
                  Hide {count(length(lines), "unchanged line", "unchanged lines")}
                </span>
              </button>
              <div class="contents hidden" id={"#{@id}-#{key}-folded-#{index}"}>
                <%= for line <- lines do %>
                  <div class="alternera-change-side-cell" data-same><.side_text text={line} /></div>
                  <div class="alternera-change-side-cell" data-same data-after>
                    <.side_text text={line} />
                  </div>
                <% end %>
              </div>
            <% {:same, line} -> %>
              <div class="alternera-change-side-cell" data-same><.side_text text={line} /></div>
              <div class="alternera-change-side-cell" data-same data-after>
                <.side_text text={line} />
              </div>
            <% {:changed, old, new} -> %>
              <div class="alternera-change-side-cell" data-old={if old, do: "true"}>
                <.side_text :if={old} text={old} />
                <span :if={!old} class="alternera-page-note">(new)</span>
              </div>
              <div class="alternera-change-side-cell" data-new={if new, do: "true"} data-after>
                <.side_text :if={new} text={new} />
                <span :if={!new} class="alternera-page-note">(removed)</span>
              </div>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  def change_rows(assigns) do
    ~H"""
    <div :for={{key, change} <- Enum.sort_by(@changes, &elem(&1, 0))} class="alternera-change-row">
      <span>{Versions.label(key, @fields)}</span>
      <div>
        <%= cond do %>
          <% rows?(change) -> %>
            <% {added, removed} = row_changes(change) %>
            <ins :for={row <- added} class="block">+ {value_words(key, [row], @fields, @names)}</ins>
            <del :for={row <- removed} class="block">{value_words(key, [row], @fields, @names)}</del>
          <% Versions.same?(change["from"], nil) -> %>
            <ins>{value_words(key, change["to"], @fields, @names)}</ins>
          <% true -> %>
            <del>{value_words(key, change["from"], @fields, @names)}</del>
            → <ins>{value_words(key, change["to"], @fields, @names)}</ins>
        <% end %>
      </div>
    </div>
    """
  end

  attr :text, :string, required: true

  # One line of a side-by-side change, its Markdown drawn.
  defp side_text(assigns) do
    ~H"""
    <div class="alternera-md">{AlterneraWeb.Markdown.to_html(@text, [])}</div>
    """
  end

  @doc """
  A change as the side-by-side view draws it: the lines before and after
  (a long text by its lines, a list item by item), paired as
  `{:same, line}`, `{:changed, old, new}` (either side nil when a line
  was added or removed) and, in a text, `{:fold, lines}` for a run of
  unchanged lines.
  """
  def side_rows(key, %{"from" => from, "to" => to}, fields, names) do
    old = side_lines(key, from, fields, names)
    new = side_lines(key, to, fields, names)
    rows = pair(List.myers_difference(old, new), [])

    if is_binary(from) or is_binary(to), do: fold(rows), else: rows
  end

  defp side_lines(_key, value, _fields, _names) when value in [nil, "", []], do: []

  defp side_lines(_key, text, _fields, _names) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp side_lines(key, list, fields, names) when is_list(list),
    do: Enum.map(list, &value_words(key, [&1], fields, names))

  defp side_lines(key, value, fields, names), do: [value_words(key, value, fields, names)]

  # Removed lines next to the added ones that took their place, one for
  # one; the rest stand against nothing.
  defp pair([], acc), do: Enum.reverse(acc)

  defp pair([{:eq, lines} | rest], acc),
    do: pair(rest, Enum.reverse(Enum.map(lines, &{:same, &1})) ++ acc)

  defp pair([{:del, old}, {:ins, new} | rest], acc), do: pair(rest, zip(old, new, acc))
  defp pair([{:del, old} | rest], acc), do: pair(rest, zip(old, [], acc))
  defp pair([{:ins, new} | rest], acc), do: pair(rest, zip([], new, acc))

  defp zip([], [], acc), do: acc
  defp zip([o | old], [n | new], acc), do: zip(old, new, [{:changed, o, n} | acc])
  defp zip([o | old], [], acc), do: zip(old, [], [{:changed, o, nil} | acc])
  defp zip([], [n | new], acc), do: zip([], new, [{:changed, nil, n} | acc])

  # In a text, unchanged lines fold away: shown only beside a change.
  defp fold(rows) do
    rows
    |> Enum.chunk_by(&match?({:same, _}, &1))
    |> Enum.flat_map(fn
      [{:same, _} | _] = same -> [{:fold, Enum.map(same, &elem(&1, 1))}]
      changed -> changed
    end)
  end

  # A list of rows (systems, flows, data that moves) changes row by row.
  defp rows?(%{"from" => from, "to" => to}),
    do: rows_or_empty?(from) and rows_or_empty?(to) and (is_list(from) or is_list(to))

  defp rows_or_empty?(nil), do: true
  defp rows_or_empty?(list) when is_list(list), do: Enum.all?(list, &is_map/1)
  defp rows_or_empty?(_value), do: false

  defp row_changes(%{"from" => from, "to" => to}) do
    from = from || []
    to = to || []
    {Enum.reject(to, &(&1 in from)), Enum.reject(from, &(&1 in to))}
  end

  # A version's steps that changed something, each with its index among
  # all its steps (the index undo_step takes).
  defp undo_steps(version) do
    version
    |> Versions.steps()
    |> Enum.with_index()
    |> Enum.reject(fn {step, _index} -> (step["changes"] || %{}) == %{} end)
  end

  # What a step did, in a few words: "Removed IFS", "Moved PX",
  # "Changed How often". Each key it changed gives one phrase.
  defp step_summary(changes, fields, names) do
    changes
    |> Enum.sort_by(fn {key, _change} -> key end)
    |> Enum.map_join("; ", fn {key, change} -> key_summary(key, change, fields, names) end)
  end

  defp key_summary("_systems", change, _fields, names) do
    id = fn row -> row["id"] end
    from = Enum.map(change["from"] || [], id)
    to = Enum.map(change["to"] || [], id)
    name = &Map.get(names, &1, "a removed system")

    added = Enum.map(to -- from, &("Added " <> name.(&1)))
    removed = Enum.map(from -- to, &("Removed " <> name.(&1)))

    moved =
      if added == [] and removed == [] and from != to,
        do: ["Moved " <> Enum.map_join(moved_ids(from, to), ", ", name)],
        else: []

    phrase(added ++ removed ++ moved, "Changed the systems")
  end

  defp key_summary(key, change, fields, names) when key in ["_flows", "_data_rows"] do
    noun = if key == "_flows", do: "flow", else: "row"
    {added, removed} = row_changes(change)
    words = fn row -> row["name"] || row["what"] || value_words(key, [row], fields, names) end

    phrase(
      Enum.map(added, &"Added #{noun} #{words.(&1)}") ++
        Enum.map(removed, &"Removed #{noun} #{words.(&1)}"),
      "Changed the #{noun}s"
    )
  end

  # The scenarios a request changes in its spec, row by row (each has an
  # id): a row that is new says its kind, one that went was dropped, one
  # that stayed and says something else was changed.
  defp key_summary("_scenario_changes", change, _fields, _names) do
    from = Map.new(rows_by_id(change["from"]))
    to = rows_by_id(change["to"])
    quoted = fn row -> "“#{row["text"]}”" end

    written =
      Enum.flat_map(to, fn {id, row} ->
        before = Map.get(from, id)

        cond do
          before == row ->
            []

          before == nil or before["kind"] != row["kind"] ->
            [scenario_verb(row["kind"]) <> " the scenario " <> quoted.(row)]

          true ->
            [scenario_change_words(before, row) <> " " <> quoted.(row)]
        end
      end)

    kept = MapSet.new(to, &elem(&1, 0))

    dropped =
      for {id, row} <- rows_by_id(change["from"]),
          not MapSet.member?(kept, id),
          do: "Dropped the change of " <> quoted.(row)

    phrase(written ++ dropped, "Changed the scenarios")
  end

  defp key_summary("_estimate_wanted", %{"to" => true}, _fields, _names),
    do: "Asked for an estimate before the build"

  defp key_summary("_estimate_wanted", _change, _fields, _names),
    do: "No longer asks for an estimate before the build"

  defp key_summary(key, _change, fields, _names), do: "Changed " <> Versions.label(key, fields)

  defp rows_by_id(rows),
    do: for(%{"id" => id} = row <- List.wrap(rows), is_map(row), do: {id, row})

  defp scenario_verb("added"), do: "Added"
  defp scenario_verb("reworded"), do: "Reworded"
  defp scenario_verb("removed"), do: "Removed"
  defp scenario_verb(_kind), do: "Changed"

  # What a change of a row that stays is about: where it sits, what it
  # says, or only what proves it and why.
  defp scenario_change_words(before, row) do
    said = ~w(text given when then question)

    cond do
      Map.take(before, said) != Map.take(row, said) -> "Changed the wording of"
      before["feature"] != row["feature"] -> "Moved"
      before["why"] != row["why"] -> "Changed why of"
      true -> "Changed the proof of"
    end
  end

  defp phrase([], fallback), do: fallback
  defp phrase(parts, _fallback), do: Enum.join(parts, "; ")

  # The systems whose place in the list changed.
  defp moved_ids(from, to) do
    from
    |> Enum.with_index()
    |> Enum.reject(fn {id, index} -> Enum.at(to, index) == id end)
    |> Enum.map(fn {id, _index} -> id end)
    |> then(fn ids -> if length(ids) > 2, do: Enum.take(ids, 1), else: ids end)
  end

  defp step_time(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M")

  defp step_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> Calendar.strftime(at, "%H:%M")
      _ -> ""
    end
  end

  defp step_time(_at), do: ""

  defp source_sentence(%{"kind" => "message", "label" => label}) when is_binary(label),
    do: "From #{label}."

  defp source_sentence(%{"kind" => "import"}), do: "Imported."

  defp source_sentence(%{"kind" => "undo", "version" => n, "step" => step}),
    do: "Undoes step #{step + 1} of version #{n}."

  defp source_sentence(%{"kind" => "undo", "version" => n}),
    do: "Undoes the change of version #{n}."

  defp source_sentence(%{"kind" => "restore", "version" => n}),
    do: "Puts the request back to version #{n}."

  defp source_sentence(%{"kind" => "assistant"}), do: "By the assistant."
  defp source_sentence(_source), do: ""

  defp yes_sentence(%{decision_keys: [_ | _]}, [_ | _] = deciders),
    do:
      " It changes what #{Enum.join(deciders, " and ")} decided about, so they were asked again."

  defp yes_sentence(_version, [_ | _] = deciders),
    do: " No new yes: it changes nothing #{Enum.join(deciders, " and ")} decided about."

  defp yes_sentence(_version, []), do: ""

  defp ahead_sentence(request, coming) do
    day = Date.add(coming.starts_on, -Versions.ahead_days())
    builder = person_name(request.assignee, "The builder")

    cond do
      coming.task_made -> " #{builder} has a task for it."
      Versions.built_something?(request) -> " #{builder} gets a task on #{day(day)}."
      true -> ""
    end
  end

  # ---- The rail -----------------------------------------------------------

  attr :request, :map, required: true
  attr :versions, :map, required: true
  attr :links, :list, required: true, doc: "`Submissions.resolve_links/1`"
  attr :tasks, :list, required: true
  attr :fields, :list, required: true
  attr :builder, :boolean, required: true, doc: "whether the reader builds the request"

  slot :build,
    doc:
      "the build step of a request in progress, for its builder (`RequestLive.Features.build_step/1`)"

  slot :estimate,
    doc:
      "an estimate the requester asked for (`RequestLive.EstimateCard.next/1`): first in the card"

  slot :agree,
    doc:
      "what the scenarios' tests wait for, the reader's word or someone else's (`RequestLive.TestWord.card/1`)"

  attr :told, :boolean,
    default: false,
    doc: "whether the `agree` slot says whose turn it is, in place of Start building and of done"

  attr :builds, :boolean,
    default: true,
    doc:
      "whether the reader is the one who builds it; with `told`, the builder's tasks are for them alone"

  slot :confirm, doc: "the requester's word on what was built, under a built request's step"

  @doc """
  The Next step card, first on the rail: where the request stands and the
  one thing to do next, with its button for whoever builds it (others
  read the sentence). After a build it also holds what changed since
  (with What changed), the changes coming, and the task that brings what
  was built up to date. A request in progress shows its builder the
  build step under it (the `build` slot), whose button is then the
  card's main one. An estimate the requester asked for comes first (the
  `estimate` slot), a built request's confirmation is under the step
  (the `confirm` slot). Nothing to do and neither of them, no card.
  """
  def next_step(assigns) do
    request = assigns.request
    since = since_built(assigns.versions, request)
    coming = assigns.versions.coming

    step = step(request, assigns.links, assigns.tasks, coming)

    assigns =
      assign(assigns,
        step: step,
        changed:
          if(request.build_number > 0 and since != [],
            do:
              labels(since |> Enum.flat_map(&Map.keys(&1.changes)) |> Enum.uniq(), assigns.fields)
          ),
        coming: if(request.build_number > 0, do: coming, else: []),
        said: assigns.told and said?(step, request, assigns.builds),
        building:
          assigns.builder and request.status == :in_progress and assigns.build != [] and
            step != nil,
        task:
          Enum.find(assigns.tasks, fn task ->
            task.state != :done and (is_integer(task.request_version) or task.request_change_id)
          end)
      )

    ~H"""
    <div
      :if={@step || @estimate != [] || @confirm != []}
      class="alternera-card alternera-next-step"
      id="request-next-step"
    >
      <h4>Next step</h4>
      {render_slot(@estimate)}
      <p :if={@changed} class="text-sm mb-2" id="request-next-step-changed">
        Changed since version {@request.build_number} was built: {Enum.join(@changed, ", ")}.
        <button
          type="button"
          id="request-what-changed"
          class="alternera-link-btn"
          phx-click="tab"
          phx-value-tab="changes"
        >
          What changed
        </button>
      </p>
      <p :for={coming <- @coming} class="text-sm mb-2">
        Coming on {day(coming.starts_on)}: {Enum.join(labels(Map.keys(coming.changes), @fields), ", ")}.
      </p>
      {render_slot(@agree)}
      {if @building and @told, do: render_slot(@build)}
      <%!-- With the build step under it, "everything is done" is said by
           that step's button. --%>
      <p
        :if={@step && not @said && not (@building and Map.get(@step, :ready, false))}
        class={["text-sm", @told && "mt-3"]}
        id="request-next-step-text"
      >
        {@step.text}
      </p>
      <dl :if={@task} class="alternera-rail-props mt-2">
        <dt>Task</dt>
        <dd>
          {@task.title}
          <small class="block alternera-page-note">
            {person_name(@task.assignee_user, "Nobody yet")}{if @task.due_on,
              do: " · by #{day(@task.due_on)}"}
          </small>
        </dd>
      </dl>
      <button
        :if={(@builder and @step) && @step.button && not @said}
        type="button"
        id="request-next-step-go"
        class={[
          "alternera-btn alternera-btn-sm mt-3",
          if(@building, do: "alternera-btn-secondary", else: "alternera-btn-primary")
        ]}
        phx-click={elem(@step.button, 1)}
        phx-value-tab={elem(@step.button, 2)}
      >
        {elem(@step.button, 0)}
      </button>
      {if @building and not @told, do: render_slot(@build)}
      {render_slot(@confirm)}
    </div>
    """
  end

  # Whether the `agree` slot has said it all: the start of an approved
  # request, that nothing is left, and to a reader who does not build it
  # whose turn it is.
  defp said?(nil, _request, _builds?), do: false
  defp said?(_step, _request, false), do: true
  defp said?(_step, %{status: :approved}, _builds?), do: true
  defp said?(step, _request, _builds?), do: Map.get(step, :ready, false)

  # Where the request stands, in one sentence, and the button that does
  # the next thing: `{label, event, tab}` (the `tab` event takes the tab,
  # another event none), or nil when only someone else can act. A
  # submitted request has none: Before you approve is its next step.
  defp step(%{status: :approved}, _links, _tasks, _coming),
    do: %{text: "Approved. Start building it.", button: {"Start building", "start_building", nil}}

  defp step(%{status: :in_progress} = request, links, tasks, _coming) do
    next = request.build_number + 1

    case {request.build_number, behind(request, links), Enum.reject(tasks, &(&1.state == :done))} do
      {built, behind, _open} when built > 0 and behind != [] ->
        %{
          text:
            "#{length(behind)} of #{length(links)} things built still need the changes since version #{built}. Mark each up to date, or finish its task.",
          button: {"Show what is left", "tab", "result"}
        }

      # On any build, the first or a rebuild: a task still open is work
      # still to do, whatever the links say.
      {_built, _behind, open} when open != [] ->
        %{
          text: "#{length(open)} of #{length(tasks)} tasks still to do.",
          button: {"Show the tasks", "tab", "work"}
        }

      _ready ->
        %{
          text: "Everything is done. It can be built as version #{next}.",
          button: nil,
          ready: true
        }
    end
  end

  defp step(%{status: :built, build_number: built} = request, links, _tasks, coming)
       when built > 0 do
    cond do
      request.version > (request.built_version || request.version) or
          behind(request, links) != [] ->
        %{
          text: "Start version #{built + 1} to bring what was built up to date.",
          button: {"Start version #{built + 1}", "start_building", nil}
        }

      coming != [] ->
        %{text: "Get what was built ready before the change's day.", button: nil}

      true ->
        nil
    end
  end

  defp step(_request, _links, _tasks, _coming), do: nil

  # The objects built against an older version than the request's.
  defp behind(request, links) do
    Enum.filter(links, fn %{link: link} ->
      against = link.built_version || request.built_version
      is_integer(against) and against < request.version
    end)
  end

  attr :request, :map, required: true
  attr :versions, :map, required: true
  attr :asks, :list, default: []
  attr :events, :list, default: []
  attr :links, :list, default: []
  attr :tasks, :list, default: []
  attr :fields, :list, default: []

  @doc """
  The Changes rail card: the last change, the latest build, the latest
  yes, what is coming.
  """
  def changes_card(assigns) do
    request = assigns.request
    last = List.first(edits(assigns.versions))

    built_at =
      assigns.events
      |> Enum.filter(&(&1.kind == :status and &1.to_status == :built))
      |> Enum.map(& &1.inserted_at)
      |> Enum.max(DateTime, fn -> nil end)

    yes =
      assigns.asks
      |> Enum.filter(& &1.yes)
      |> Enum.max_by(&(yes_at(&1.yes) || ~U[2000-01-01 00:00:00Z]), DateTime, fn -> nil end)

    assigns =
      assign(assigns,
        last: last,
        built_at: built_at,
        since: since_built(assigns.versions, request),
        yes: yes,
        waits: waits_for(assigns.asks)
      )

    ~H"""
    <div class="alternera-card" id="request-versions">
      <h4>Changes</h4>
      <ul class="alternera-versions">
        <li id="request-versions-now">
          <span>Last</span>
          <div>
            <%= if @last do %>
              <b>{day(at(@last))}</b>
              <small>{@last.author_name || "Someone"}{if @waits != [], do: " · waits for a yes"}</small>
            <% else %>
              <b>No changes since it was submitted</b>
            <% end %>
          </div>
        </li>
        <li :if={@request.build_number > 0} id="request-versions-built">
          <span>Built</span>
          <div>
            Version {@request.build_number}
            <small>
              {built_line(@built_at, @links, @since)}
            </small>
          </div>
        </li>
        <li :if={@yes} id="request-versions-yes">
          <span>Yes</span>
          <div>
            {@yes.decider}
            <small>{day(yes_at(@yes.yes))}</small>
          </div>
        </li>
        <li :for={coming <- @versions.coming}>
          <span>Coming</span>
          <div>
            {day(coming.starts_on)}<small>{Enum.join(labels(Map.keys(coming.changes), @fields), ", ")}</small>
          </div>
        </li>
      </ul>
      <p class="mt-3 text-sm">
        <button type="button" class="alternera-link-btn" phx-click="tab" phx-value-tab="changes">
          See every change
        </button>
      </p>
    </div>
    """
  end

  defp built_line(built_at, links, since) do
    [
      built_at && day(built_at),
      links != [] && count(length(links), "thing built", "things built"),
      since != [] && "changed since"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc """
  How far the request had got when something was built against it: the
  version its build stamped, or the day of the change it was built as of
  (a link names a revision, `IntakeLink.built_version`).
  """
  def against_words(_request, _versions, nil), do: "Not said"

  def against_words(request, versions, against) do
    cond do
      against == request.built_version and request.build_number > 0 ->
        "Version #{request.build_number}"

      version = Enum.find(versions.saved, &(&1.number == against)) ->
        "As it was on #{day(at(version))}"

      true ->
        "An earlier state"
    end
  end

  attr :request, :map, required: true
  attr :against, :any, default: nil
  attr :versions, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

  @doc "What a built thing does not cover yet: the changes after the revision it was built against, then the coming changes."
  def still_to_do(assigns) do
    against = assigns.against || 0

    assigns =
      assign(assigns,
        lagging:
          assigns.versions
          |> edits()
          |> Enum.filter(&(&1.number > against))
          |> Enum.sort_by(& &1.number)
      )

    ~H"""
    <span :if={@lagging == [] and @versions.coming == []} class="alternera-page-note">Nothing</span>
    <span :for={version <- @lagging} class="block alternera-needed">
      {day(at(version))}: {Enum.join(labels(Map.keys(version.changes), @fields), ", ")}
    </span>
    <span :for={coming <- @versions.coming} class="block alternera-page-note">
      Coming {day(coming.starts_on)}: {Enum.join(labels(Map.keys(coming.changes), @fields), ", ")}
    </span>
    """
  end
end
