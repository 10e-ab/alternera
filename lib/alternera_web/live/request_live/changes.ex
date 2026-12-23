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
  What stands above the answers: the deciders a change asks again, and
  what changed since the request was built.
  """
  def change_notices(assigns) do
    request = assigns.request

    assigns =
      assign(assigns,
        since_built: since_built(assigns.versions, request),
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

    <.callout
      :if={@request.build_number > 0 && (@since_built != [] or @versions.coming != [])}
      kind={:info}
      id="request-since-built"
      class="mb-4"
    >
      <:title>
        {since_built_title(@request, @since_built, @versions.coming)}
      </:title>
      <div class="flex flex-wrap items-center gap-3">
        <p class="grow">
          <span :if={@since_built != []}>
            {Enum.join(
              labels(@since_built |> Enum.flat_map(&Map.keys(&1.changes)) |> Enum.uniq(), @fields),
              ", "
            )}.
          </span>
          <span :for={coming <- @versions.coming}>
            From {day(coming.starts_on)}: {Enum.join(labels(Map.keys(coming.changes), @fields), ", ")}.
          </span>
        </p>
        <button
          type="button"
          id="request-what-changed"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="tab"
          phx-value-tab="changes"
        >
          What changed
        </button>
      </div>
    </.callout>
    """
  end

  defp since_built_title(request, since, coming) do
    first =
      if since == [],
        do: nil,
        else: "Changed since version #{request.build_number} was built"

    second =
      case coming do
        [] -> nil
        [one] -> "1 change coming on #{day(one.starts_on)}"
        many -> "#{length(many)} changes coming, the first on #{day(hd(many).starts_on)}"
      end

    case {first, second} do
      {nil, second} -> second
      {first, nil} -> first
      {first, second} -> first <> ", and " <> String.downcase(second)
    end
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
                <div class="alternera-change-src">
                  {source_sentence(version.source)}{yes_sentence(version, @deciders)}
                </div>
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
              <span :if={entry.event.note} class="alternera-page-note">{entry.event.note}</span>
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

  defp change_rows(%{view: "side"} = assigns) do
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

  defp change_rows(assigns) do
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

  defp source_sentence(%{"kind" => "message", "label" => label}) when is_binary(label),
    do: "From #{label}."

  defp source_sentence(%{"kind" => "import"}), do: "Imported."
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
  attr :asks, :list, default: []
  attr :events, :list, default: []
  attr :links, :list, default: []
  attr :tasks, :list, default: []
  attr :fields, :list, default: []

  @doc """
  The Changes rail card (the last change, the latest build, the latest
  yes, what is coming), and Not built yet with its task while something
  built lags.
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

    task =
      Enum.find(assigns.tasks, fn task ->
        task.state != :done and (is_integer(task.request_version) or task.request_change_id)
      end)

    assigns =
      assign(assigns,
        last: last,
        built_at: built_at,
        since: since_built(assigns.versions, request),
        task: task,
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
    <div
      :if={@request.build_number > 0 && (@since != [] or @versions.coming != [])}
      class="alternera-card"
      id="request-not-built"
    >
      <h4>Not built yet</h4>
      <p class="text-sm mb-2">
        {if @since == [],
          do: "Nothing since version #{@request.build_number} was built",
          else:
            "#{count(length(@since), "change", "changes")} since version #{@request.build_number} was built"}{if @versions.coming !=
                                                                                                                   [],
                                                                                                                 do:
                                                                                                                   ", and #{length(@versions.coming)} coming",
                                                                                                                 else:
                                                                                                                   ""}.
      </p>
      <dl :if={@task} class="alternera-rail-props">
        <dt>Task</dt>
        <dd>
          {@task.title}
          <small class="block alternera-page-note">
            {person_name(@task.assignee_user, "Nobody yet")}{if @task.due_on,
              do: " · by #{day(@task.due_on)}"}
          </small>
        </dd>
      </dl>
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
