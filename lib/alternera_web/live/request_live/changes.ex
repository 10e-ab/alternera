defmodule AlterneraWeb.RequestLive.Changes do
  @moduledoc """
  The parts of a request's page that follow it changing
  (`Alternera.Intakes.Versions`): the notices above the answers (someone
  else's draft change, a version waiting for a yes, what changed since it
  was built), the line under an answer, the **Changes** tab, the
  **Versions** rail card with your draft change as its first row (saved or
  thrown away there), **Not built yet**, and what a built thing still lacks.

  Every event they send (`undo_change`, `discard_change`, `save_change`,
  `look_at_draft`, `changes_filter`, `compare`,
  `reschedule`, `withdraw_coming`) is handled by `RequestLive.Show`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Callout, only: [callout: 1]
  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Versions
  alias AlterneraWeb.Components.RecordPage
  alias Phoenix.LiveView.JS

  # ---- Who decides --------------------------------------------------------

  @doc """
  The deciders around a key the type marks "changes the decision": `yes`
  whose yes stands, `waits` whose yes is to an earlier version, `asked`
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

  @doc "The deciders the saved version waits for: their yes is to an earlier one."
  def waits_for(asks),
    do: for(ask <- asks, is_nil(ask.yes) and ask.earlier, uniq: true, do: ask.decider)

  @doc "Who said yes to which version: version => names."
  def yeses_by_version(asks) do
    for ask <- asks, yes = ask.yes || ask.earlier, reduce: %{} do
      acc -> Map.update(acc, yes_version(yes), [ask.decider], &(&1 ++ [ask.decider]))
    end
  end

  defp yes_version(yes), do: Owners.yes_version(yes) || 1

  @doc "The saved versions the Changes tab shows, by its filter."
  def shown_versions(versions, request, _asks, "built"),
    do: Enum.filter(versions.saved, &((&1.number || 0) > (request.built_version || 0)))

  def shown_versions(versions, _request, asks, "yes") do
    since =
      asks
      |> Enum.flat_map(&List.wrap(&1.yes || &1.earlier))
      |> Enum.map(&yes_version/1)
      |> Enum.min(fn -> 0 end)

    Enum.filter(versions.saved, &((&1.number || 0) > since))
  end

  def shown_versions(versions, _request, _asks, _filter), do: versions.saved

  defp first_decider(asks) do
    Enum.find_value(asks, fn ask -> (ask.yes || ask.earlier) && ask.decider end)
  end

  defp labels(keys, fields), do: Enum.map(keys, &Versions.label(&1, fields))

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  defp built_names(links),
    do: links |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.join(", ")

  # ---- Above the answers --------------------------------------------------

  attr :request, :map, required: true
  attr :draft, :map, default: nil
  attr :drafting, :boolean, default: false
  attr :versions, :map, required: true
  attr :waits, :list, default: []
  attr :links, :list, default: []
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

  @doc """
  What stands above the answers: the draft change (yours, or a quiet line
  for someone else's), the version waiting for a decider's yes, and what
  changed since the request was built.
  """
  def change_notices(assigns) do
    request = assigns.request

    since_built =
      Enum.filter(assigns.versions.saved, &((&1.number || 0) > (request.built_version || 0)))

    assigns =
      assign(assigns,
        authors: draft_authors(assigns.draft),
        since_built: if(request.built_version, do: since_built, else: []),
        decision: Enum.find(assigns.versions.saved, &(&1.number == request.decision_version))
      )

    ~H"""
    <%!-- Your draft change is saved or thrown away in the Versions card;
         on a narrow screen, where that card sits below the page, this line
         says it is there. --%>
    <a
      :if={@drafting}
      href="#request-versions"
      id="request-draft"
      class="alternera-request-quiet lg:hidden"
    >
      <span class="alternera-change-mark" style="margin:0"><.icon_pencil /></span>
      <span>
        <b>Your draft change</b>
        to version {@request.version}: {count(map_size(@draft.values), "answer", "answers")}.
      </span>
      <span class="alternera-link-btn ml-auto whitespace-nowrap">Save or throw away</span>
    </a>

    <div :if={@draft && not @drafting} class="alternera-request-quiet" id="request-draft-quiet">
      <span class="alternera-change-mark" style="margin:0"><.icon_pencil /></span>
      <span>
        <b>{Enum.join(@authors, " and ")}</b>
        {if length(@authors) == 1, do: "has", else: "have"} a draft change to {count(
          map_size(@draft.values),
          "answer",
          "answers"
        )}, not saved yet. You see version {@request.version}.
      </span>
      <button
        type="button"
        id="request-look-at-draft"
        class="alternera-link-btn ml-auto whitespace-nowrap"
        phx-click="look_at_draft"
      >
        Look at the draft
      </button>
    </div>

    <.callout
      :if={@waits != [] and @request.status not in [:draft, :declined]}
      kind={:warning}
      id="request-waits-yes"
      class="mb-4"
    >
      <:title>
        Version {@request.decision_version} waits for {Enum.join(@waits, " and ")}'s yes
      </:title>
      <p>
        <span :if={@decision && @decision.decision_keys != []}>
          It changes {Enum.join(labels(@decision.decision_keys, @fields), " and ")}, which {Enum.join(
            @waits,
            " and "
          )} decided about{if @request.decision_changed_at,
            do: ", and they were asked on #{day(@request.decision_changed_at)}"}.
        </span>
        Work can go on{if @links != [], do: ": #{built_names(@links)} keeps running what was built"}, and a release built against version {@request.decision_version} cannot be activated before the yes.
      </p>
    </.callout>

    <.callout
      :if={@request.built_version && (@since_built != [] or @versions.coming != [])}
      kind={:info}
      id="request-since-built"
      class="mb-4"
    >
      <:title>
        {since_built_title(@since_built, @versions.coming)}
      </:title>
      <div class="flex flex-wrap items-center gap-3">
        <p class="grow">
          <span :if={@links != []}>{built_names(@links)} was built against version {@request.built_version}.</span>
          <span :for={version <- Enum.reverse(@since_built)}>
            Version {version.number}: {Enum.join(labels(Map.keys(version.changes), @fields), ", ")}.
          </span>
          <span :for={coming <- @versions.coming}>
            From {day(coming.starts_on)}: {coming.why}.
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

  defp since_built_title(since, coming) do
    first =
      if since == [],
        do: nil,
        else: count(length(since), "change", "changes") <> " since it was built"

    second =
      case coming do
        [] -> nil
        [one] -> "1 coming on #{day(one.starts_on)}"
        many -> "#{length(many)} coming, the first on #{day(hd(many).starts_on)}"
      end

    case {first, second} do
      {nil, second} -> second
      {first, nil} -> first
      {first, second} -> first <> ", and " <> second
    end
  end

  defp draft_authors(nil), do: []

  defp draft_authors(draft) do
    draft.marks
    |> Map.values()
    |> Enum.sort_by(&(&1["at"] || ""))
    |> Enum.map(& &1["by"])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp icon_pencil(assigns) do
    ~H"""
    <AlterneraWeb.CoreComponents.icon name="hero-pencil-square-mini" class="alternera-draft-mark" />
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

  @doc "The marks under an answer (`Components.change_mark/1`) and its Undo while it is in your draft."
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
      <button
        :if={@editable and @mark.draft}
        type="button"
        id={"undo-#{@key}"}
        class="alternera-link-btn text-xs"
        phx-click="undo_change"
        phx-value-key={@key}
      >
        Undo
      </button>
    </span>
    """
  end

  # ---- The draft change, in the Versions card ------------------------------

  attr :request, :map, required: true
  attr :draft, :map, required: true
  attr :fields, :list, default: []
  attr :asks, :list, default: []
  attr :links, :list, default: []

  @doc """
  The draft change as the first row of the Versions card, above Now: the
  next version, what is in it, Save… and Throw away. Save… opens, in the
  card, the why, an optional start date and whose yes the change needs
  again (or that the builder is told). The form opens and closes on the
  client, so it stays open while the page updates.
  """
  def draft_row(assigns) do
    keys = Map.keys(assigns.draft.values)
    decides = Versions.decision_keys(assigns.request, keys)
    deciders = for ask <- assigns.asks, uniq: true, do: ask.decider

    assigns =
      assign(assigns,
        keys: keys,
        decides: decides,
        deciders: deciders,
        builder: person_name(assigns.request.assignee, nil),
        default_day: Date.utc_today() |> Date.add(14) |> Date.to_iso8601()
      )

    ~H"""
    <li id="request-versions-draft">
      <span>Draft</span>
      <div>
        <b class="inline-flex items-center gap-1">
          <span class="alternera-change-mark" style="margin:0"><.icon_pencil /></span>
          Version {@request.version + 1}
        </b>
        <small>
          <span id="change-bar-count">{count(length(@keys), "answer", "answers")}</span>: {Enum.join(
            labels(@keys, @fields),
            ", "
          )}. Only editors see it.
        </small>
        <div id="change-bar-actions" class="flex flex-wrap gap-2 mt-2">
          <button
            type="button"
            id="change-bar-open"
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
            phx-click={
              JS.hide(to: "#change-bar-actions")
              |> JS.show(to: "#change-bar")
              |> JS.focus(to: "#change-bar-why")
            }
          >
            Save…
          </button>
          <button
            type="button"
            id="change-bar-discard"
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
            phx-click="discard_change"
            data-confirm="Throw the draft change away? Everything in it, from everyone, is gone."
          >
            Throw away
          </button>
        </div>
        <form id="change-bar" class="hidden mt-2 space-y-2" phx-submit="save_change">
          <textarea
            name="change[why]"
            id="change-bar-why"
            class="alternera-input-sm w-full"
            rows="2"
            placeholder="Why did it change? For example: asked for on the call on Tuesday"
            aria-label="Why it changed"
            required
            maxlength="1000"
          ></textarea>
          <div class="flex flex-wrap items-center gap-2 text-xs">
            <label class="inline-flex items-center gap-1.5">
              <input
                type="checkbox"
                class="alternera-check"
                name="change[starts]"
                value="true"
                id="change-bar-starts"
                phx-click={JS.toggle_attribute({"disabled", "disabled"}, to: "#change-bar-day")}
              /> Starts on
            </label>
            <input
              type="date"
              name="change[starts_on]"
              id="change-bar-day"
              class="alternera-input-xs"
              value={@default_day}
              min={Date.utc_today() |> Date.to_iso8601()}
              aria-label="Starts on"
              disabled
            />
          </div>
          <p
            :if={@decides != [] and @deciders != []}
            class="text-xs"
            id="change-bar-yes"
          >
            <b>Needs {Enum.join(@deciders, " and ")}'s yes again.</b>
            You changed {Enum.join(labels(@decides, @fields), " and ")}, which {Enum.join(
              @deciders,
              " and "
            )} said yes to. They are asked when you save.{if @links != [],
              do:
                " #{built_names(@links)} keeps running what was built; a release with this change waits for the yes."}
          </p>
          <p
            :if={@decides == [] or @deciders == []}
            class="text-xs alternera-page-note"
            id="change-bar-tell"
          >
            {if @builder && @links != [],
              do: "#{@builder} is told it is not built yet. ",
              else: ""}No new yes is needed. Until it is saved everyone else sees version {@request.version}.
          </p>
          <div class="flex flex-wrap gap-2">
            <button
              type="submit"
              id="change-bar-save"
              class="alternera-btn alternera-btn-primary alternera-btn-xs"
            >
              Save as version {@request.version + 1}
            </button>
            <button
              type="button"
              id="change-bar-cancel"
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              phx-click={JS.hide(to: "#change-bar") |> JS.show(to: "#change-bar-actions")}
            >
              Cancel
            </button>
          </div>
        </form>
      </div>
    </li>
    """
  end

  # ---- The Changes tab ----------------------------------------------------

  attr :request, :map, required: true
  attr :versions, :map, required: true
  attr :asks, :list, default: []
  attr :filter, :string, default: "all"
  attr :compare, :any, default: nil
  attr :rescheduling, :string, default: nil
  attr :editable, :boolean, default: false
  attr :fields, :list, default: []
  attr :names, :map, default: %{}
  attr :links, :list, default: []

  @doc """
  Every version of the request, newest first, with the coming changes
  above them: why, who, when, what changed (before → after), where it came
  from and whether it asked for a yes. Filtered to what changed since it
  was built or since a decider's yes; two versions compared.
  """
  def changes_tab(assigns) do
    assigns =
      assign(assigns,
        shown: shown_versions(assigns.versions, assigns.request, assigns.asks, assigns.filter),
        yeses: yeses_by_version(assigns.asks),
        decider: first_decider(assigns.asks),
        deciders: for(ask <- assigns.asks, uniq: true, do: ask.decider),
        numbers: assigns.versions.saved |> Enum.map(& &1.number) |> Enum.reject(&is_nil/1)
      )

    ~H"""
    <%!-- The tab's intro and filter in a card of their own, so the column
         starts with a card like the ones beside it. --%>
    <div class="alternera-card mb-3.5" id="changes-head">
      <RecordPage.card_head
        title="Versions"
        sub="Every saved version of the request, newest first, and the changes coming on a later day."
        help={:request_changes}
      >
        <:actions>
          <div class="alternera-change-filter">
            <div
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
                :if={@request.built_version}
                type="button"
                class="alternera-segment px-3"
                role="radio"
                aria-checked={to_string(@filter == "built")}
                phx-click="changes_filter"
                phx-value-filter="built"
              >
                Since it was built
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
            <form
              :if={length(@numbers) > 1}
              id="changes-compare"
              phx-submit="compare"
              class="inline-flex flex-wrap items-center gap-2"
            >
              <span>Compare version</span>
              <select name="compare[from]" class="alternera-input-xs w-16" aria-label="From version">
                <option
                  :for={n <- Enum.reverse(@numbers)}
                  value={n}
                  selected={n == Enum.min(@numbers)}
                >
                  {n}
                </option>
              </select>
              <span>with</span>
              <select name="compare[to]" class="alternera-input-xs w-16" aria-label="To version">
                <option :for={n <- @numbers} value={n}>{n}</option>
              </select>
              <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-xs">
                Compare
              </button>
            </form>
          </div>
        </:actions>
      </RecordPage.card_head>
    </div>

    <div class="grid gap-3.5" id="changes-list">
      <article
        :if={@compare}
        class="alternera-card alternera-change-card"
        data-now
        id="changes-compared"
      >
        <% {from, to} = @compare %>
        <% rows = Versions.between(@versions.saved, from, to) %>
        <header>
          <span class="alternera-change-n">Version {from} → {to}</span>
          <span class="alternera-change-why">
            {if rows == %{}, do: "Nothing differs between them.", else: "What differs between them"}
          </span>
          <button type="button" class="alternera-link-btn" phx-click="close_compare">Close</button>
        </header>
        <div :if={rows != %{}} class="alternera-change-body">
          <.change_rows changes={rows} fields={@fields} names={@names} />
        </div>
      </article>

      <article
        :for={coming <- @versions.coming}
        class="alternera-card alternera-change-card"
        data-coming
        id={"change-coming-#{coming.id}"}
      >
        <header>
          <span class="alternera-change-n">Coming</span>
          <span class="alternera-pill alternera-pill-blue">Starts {day(coming.starts_on)}</span>
          <span class="alternera-change-why">{coming.why}</span>
          <time>Saved {day(coming.inserted_at)}{if coming.author_name, do: " by #{coming.author_name}"}</time>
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
            data-confirm="Withdraw this coming change? It never becomes a version."
          >
            Withdraw it
          </button>
          <button type="button" class="alternera-link-btn" phx-click="close_reschedule">Cancel</button>
          <span class="alternera-change-src w-full">A day that is not after today makes it the next version now.</span>
        </form>
        <div class="alternera-change-body">
          <.change_rows changes={coming.changes} fields={@fields} names={@names} />
          <div class="alternera-change-src">
            {source_sentence(coming.source)}{ahead_sentence(@request, coming)} On {day(
              coming.starts_on
            )} it becomes the next version.
          </div>
        </div>
      </article>

      <article
        :for={version <- @shown}
        class="alternera-card alternera-change-card"
        data-now={version.number == @request.version}
        id={"change-version-#{version.number}"}
      >
        <header>
          <span class="alternera-change-n">Version {version.number}</span>
          <span :if={version.number == @request.version} class="alternera-pill alternera-pill-blue">Now</span>
          <span
            :if={version.number == @request.version and not_built?(@request, version.number)}
            class="alternera-pill alternera-pill-amber"
          >
            Not built yet
          </span>
          <span
            :if={version.number == @request.built_version}
            class="alternera-pill alternera-pill-sky"
          >Built</span>
          <span
            :if={Map.has_key?(@yeses, version.number)}
            class="alternera-pill alternera-pill-sky"
          >
            {Enum.join(Map.get(@yeses, version.number), " and ")} said yes
          </span>
          <span class="alternera-change-why">{version.why}</span>
          <time>{when_who(version)}</time>
        </header>
        <div :if={version.number > 1 and version.changes != %{}} class="alternera-change-body">
          <.change_rows changes={version.changes} fields={@fields} names={@names} />
          <div class="alternera-change-src">
            {source_sentence(version.source)}{yes_sentence(version, @deciders)}
          </div>
        </div>
      </article>

      <p :if={@shown == [] and @versions.coming == []} class="alternera-page-note">
        Nothing changed in that time.
      </p>
    </div>
    """
  end

  attr :changes, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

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

  defp when_who(version) do
    at = Calendar.strftime(version.inserted_at, "%-d %b, %H:%M")
    if version.author_name, do: "#{at} · #{version.author_name}", else: at
  end

  defp source_sentence(%{"kind" => "message", "label" => label}) when is_binary(label),
    do: "From #{label}."

  defp source_sentence(%{"kind" => "import"}), do: "Imported."
  defp source_sentence(_source), do: ""

  defp yes_sentence(%{decision_keys: [_ | _]}, [_ | _] = deciders),
    do: " Asked #{Enum.join(deciders, " and ")} for a fresh yes."

  defp yes_sentence(_version, [_ | _] = deciders),
    do: " Did not need a yes: it changes nothing #{Enum.join(deciders, " and ")} decided about."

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
  attr :links, :list, default: []
  attr :tasks, :list, default: []
  attr :draft, :map, default: nil, doc: "your draft change, when you are editing one"
  attr :fields, :list, default: []

  @doc "The Versions rail card, and Not built yet with its task while something built lags."
  def versions_card(assigns) do
    request = assigns.request
    now = Enum.find(assigns.versions.saved, &(&1.number == request.version))

    since =
      Enum.filter(assigns.versions.saved, &((&1.number || 0) > (request.built_version || 0)))

    task =
      Enum.find(assigns.tasks, fn task ->
        task.state != :done and (is_integer(task.request_version) or task.request_change_id)
      end)

    assigns =
      assign(assigns,
        now: now,
        since: if(request.built_version, do: since, else: []),
        task: task,
        yeses: assigns.asks |> yeses_by_version() |> Enum.max_by(&elem(&1, 0), fn -> nil end),
        waits: waits_for(assigns.asks)
      )

    ~H"""
    <div class="alternera-card" id="request-versions">
      <h4>Versions</h4>
      <ul class="alternera-versions">
        <.draft_row
          :if={@draft}
          request={@request}
          draft={@draft}
          fields={@fields}
          asks={@asks}
          links={@links}
        />
        <li id="request-versions-now">
          <span>Now</span>
          <div>
            <b>Version {@request.version}</b>
            <small :if={@now}>
              {day(@now.inserted_at)}{if @now.author_name, do: ", #{@now.author_name}"}{if @waits !=
                                                                                             [],
                                                                                           do:
                                                                                             " · waits for a yes"}
            </small>
          </div>
        </li>
        <li :if={@request.built_version} id="request-versions-built">
          <span>Built</span>
          <div>
            Version {@request.built_version}
            <small :if={@links != []}>{built_names(@links)}</small>
          </div>
        </li>
        <li :if={@yeses} id="request-versions-yes">
          <span>Yes</span>
          <div>
            Version {elem(@yeses, 0)}
            <small>{Enum.join(elem(@yeses, 1), " and ")} said yes</small>
          </div>
        </li>
        <li :for={coming <- @versions.coming}>
          <span>Coming</span>
          <div>{day(coming.starts_on)}<small>{coming.why}</small></div>
        </li>
      </ul>
      <p class="mt-3 text-sm">
        <button type="button" class="alternera-link-btn" phx-click="tab" phx-value-tab="changes">
          See every change
        </button>
      </p>
    </div>
    <div
      :if={@request.built_version && (@since != [] or @versions.coming != [])}
      class="alternera-card"
      id="request-not-built"
    >
      <h4>Not built yet</h4>
      <p class="text-sm mb-2">
        {if @since == [],
          do: "Nothing since version #{@request.built_version}",
          else:
            "#{count(length(@since), "change", "changes")} since version #{@request.built_version}"}{if @versions.coming !=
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

  attr :request, :map, required: true
  attr :against, :any, default: nil
  attr :versions, :map, required: true
  attr :fields, :list, default: []
  attr :names, :map, default: %{}

  @doc "What a built thing does not cover yet: the versions after its own, then the coming changes."
  def still_to_do(assigns) do
    against = assigns.against || 0

    assigns =
      assign(assigns,
        lagging:
          assigns.versions.saved
          |> Enum.filter(&((&1.number || 0) > against))
          |> Enum.sort_by(& &1.number)
      )

    ~H"""
    <span :if={@lagging == [] and @versions.coming == []} class="alternera-page-note">Nothing</span>
    <span :for={version <- @lagging} class="block alternera-needed">
      Version {version.number}: {Enum.join(labels(Map.keys(version.changes), @fields), ", ")}
    </span>
    <span :for={coming <- @versions.coming} class="block alternera-page-note">
      Coming {day(coming.starts_on)}: {Enum.join(labels(Map.keys(coming.changes), @fields), ", ")}
    </span>
    """
  end
end
