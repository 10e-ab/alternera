defmodule AlterneraWeb.RequestLive.Features do
  @moduledoc """
  A request's **Features** section and what the rail says about it: the
  scenarios the request adds to, rewords in and removes from its spec
  (`Alternera.Intakes.ScenarioChanges.view/2`), feature by feature, each
  with the spec page's proof mark; the form that writes one; the rail's
  **Proof of this change** card; the build step of **Next step** and the
  dialog that builds the request.

  A change's kind is said in a pill (Added, Reworded, Removed) and its
  proof with the spec page's marks (`SpecsLive.Components`): sky for
  proven, orange for not, always with the word.

  Who sees what: everyone who sees the request reads the section; whoever
  may change the request (`RequestLive.Components.can_edit?/3`) adds,
  rewords, removes and drops; the tests and the note of a change are the
  builder's (`RequestLive.Builder.builder?/3`), as the plan is.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.RecordPage, only: [rail_card: 1, prose_field: 1]
  import AlterneraWeb.RequestLive.Components, only: [person_name: 2]

  import AlterneraWeb.SpecsLive.Components,
    only: [cannot_run: 1, outcome: 1, plural: 2, proof_words: 2]

  import AlterneraWeb.RequestLive.TestWord

  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.TestAgreements
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @new_feature "__new__"

  # ── what the page asks ─────────────────────────────────────────────

  @doc "The side menu's count: how many scenario changes a build would still write; nil for none."
  @spec nav_count(struct()) :: String.t() | nil
  def nav_count(request) do
    case ScenarioChanges.summary(request).pending do
      0 -> nil
      count -> "#{count} changed"
    end
  end

  @doc "`nav_count/1` in full, for its tooltip and a screen reader."
  @spec nav_count_label(struct()) :: String.t() | nil
  def nav_count_label(request) do
    case ScenarioChanges.summary(request).pending do
      0 -> nil
      1 -> "1 scenario changed"
      count -> "#{count} scenarios changed"
    end
  end

  @doc "A row's key on the page: the change's id, or the spec's scenario for one left alone."
  @spec key(map()) :: String.t()
  def key(entry), do: entry.id || entry.scenario_id

  @doc "The entry with `key` in the view, with the feature it is listed under: `{feature, entry}` or nil."
  @spec find(map() | nil, String.t()) :: {String.t() | nil, map()} | nil
  def find(nil, _key), do: nil

  def find(view, key) do
    Enum.find_value(view.features, fn feature ->
      Enum.find_value(feature.scenarios, &(key(&1) == key && {feature.name, &1}))
    end)
  end

  @doc """
  The dialog a click opens, and its form's values: `{:ok, modal, params}`,
  or `:error` when what it names is not in the view (any more). `mode` is
  `add`, `edit` (a change of the request), `reword` or `remove` (a
  scenario of the spec the request leaves alone).
  """
  @spec open(map() | nil, struct(), map()) :: {:ok, map(), map()} | :error
  def open(view, _request, %{"mode" => "add"} = params) when is_map(view) do
    {:ok, %{mode: "add", kind: "added", key: nil, text: nil, known: %{}},
     blank_form(params["feature"] || "")}
  end

  def open(view, request, %{"mode" => mode, "key" => key}) when mode in ~w(edit reword remove) do
    case find(view, key) do
      {feature, %{kind: :unchanged} = entry} when mode in ~w(reword remove) ->
        {:ok, modal(mode, if(mode == "remove", do: "removed", else: "reworded"), entry),
         entry_form(entry, feature, [])}

      {feature, %{kind: kind} = entry} when mode == "edit" and kind != :unchanged ->
        row = Enum.find(List.wrap(request.scenario_changes), &(&1["id"] == entry.id)) || %{}

        {:ok, modal(mode, to_string(kind), entry),
         entry_form(entry, feature, List.wrap(row["test_ids"]))}

      _none ->
        :error
    end
  end

  def open(_view, _request, _params), do: :error

  defp modal(mode, kind, entry) do
    %{
      mode: mode,
      kind: kind,
      key: key(entry),
      text: entry.text,
      known: Map.new(entry.tests, &{&1.id, &1})
    }
  end

  defp blank_form(feature) do
    %{
      "feature" => feature,
      "new_feature" => "",
      "text" => "",
      "given" => "",
      "when" => "",
      "then" => "",
      "question" => "",
      "why" => "",
      "note" => "",
      "test_ids" => []
    }
  end

  defp entry_form(entry, feature, test_ids) do
    %{
      "feature" => feature || "",
      "new_feature" => "",
      "text" => entry.text || "",
      "given" => Enum.join(entry.given || [], "\n"),
      "when" => entry.when || "",
      "then" => Enum.join(entry.then || [], "\n"),
      "question" => entry.question || "",
      "why" => entry.why || "",
      "note" => entry.note || "",
      "test_ids" => test_ids
    }
  end

  @doc "The tests picked in the form's values, each once."
  @spec picked(map()) :: [String.t()]
  def picked(params),
    do:
      params |> Map.get("test_ids", []) |> List.wrap() |> Enum.reject(&(&1 == "")) |> Enum.uniq()

  @doc """
  Writes what the dialog holds: `{:ok, request}` or `{:error, sentence |
  error}` (`ScenarioChanges.error_message/1` says either). `prover` says
  whether the tests and the note are this user's to set.
  """
  @spec save(struct(), term(), map() | nil, map(), map(), boolean()) ::
          {:ok, struct()} | {:error, term()}
  def save(request, actor, view, modal, params, prover) do
    with {:ok, attrs} <- attrs(request, view, modal, params, prover) do
      case modal do
        %{mode: "add"} -> ScenarioChanges.add(request, actor, attrs)
        %{mode: "reword", key: key} -> ScenarioChanges.reword(request, actor, key, attrs)
        %{mode: "remove", key: key} -> ScenarioChanges.remove(request, actor, key, attrs)
        %{mode: "edit", key: key} -> ScenarioChanges.update(request, actor, key, attrs)
      end
    end
  end

  # A removal says only why.
  defp attrs(_request, _view, %{kind: "removed"}, params, _prover),
    do: {:ok, %{"why" => params["why"]}}

  defp attrs(request, view, modal, params, prover) do
    spec? = is_map(view) and view.spec != nil

    feature =
      if params["feature"] == @new_feature, do: params["new_feature"], else: params["feature"]

    feature = blank(feature)

    cond do
      blank(params["text"]) == nil ->
        {:error, "Say what happens, in a sentence."}

      spec? and params["feature"] == @new_feature and feature == nil ->
        {:error, "Name the new feature."}

      spec? and feature == nil ->
        {:error, "Choose the feature it belongs under."}

      true ->
        {:ok, params |> said(prover) |> put_feature(request, view, modal, feature)}
    end
  end

  # What the form says of the scenario, with its proof when a builder
  # fills it in.
  defp said(params, prover) do
    said = %{
      "text" => params["text"],
      "given" => lines(params["given"]),
      "when" => params["when"],
      "then" => lines(params["then"]),
      "question" => params["question"],
      "why" => params["why"]
    }

    if prover,
      do: Map.merge(said, %{"test_ids" => picked(params), "note" => params["note"]}),
      else: said
  end

  # A change that says no feature of its own sits where its scenario is:
  # the form shows that feature, and saving it unchanged keeps the row
  # as it is.
  defp put_feature(attrs, request, view, %{mode: "edit", key: key}, feature) do
    row = Enum.find(List.wrap(request.scenario_changes), &(&1["id"] == key)) || %{}

    listed =
      case find(view, key) do
        {name, _entry} -> name
        nil -> nil
      end

    if row["feature"] == nil and feature == listed,
      do: attrs,
      else: Map.put(attrs, "feature", feature)
  end

  defp put_feature(attrs, _request, _view, _modal, feature),
    do: Map.put(attrs, "feature", feature)

  defp lines(text) when is_binary(text),
    do: text |> String.split(~r/\R/u) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp lines(_none), do: []

  defp blank(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_none), do: nil

  # ── counts in words ────────────────────────────────────────────────

  @doc "How many of the changes that can be proven there are: the added and the reworded."
  @spec provable(map()) :: non_neg_integer()
  def provable(totals), do: totals.states |> Map.values() |> Enum.sum()

  @doc "The build step's headline: how far the changed scenarios are proven."
  @spec headline(map() | nil) :: String.t()
  def headline(nil), do: "No scenario changes yet"
  def headline(%{changed: 0}), do: "No scenario changes yet"

  def headline(totals) do
    case {totals.proven, provable(totals)} do
      {_proven, 0} -> "No changed scenario needs proof"
      {all, all} -> "Every changed scenario is proven"
      {proven, of} -> "#{proven} of #{of} changed scenarios are proven"
    end
  end

  @doc "What is not proven, in a sentence; nil when everything is."
  @spec unproven_words(map() | nil) :: String.t() | nil
  def unproven_words(nil), do: nil

  def unproven_words(totals) do
    parts =
      for {state, one, many} <- [
            {:no_test, "has no test yet", "have no test yet"},
            {:waiting, "has a test nobody has agreed on", "have tests nobody has agreed on"},
            {:changed, "changed since it was agreed", "changed since they were agreed"},
            {:note_waiting, "has a note nobody has seen", "have notes nobody has seen"},
            {:not_run, "has a test that has not run", "have tests that have not run"},
            {:failing, "is failing", "are failing"},
            {:cannot_run, "has a test that cannot run", "have tests that cannot run"},
            {:before_change, "fails until the draft is changed",
             "fail until the draft is changed"},
            {:question, "has a question", "have a question"}
          ],
          count = Map.get(totals.standings, state, 0),
          count > 0,
          do: "#{count} #{if count == 1, do: one, else: many}"

    if parts != [], do: Enum.join(parts, ", ") <> "."
  end

  @doc "What a build writes into the spec, in the quiet line under the button."
  @spec writes_words(struct(), map() | nil) :: String.t()
  def writes_words(_request, nil),
    do: "This request names no spec: marking it as built writes its scenarios nowhere."

  def writes_words(request, spec) do
    summary = ScenarioChanges.summary(request)

    parts =
      for {rows, one, many} <- [
            {summary.added, "new scenario", "new scenarios"},
            {summary.reworded, "new wording", "new wordings"},
            {summary.removed, "removal", "removals"}
          ],
          rows != [],
          do: "#{length(rows)} #{if length(rows) == 1, do: one, else: many}"

    case parts do
      [] ->
        "Marking it as built writes no scenario into #{spec.name}."

      parts ->
        "Marking it as built writes #{sentence_list(parts)} into #{spec.name}, and its History says this request did it."
    end
  end

  defp sentence_list([one]), do: one

  defp sentence_list(parts),
    do: Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)

  @doc """
  The sentences of the changed scenarios the assistant is asked for tests
  of, each with its state in words: those that are not proven, or, under
  the rule on tests, those that have no test.
  """
  @spec unproven(map() | nil) :: [String.t()]
  def unproven(nil), do: []

  def unproven(view) do
    for feature <- view.features,
        %{kind: kind, standing: standing} = entry <- feature.scenarios,
        kind in [:added, :reworded],
        not TestAgreements.proven?(standing),
        # Under the rule on tests (`seen`), what lacks a test is the
        # assistant's to write; an agreed one that fails waits for the build.
        not is_map_key(entry, :seen) or standing == :no_test,
        do: "#{entry.text} (#{standing_note(entry)})"
  end

  # A feature's count at the right of its heading: "4 added · 1 reworded ·
  # 3 of 5 proven".
  defp feature_count(scenarios, early) do
    changed = Enum.reject(scenarios, &(&1.kind == :unchanged))
    proofs = for %{standing: standing} <- changed, standing != nil, do: standing

    kinds =
      for {kind, word} <- [added: "added", reworded: "reworded", removed: "removed"],
          count = Enum.count(changed, &(&1.kind == kind)),
          count > 0,
          do: "#{count} #{word}"

    proven =
      if proofs != [] and (not early or Enum.any?(proofs, &TestAgreements.proven?/1)),
        do: ["#{Enum.count(proofs, &TestAgreements.proven?/1)} of #{length(proofs)} proven"],
        else: []

    Enum.join(kinds ++ proven, " · ")
  end

  defp changed?(feature), do: Enum.any?(feature.scenarios, &(&1.kind != :unchanged))

  defp understood(entry) do
    labelled("Given", entry.given || []) ++
      labelled("When", List.wrap(entry.when)) ++ labelled("Then", entry.then || [])
  end

  defp labelled(_label, []), do: []
  defp labelled(label, [first | rest]), do: [{label, first} | Enum.map(rest, &{"And", &1})]

  defp kind_pill(:added), do: {"blue", "Added"}
  defp kind_pill(:reworded), do: {"purple", "Reworded"}
  defp kind_pill(:removed), do: {"gray", "Removed"}

  # What a build does with a change whose scenario the spec changed since
  # (`Alternera.Specs.ScenarioChange`).
  defp stale_words(%{kind: :removed}),
    do:
      "The spec changed this scenario after the removal was written, so a build leaves it in the spec. Drop the change and remove it again to take it out."

  defp stale_words(%{scenario: nil}),
    do: "The spec no longer has this scenario. A build brings it back as it is worded here."

  defp stale_words(_entry),
    do:
      "The spec changed this scenario after this change was written. A build still writes the wording here."

  defp was_text(%{kind: :reworded, was: %{"text" => was}, text: text}) when was != text, do: was
  defp was_text(_entry), do: nil

  # ── the section ────────────────────────────────────────────────────

  @doc "The Features section of a request's page."
  attr :view, :map, default: nil, doc: "`ScenarioChanges.view/2`, nil when it could not be read"
  attr :request, :map, required: true
  attr :editable, :boolean, required: true
  attr :open, :any, required: true, doc: "the keys of the opened rows"
  attr :shown, :any, required: true, doc: "the features whose unchanged scenarios are listed"
  attr :tenant_query, :map, required: true
  attr :word, :map, required: true, doc: "`TestWord.reader/2`"

  def features_section(assigns) do
    features = if assigns.view, do: Enum.with_index(assigns.view.features), else: []
    spec = assigns.view && assigns.view.spec

    assigns =
      assign(assigns,
        early: early?(assigns.request),
        spec: spec,
        unplaced: Enum.filter(features, fn {feature, _index} -> feature.name == nil end),
        changed:
          Enum.filter(features, fn {feature, _index} ->
            feature.name != nil and changed?(feature)
          end),
        unchanged:
          Enum.filter(features, fn {feature, _index} ->
            feature.name != nil and not changed?(feature)
          end)
      )

    ~H"""
    <section id="request-features">
      <%!-- In a card: a sentence above the first card would start this
           column lower than the nav and the rail. --%>
      <div class="alternera-card mb-4 flex flex-wrap items-center gap-3 p-4">
        <p
          class="min-w-0 grow basis-80 text-sm text-gray-900 dark:text-gray-100"
          id="request-features-lead"
        >
          <%= if @spec do %>
            What this request changes in the spec <.link
              id="request-features-spec"
              class="alternera-row-link font-semibold"
              navigate={href(@tenant_query, "/specs/#{@spec.id}", %{"section" => "features"})}
            >{@spec.name}</.link>, feature by feature. Building the request writes these scenarios into the spec; until then the spec reads as before.
          <% else %>
            This request names no spec, so its scenarios stay with the request: marking it as built writes them nowhere.
          <% end %>
          <.help_link topic={:request_features} />
        </p>
        <button
          :if={@editable and @view}
          type="button"
          id="request-add-scenario"
          class="alternera-btn alternera-btn-secondary alternera-btn-sm shrink-0"
          phx-click="open_scenario"
          phx-value-mode="add"
        >
          <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add a scenario
        </button>
      </div>

      <.callout :if={is_nil(@view)} kind={:error} id="request-features-unread">
        The scenarios could not be read.
      </.callout>

      <p
        :if={@view && @view.features == []}
        class="alternera-card alternera-page-note mb-4 p-4"
        id="request-features-none"
      >
        No scenario yet. {if @editable,
          do: "Add one for each thing that should happen.",
          else: "The requester or the builder writes them."}
      </p>

      <%!-- Scenarios the request adds that sit under no feature yet. --%>
      <section
        :for={{feature, _index} <- @unplaced}
        id="request-features-unplaced"
        class="alternera-card alternera-feature-card"
      >
        <h2 class="alternera-page-h2 alternera-spec-feature flex flex-wrap items-baseline gap-x-3 gap-y-1">
          <span>Not placed under a feature yet</span>
          <span class="grow"></span>
          <span class="alternera-page-note text-sm font-normal">
            {feature_count(feature.scenarios, @early)}
          </span>
        </h2>
        <div :if={@spec} class="px-4 pb-3">
          <.callout kind={:warning} id="request-features-unplaced-note">
            Place each of these under a feature before the request is built: a scenario the spec does not know where to put is not written.
          </.callout>
        </div>
        <div class="alternera-feature-rows divide-y divide-gray-200 dark:divide-gray-700">
          <.scenario_row
            :for={entry <- feature.scenarios}
            request_id={@request.id}
            entry={entry}
            open={MapSet.member?(@open, key(entry))}
            editable={@editable}
            tenant_query={@tenant_query}
            word={@word}
            early={@early}
          />
        </div>
      </section>

      <%!-- The features the request changes, each with all its scenarios. --%>
      <section
        :for={{feature, index} <- @changed}
        id={"request-feature-#{index}"}
        data-feature={feature.name}
        class="alternera-card alternera-feature-card scroll-mt-24"
      >
        <.feature_heading feature={feature} index={index} spec={@spec}>
          {feature_count(feature.scenarios, @early)}
        </.feature_heading>
        <div class="alternera-feature-rows divide-y divide-gray-200 dark:divide-gray-700">
          <.scenario_row
            :for={entry <- feature.scenarios}
            request_id={@request.id}
            entry={entry}
            open={MapSet.member?(@open, key(entry))}
            editable={@editable}
            tenant_query={@tenant_query}
            word={@word}
            early={@early}
          />
          <div :if={@editable} class="px-4 py-3">
            <.add_button index={index} feature={feature.name} />
          </div>
        </div>
      </section>

      <%!-- The features it leaves alone: one line each, opened on demand. --%>
      <section
        :for={{feature, index} <- @unchanged}
        id={"request-feature-#{index}"}
        data-feature={feature.name}
        data-unchanged
        class="alternera-card alternera-feature-card scroll-mt-24"
      >
        <% shown = MapSet.member?(@shown, feature.name) %>
        <.feature_heading feature={feature} index={index} spec={@spec}>
          no changes
        </.feature_heading>
        <div class="alternera-feature-rows divide-y divide-gray-200 dark:divide-gray-700">
          <p class="px-4 py-3 text-sm text-gray-700 dark:text-gray-200">
            <%= if feature.scenarios == [] do %>
              No scenario yet in this feature.
            <% else %>
              {plural(length(feature.scenarios), "scenario")}, unchanged by this request.
              <button
                type="button"
                id={"request-feature-#{index}-show"}
                class="alternera-link-btn"
                phx-click="toggle_unchanged"
                phx-value-feature={feature.name}
                aria-expanded={to_string(shown)}
                aria-controls={"request-feature-#{index}-scenarios"}
              >
                {if shown, do: "Hide them", else: "Show them"}
              </button>
              <span :if={@editable and not shown}>to reword or remove one, or to add one here.</span>
            <% end %>
          </p>
          <div
            :if={shown}
            id={"request-feature-#{index}-scenarios"}
            class="divide-y divide-gray-200 dark:divide-gray-700"
          >
            <.scenario_row
              :for={entry <- feature.scenarios}
              request_id={@request.id}
              entry={entry}
              open={MapSet.member?(@open, key(entry))}
              editable={@editable}
              tenant_query={@tenant_query}
              word={@word}
              early={@early}
            />
          </div>
          <div :if={@editable and (shown or feature.scenarios == [])} class="px-4 py-3">
            <.add_button index={index} feature={feature.name} />
          </div>
        </div>
      </section>
    </section>
    """
  end

  attr :feature, :map, required: true
  attr :index, :integer, required: true
  attr :spec, :map, default: nil
  slot :inner_block, required: true

  defp feature_heading(assigns) do
    ~H"""
    <h2 class="alternera-page-h2 alternera-spec-feature flex flex-wrap items-baseline gap-x-3 gap-y-1">
      <span>{@feature.name}</span>
      <span class="alternera-page-note text-sm font-normal" id={"request-feature-#{@index}-where"}>
        {cond do
          @feature.new? and @spec -> "new feature"
          @spec -> "feature in #{@spec.name}"
          true -> "feature"
        end}
      </span>
      <span class="grow"></span>
      <span class="alternera-page-note text-sm font-normal" id={"request-feature-#{@index}-count"}>
        {render_slot(@inner_block)}
      </span>
    </h2>
    """
  end

  attr :index, :integer, required: true
  attr :feature, :string, required: true

  defp add_button(assigns) do
    ~H"""
    <button
      type="button"
      id={"request-feature-#{@index}-add"}
      class="alternera-btn alternera-btn-secondary alternera-btn-sm"
      phx-click="open_scenario"
      phx-value-mode="add"
      phx-value-feature={@feature}
    >
      <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add a scenario
    </button>
    """
  end

  # One scenario: its change mark, its proof mark and its sentence; opened,
  # how it is understood, why, and the tests that prove it.
  attr :entry, :map, required: true
  attr :request_id, :string, required: true
  attr :open, :boolean, required: true
  attr :editable, :boolean, required: true
  attr :tenant_query, :map, required: true
  attr :word, :map, required: true
  attr :early, :boolean, required: true, doc: "the building has not started: no test is late"

  defp scenario_row(assigns) do
    entry = assigns.entry

    assigns =
      assign(assigns,
        key: key(entry),
        changed: entry.kind != :unchanged,
        was: was_text(entry),
        rows: understood(entry)
      )

    ~H"""
    <div
      id={"request-scenario-#{@key}"}
      data-kind={@entry.kind}
      data-proof={@entry.proof}
      class="px-2"
    >
      <div class="flex items-start gap-2">
        <button
          type="button"
          id={"request-scenario-toggle-#{@key}"}
          class="flex min-w-0 grow items-start gap-2.5 rounded px-2 py-2 text-left cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700/40"
          phx-click="toggle_scenario_change"
          phx-value-key={@key}
          aria-expanded={to_string(@open)}
          aria-controls={"request-scenario-detail-#{@key}"}
        >
          <span class="w-20 shrink-0">
            <% {colour, word} = if @changed, do: kind_pill(@entry.kind), else: {nil, nil} %>
            <.alternera_badge :if={@changed} color={colour} id={"request-scenario-kind-#{@key}"}>
              {word}
            </.alternera_badge>
          </span>
          <.icon
            :if={@entry.standing}
            name={standing_icon(@entry.standing)}
            class={["w-4 h-4 mt-0.5 shrink-0", standing_tone(@entry.standing, @early and @changed)]}
          />
          <span :if={!@entry.proof} class="w-4 shrink-0"></span>
          <span class={[
            "min-w-0 text-sm",
            if(@changed,
              do: "text-gray-900 dark:text-gray-100",
              else: "text-gray-500 dark:text-gray-400"
            )
          ]}>
            <del
              :if={@was}
              class="block text-gray-500 dark:text-gray-400"
              id={"request-scenario-was-#{@key}"}
            >
              <span class="sr-only">Before:</span> {@was}
            </del>
            <del :if={@entry.kind == :removed}>{@entry.text}</del>
            <span :if={@entry.kind != :removed}>{@entry.text}</span>
            <span :if={@entry.standing == :proven} class="sr-only">(proven)</span>
            <span
              :if={@entry.standing not in [nil, :proven]}
              class={[
                "ml-1.5 text-xs font-medium whitespace-nowrap",
                standing_tone(@entry.standing, @early and @changed)
              ]}
              data-state={@entry.standing}
            >
              {standing_note(@entry)}
            </span>
          </span>
        </button>
        <div
          :if={@editable}
          class="flex h-9 shrink-0 items-center gap-1 pr-2"
          id={"request-scenario-actions-#{@key}"}
        >
          <%= if @changed do %>
            <button
              type="button"
              id={"request-scenario-edit-#{@key}"}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              phx-click="open_scenario"
              phx-value-mode="edit"
              phx-value-key={@key}
              aria-label={"Edit the change: #{@entry.text}"}
              title="Edit this change"
            >
              <.icon name="hero-pencil" class="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              id={"request-scenario-drop-#{@key}"}
              class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
              phx-click="drop_scenario"
              phx-value-key={@key}
              data-confirm={drop_question(@entry)}
              aria-label={"#{drop_label(@entry)}: #{@entry.text}"}
              title={drop_label(@entry)}
            >
              <.icon
                name={if @entry.kind == :added, do: "hero-trash", else: "hero-arrow-uturn-left"}
                class="w-3.5 h-3.5"
              />
            </button>
          <% else %>
            <button
              type="button"
              id={"request-scenario-reword-#{@key}"}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              phx-click="open_scenario"
              phx-value-mode="reword"
              phx-value-key={@key}
              aria-label={"Reword the scenario: #{@entry.text}"}
              title="Reword the scenario"
            >
              <.icon name="hero-pencil" class="w-3.5 h-3.5" />
            </button>
            <button
              type="button"
              id={"request-scenario-remove-#{@key}"}
              class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
              phx-click="open_scenario"
              phx-value-mode="remove"
              phx-value-key={@key}
              aria-label={"Remove the scenario: #{@entry.text}"}
              title="Remove the scenario"
            >
              <.icon name="hero-trash" class="w-3.5 h-3.5" />
            </button>
          <% end %>
        </div>
      </div>

      <%!-- Under the sentence, opened or not: what stands in for a test
           that is missing, and what a build will do with the change. --%>
      <p
        :if={@entry.note && @entry.standing != :proven && !@open}
        class="mb-2 ml-9 sm:ml-[8.25rem] border-l-2 border-gray-300 dark:border-gray-600 pl-3 text-sm text-gray-700 dark:text-gray-200"
        id={"request-scenario-note-#{@key}"}
      >
        {@entry.note}
      </p>
      <p
        :if={@changed and @entry.stale?}
        class="alternera-page-note mb-2 ml-9 sm:ml-[8.25rem]"
        id={"request-scenario-stale-#{@key}"}
      >
        {stale_words(@entry)}
      </p>
      <p
        :if={@entry.landed_build}
        class="alternera-page-note mb-2 ml-9 sm:ml-[8.25rem]"
        id={"request-scenario-landed-#{@key}"}
      >
        In the spec since build {@entry.landed_build}
      </p>

      <div
        :if={@open}
        id={"request-scenario-detail-#{@key}"}
        class="ml-7 sm:ml-[7.5rem] mt-1 mb-2 space-y-4 rounded border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-900/40"
      >
        <p
          :if={@entry.proof && !@entry[:seen]}
          class="alternera-page-note"
          id={"request-scenario-proof-#{@key}"}
        >
          {proof_words(@entry.proof, @entry.tests)}
        </p>
        <div :if={@rows != []} id={"request-scenario-understood-#{@key}"}>
          <.alternera_detail_list layout="inline" label_width="w-14">
            <:item :for={{label, text} <- @rows} label={label}>{text}</:item>
          </.alternera_detail_list>
        </div>
        <.callout :if={@entry.question} kind={:warning} id={"request-scenario-question-#{@key}"}>
          <:title>Open question</:title>
          {@entry.question}
        </.callout>
        <p
          :if={@entry.why}
          class="border-l-2 border-gray-300 pl-3 text-sm text-gray-900 dark:border-gray-600 dark:text-gray-100"
          id={"request-scenario-why-#{@key}"}
        >
          <b>Why.</b> {@entry.why}
        </p>
        <p
          :if={@entry.note}
          class="border-l-2 border-orange-500 pl-3 text-sm text-gray-900 dark:text-gray-100"
          id={"request-scenario-note-open-#{@key}"}
        >
          <b>What else shows it.</b> {@entry.note}
        </p>
        <div :if={@entry.kind != :removed}>
          <h4 class="alternera-page-group">Tests that prove it</h4>
          <p :if={@entry.tests == []} class="alternera-page-note">No test is named yet.</p>
          <table
            :if={@entry.tests != []}
            class="alternera-table alternera-table-compact alternera-table-plain text-sm"
            id={"request-scenario-tests-#{@key}"}
          >
            <thead>
              <tr>
                <th>Test</th>
                <th>Pipeline</th>
                <th>Latest outcome</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={test <- @entry.tests} id={"request-scenario-test-#{@key}-#{test.id}"}>
                <td>
                  <.link
                    :if={test.name}
                    class="text-blue-600 dark:text-blue-400 hover:underline"
                    navigate={test_href(@tenant_query, test, @request_id)}
                  >
                    {test.name}
                  </.link>
                  <span :if={is_nil(test.name)}>A test that is gone</span>
                  <.test_does :if={test[:does]} does={test.does} masked={@word.masked} />
                </td>
                <td>{test.pipeline || "A pipeline that is gone"}</td>
                <td>
                  <% {words, color} =
                    if test[:before_change?], do: {before_change(), "gray"}, else: outcome(test) %>
                  <.alternera_badge color={color}>{words}</.alternera_badge>
                  <.cannot_run
                    :if={test.name}
                    test={test}
                    href={test_href(@tenant_query, test, @request_id)}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <.word :if={@entry[:seen]} entry={@entry} key={@key} word={@word} />
        <p
          :if={@entry.kind == :removed and is_nil(@entry.why)}
          class="alternera-page-note"
          id={"request-scenario-no-why-#{@key}"}
        >
          Nothing says yet why it is removed.
        </p>
      </div>
    </div>
    """
  end

  # A new scenario is deleted; one of the spec's goes back to how it was.
  defp drop_label(%{kind: :added}), do: "Delete"
  defp drop_label(_entry), do: "Undo this change"

  defp drop_question(%{kind: :added, text: text}),
    do: "Delete \"#{text}\"? The scenario is deleted from the request."

  defp drop_question(%{kind: :removed, text: text}),
    do: "Undo this change? \"#{text}\" is not removed: it stays as it is worded in the spec."

  defp drop_question(%{was: %{"text" => was}}),
    do: "Undo this change? The scenario goes back to its wording in the spec: \"#{was}\"."

  defp drop_question(%{text: text}),
    do: "Undo this change? \"#{text}\" goes back to its wording in the spec."

  # ── the dialog of one scenario ─────────────────────────────────────

  @doc "The dialog that adds a scenario, changes one of the request's, or rewords or removes one of the spec's."
  attr :modal, :map, default: nil, doc: "`open/3`'s, nil while closed"
  attr :form, :any, default: nil
  attr :error, :string, default: nil
  attr :view, :map, default: nil
  attr :prover, :boolean, required: true
  attr :choices, :list, default: []
  attr :picked, :list, default: []

  def scenario_modal(assigns) do
    modal = assigns.modal
    spec = assigns.view && assigns.view.spec

    features =
      if assigns.view,
        do: for(%{name: name} <- assigns.view.features, name != nil, do: name),
        else: []

    known = (modal && modal.known) || %{}

    chosen =
      for id <- assigns.picked do
        Enum.find(assigns.choices, &(&1.id == id)) || Map.get(known, id) ||
          %{id: id, name: nil, pipeline: nil}
      end

    assigns =
      assign(assigns,
        spec: spec,
        features: features,
        why_only: modal != nil and modal.kind == "removed",
        chosen: chosen,
        offered: Enum.reject(assigns.choices, &(&1.id in assigns.picked)),
        new_feature: @new_feature
      )

    ~H"""
    <.alternera_modal
      :if={@modal}
      id="request-scenario-modal"
      title={modal_title(@modal)}
      on_cancel="close_scenario"
      size="xl"
    >
      <:body>
        <.form
          for={@form}
          id="request-scenario-form"
          phx-change="scenario_form_change"
          phx-submit="save_scenario"
        >
          <.callout :if={@error} id="request-scenario-error" kind={:error} class="mb-4">
            {@error}
          </.callout>

          <%= if @why_only do %>
            <blockquote class="alternera-check-line" id="request-scenario-quote">
              {@modal.text}
            </blockquote>
            <p class="alternera-page-note mb-4" id="request-scenario-remove-hint">
              The scenario leaves the spec when the request is built; until then the spec keeps it.
            </p>
            <.input
              field={@form[:why]}
              type="textarea"
              rows="2"
              label="Why it is removed"
              placeholder="The ERP no longer takes quotations without a customer"
              phx-debounce="300"
              data-modal-autofocus
            />
          <% else %>
            <.input
              field={@form[:text]}
              type="textarea"
              rows="2"
              label="What happens, in one plain sentence"
              placeholder="A quotation without rows is refused"
              phx-debounce="300"
              data-modal-autofocus
            />
            <p class="alternera-page-note mt-1 mb-4" id="request-scenario-hint">
              A scenario is one thing that happens. The sentence and its feature are all it needs; everything below is optional detail, shown when the scenario is opened.
            </p>

            <%= if @spec do %>
              <.input
                field={@form[:feature]}
                type="select"
                label="Feature"
                prompt="Choose a feature"
                options={Enum.map(@features, &{&1, &1}) ++ [{"New feature…", @new_feature}]}
              />
              <div :if={@form[:feature].value == @new_feature} class="mt-3">
                <.input
                  field={@form[:new_feature]}
                  label="The new feature's name"
                  placeholder="When a line or charge fails"
                  phx-debounce="300"
                />
                <p class="alternera-page-note mt-1">
                  It is added to {@spec.name} when the request is built.
                </p>
              </div>
            <% else %>
              <.input
                field={@form[:feature]}
                label="Feature"
                placeholder="Create a quotation"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1">
                What groups it with other scenarios. Leave it empty when nothing does.
              </p>
            <% end %>

            <div class="mt-4">
              <.input
                field={@form[:given]}
                type="textarea"
                rows="2"
                label="Given"
                placeholder="The customer has a quotation with no rows"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1 mb-4">
                What is true before it happens, one thing on each line.
              </p>
              <.input
                field={@form[:when]}
                label="When"
                placeholder="The quotation is sent"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1 mb-4">What happens, in one line.</p>
              <.input
                field={@form[:then]}
                type="textarea"
                rows="2"
                label="Then"
                placeholder="The answer is 400 and nothing is sent on"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1 mb-4">
                What must be true afterwards, one thing on each line.
              </p>
              <.input
                field={@form[:question]}
                type="textarea"
                rows="2"
                label="Open question"
                placeholder="Which currency does a quotation without one get?"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1 mb-4">
                What must be answered before this can be built. A scenario with a question is not proven, whatever its tests say.
              </p>
              <.input
                field={@form[:why]}
                type="textarea"
                rows="2"
                label="Why"
                placeholder="A second create could make the same line twice in the ERP"
                phx-debounce="300"
              />
              <p class="alternera-page-note mt-1">
                Why the request changes this. The spec's History keeps it.
              </p>
            </div>

            <%!-- What proves it: the builder's. --%>
            <div :if={@prover} class="mt-6 space-y-5" id="request-scenario-proof">
              <input type="hidden" name="f[test_ids][]" value="" />
              <%!-- min-w-0: a fieldset is min-content wide, so a long chip
                   would push the modal wider. --%>
              <fieldset id="request-scenario-tests" class="min-w-0">
                <legend class="alternera-check-label">Tests that prove it</legend>
                <p class="alternera-page-note mb-2">
                  Tests of the pipelines linked to this request. The scenario is proven when every test named passes; building links them to it in the spec.
                </p>
                <p
                  :if={@choices == [] and @chosen == []}
                  class="alternera-page-note"
                  id="request-scenario-no-tests"
                >
                  No pipeline linked to this request has tests yet.
                </p>
                <div class="flex flex-wrap gap-1" id="request-scenario-chosen">
                  <label
                    :for={test <- @chosen}
                    id={"request-scenario-chip-#{test.id}"}
                    class="alternera-pill alternera-pill-gray inline-flex max-w-full items-center gap-1 cursor-pointer"
                    title={test.pipeline}
                  >
                    <input
                      type="checkbox"
                      name="f[test_ids][]"
                      value={test.id}
                      checked
                      class="sr-only"
                      aria-label={"Remove " <> (test.name || "a test that is gone")}
                    />
                    <span class="truncate">{test.name || "A test that is gone"}</span>
                    <.icon name="hero-x-mark-mini" class="h-3 w-3 shrink-0" />
                  </label>
                </div>
                <div
                  :if={@offered != []}
                  id="request-scenario-picker"
                  phx-hook="AccessPicker"
                  data-show-all="8"
                  data-noun="test"
                  data-name="f[test_ids][]"
                  class="mt-2"
                >
                  <div id="request-scenario-search-box" phx-update="ignore">
                    <input
                      type="search"
                      id="request-scenario-search"
                      data-picker-search
                      autocomplete="off"
                      placeholder="Find a test by its name or pipeline…"
                      aria-label="Find a test"
                      aria-describedby="request-scenario-status"
                      class="alternera-input-sm w-full"
                    />
                  </div>
                  <div
                    role="group"
                    aria-label="Tests to add"
                    class="mt-1 max-h-52 space-y-0.5 overflow-y-auto"
                  >
                    <label
                      :for={test <- @offered}
                      id={"request-scenario-option-#{test.id}"}
                      data-picker-option
                      data-search={String.downcase("#{test.name} #{test.pipeline}")}
                      data-value={test.id}
                      class={["alternera-check-option", length(@offered) > 8 && "hidden"]}
                    >
                      <input
                        type="checkbox"
                        name="f[test_ids][]"
                        value={test.id}
                        class="alternera-check"
                      />
                      <span class="min-w-0">
                        <span class="block">{test.name}</span>
                        <span class="alternera-check-option-hint">
                          {test.pipeline} · {Builder.test_outcome(test.outcome)}
                        </span>
                      </span>
                    </label>
                  </div>
                  <p
                    id="request-scenario-status"
                    data-picker-status
                    aria-live="polite"
                    class="alternera-page-note mt-1"
                  >
                    {if length(@offered) > 8,
                      do: "Type to find one of #{length(@offered)} tests.",
                      else: ""}
                  </p>
                </div>
              </fieldset>
              <div>
                <.input
                  field={@form[:note]}
                  type="textarea"
                  rows="2"
                  label="What else shows it, or why no test can"
                  placeholder="Seen only on live traffic so far: a try that times out has not been recorded"
                  phx-debounce="300"
                />
                <p class="alternera-page-note mt-1">
                  Shown under the scenario while it is not proven.
                </p>
              </div>
            </div>
          <% end %>
        </.form>
      </:body>
      <:actions>
        <.alternera_button id="request-scenario-cancel" variant="secondary" phx-click="close_scenario">
          Cancel
        </.alternera_button>
        <.alternera_button
          id="request-scenario-save"
          type="submit"
          variant={if @modal.mode == "remove", do: "danger", else: "primary"}
          form="request-scenario-form"
        >
          {save_words(@modal)}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  defp modal_title(%{mode: "add"}), do: "Add a scenario"
  defp modal_title(%{mode: "reword"}), do: "Reword the scenario"
  defp modal_title(%{mode: "remove"}), do: "Remove the scenario"
  defp modal_title(%{mode: "edit", kind: "removed"}), do: "Why the scenario is removed"
  defp modal_title(%{mode: "edit"}), do: "Edit the change"

  defp save_words(%{mode: "add"}), do: "Add"
  defp save_words(%{mode: "remove"}), do: "Remove it with this request"
  defp save_words(_modal), do: "Save"

  # ── the rail ───────────────────────────────────────────────────────

  @doc "Whether the request's building has not started: its tests are written while it is built."
  @spec early?(map()) :: boolean()
  def early?(request), do: request.status in [:draft, :submitted, :approved]

  @doc "The rail's Proof of this change card: how many of the changed scenarios are proven, and why the rest are not."
  attr :totals, :map, required: true
  attr :early, :boolean, default: false, doc: "`early?/1`: only what is proven is said"

  def proof_card(%{early: true, totals: %{proven: 0}} = assigns), do: ~H""

  def proof_card(assigns) do
    total = provable(assigns.totals)
    not_proven = total - assigns.totals.proven

    assigns =
      assign(assigns,
        total: total,
        not_proven: not_proven,
        # Agreed on and waiting for the change: nothing is wrong.
        expected: not_proven == Map.get(assigns.totals.standings, :before_change, 0)
      )

    ~H"""
    <.rail_card :if={@total > 0} title="Proof of this change" id="request-proof">
      <p class="text-base font-semibold text-gray-900 dark:text-white" id="request-proof-counts">
        {@totals.proven} of {@total} proven
      </p>
      <%!-- Sky for proven, orange for the rest; the numbers beside it say
           the same in words. --%>
      <div
        class="mt-2 flex h-1.5 gap-0.5 overflow-hidden rounded-full"
        aria-hidden="true"
        id="request-proof-bar"
      >
        <span :if={@totals.proven > 0} class="bg-sky-500" style={"flex: #{@totals.proven} 1 0%"}></span>
        <span
          :if={@not_proven > 0}
          class={if @early or @expected, do: "bg-gray-300 dark:bg-gray-600", else: "bg-orange-500"}
          style={"flex: #{@not_proven} 1 0%"}
        ></span>
      </div>
      <div :if={@not_proven > 0 and not @early} class="mt-3">
        <p
          class={[
            "text-sm font-medium",
            standing_tone(if(@expected, do: :before_change, else: :failing))
          ]}
          id="request-not-proven"
        >
          {@not_proven} not proven
        </p>
        <ul class="mt-1 space-y-1 text-sm" id="request-proof-reasons">
          <%= for state <- not_proven(), Map.get(@totals.standings, state, 0) > 0 do %>
            <li class="flex items-center gap-2" data-reason={state}>
              <.icon name={standing_icon(state)} class={["w-4 h-4 shrink-0", standing_tone(state)]} />
              <span>{standing_note(%{standing: state})}</span>
              <span class="ml-auto tabular-nums">{Map.get(@totals.standings, state, 0)}</span>
            </li>
          <% end %>
        </ul>
      </div>
      <p :if={@totals.removed > 0} class="alternera-page-note mt-3" id="request-proof-removed">
        {plural(@totals.removed, "scenario")} removed: nothing proves a removal.
      </p>
    </.rail_card>
    """
  end

  @doc """
  The build step, inside the Next step card of a request in progress, for
  its builder: how far the changed scenarios are proven, the button that
  opens the build dialog, the assistant asked for the missing tests, and
  what a build writes. Under the rule on tests `TestWord.card/1` says how far
  it is, and this is only the button, once everything is proven.
  """
  attr :request, :map, required: true
  attr :view, :map, default: nil
  attr :spec, :map, default: nil, doc: "the spec the request names, `%{id, name}`"
  attr :can_build, :boolean, required: true
  attr :main, :boolean, default: true, doc: "whether the reader is the one who builds it"

  def build_step(assigns) do
    totals = assigns.view && assigns.view.totals
    unplaced = if totals && assigns.spec, do: totals.unplaced, else: 0
    missing = unproven(assigns.view)
    rule = TestAgreements.applies?(assigns.request)

    assigns =
      assign(assigns,
        rule: rule,
        totals: totals,
        unplaced: unplaced,
        missing: missing,
        next: assigns.request.build_number + 1,
        ready:
          not rule or
            (unplaced == 0 and assigns.can_build and not pending_unproven?(assigns.view)),
        blocked: blocked(unplaced, assigns.can_build)
      )

    ~H"""
    <div :if={@ready} class="mt-2" id="request-build">
      <p
        :if={not @rule}
        class="text-sm text-gray-700 dark:text-gray-200"
        id="request-build-headline"
      >
        {headline(@totals)}
      </p>
      <p
        :if={not @rule && unproven_words(@totals)}
        class="mt-1 text-sm text-gray-700 dark:text-gray-200"
        id="request-build-unproven"
      >
        {unproven_words(@totals)} Mark it as built with them named as not proven, or have the tests written first.
      </p>
      <button
        type="button"
        id="request-build-open"
        class={[
          "alternera-btn alternera-btn-sm",
          not @rule && "mt-3",
          if(@main, do: "alternera-btn-primary", else: "alternera-btn-secondary")
        ]}
        phx-click="open_build"
        disabled={@blocked != nil}
      >
        Mark version {@next} as built
      </button>
      <p :if={@blocked} class="alternera-needed mt-2 text-sm" id="request-build-blocked">
        {@blocked}
      </p>
      <AskAssistant.button
        :if={not @rule and @missing != []}
        id="request-ask-tests"
        label={ask_label(@missing)}
        variant="secondary"
        size="small"
        class="mt-2 w-full justify-center"
        text={Builder.tests_prompt(@request, @missing)}
      />
      <p class="alternera-page-note mt-3" id="request-build-writes">
        {writes_words(@request, @spec)}
      </p>
    </div>
    """
  end

  # Why the button is off, without the rule on tests.
  defp blocked(1, _can_build),
    do: "1 scenario is not placed under a feature yet. Place it under Features first."

  defp blocked(unplaced, _can_build) when unplaced > 1,
    do:
      "#{unplaced} scenarios are not placed under a feature yet. Place them under Features first."

  defp blocked(_none, false), do: "A tenant admin or a developer marks the request as built."
  defp blocked(_none, _can_build), do: nil

  @doc "The button that asks the assistant for the tests of `missing` scenarios."
  @spec ask_label([String.t()]) :: String.t()
  def ask_label([_one]), do: "Ask for the test first"
  def ask_label(missing), do: "Ask for the #{length(missing)} tests first"

  @doc """
  The dialog of Mark version N as built: what will be written into the spec and
  the message to the requester, sent as the request is marked built.
  """
  attr :show, :boolean, required: true
  attr :request, :map, required: true
  attr :view, :map, default: nil
  attr :spec, :map, default: nil, doc: "the spec the request names, `%{id, name}`"
  attr :error, :string, default: nil

  def build_modal(assigns) do
    totals = assigns.view && assigns.view.totals

    assigns =
      assign(assigns,
        totals: totals,
        next: assigns.request.build_number + 1,
        who: person_name(assigns.request.requester, "the requester")
      )

    ~H"""
    <.alternera_modal
      :if={@show}
      id="request-build-modal"
      title={"Mark version #{@next} as built"}
      on_cancel="close_build"
      size="lg"
    >
      <:body>
        <.callout :if={@error} kind={:error} id="request-build-error" class="mb-4">
          {@error}
        </.callout>
        <div
          class="mb-4 space-y-1 text-sm text-gray-900 dark:text-gray-100"
          id="request-build-summary"
        >
          <p>{writes_words(@request, @spec)}</p>
          <p :if={@totals && provable(@totals) > 0} id="request-build-proof">
            {headline(@totals)}. {unproven_words(@totals)}
          </p>
          <p class="alternera-page-note">
            The request is marked as built, as version {@next}, and the message is sent on the request.
            <.help_link topic={:request_build} />
          </p>
        </div>
        <form id="handover-form" phx-submit="handover" phx-change="handover_draft">
          <div class="mb-2 flex flex-wrap items-center gap-2">
            <b class="text-sm">The message to {@who}</b>
            <span class="grow"></span>
            <AskAssistant.button
              id="handover-draft"
              label="Draft it with the assistant"
              variant="secondary"
              size="small"
              text={Builder.handover_prompt(@request)}
            />
          </div>
          <%!-- The same editor as the request's written answers; the
               assistant's draft lands here too. --%>
          <.prose_field
            id="handover-message"
            name="message"
            value={@request.handover_draft}
            label="The message to the requester"
            empty="Say what now runs, how it answers what was asked, and what they should know."
          />
        </form>
      </:body>
      <:actions>
        <.alternera_button id="request-build-cancel" variant="secondary" phx-click="close_build">
          Cancel
        </.alternera_button>
        <.alternera_button id="handover-send" type="submit" variant="primary" form="handover-form">
          Mark as built and send
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  defp test_href(tenant_query, test, request_id) do
    SystemsComponents.href(
      tenant_query,
      FlowComponents.flow_path(test.pipeline_id, nil,
        test: test.id,
        request_draft: test[:request_draft_id] && request_id
      )
    )
  end

  defp href(tenant_query, base, params), do: SystemsComponents.href(tenant_query, base, params)
end
