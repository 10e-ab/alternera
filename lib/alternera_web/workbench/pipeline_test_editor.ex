defmodule AlterneraWeb.Workbench.PipelineTestEditor do
  @moduledoc """
  One pipeline test's fields as a LiveComponent: the heading, the tabs
  (`PipelineTestEditorView`), the Last run panel, and what they do to the
  draft (`Testing.PipelineTestDraft`): Run, Take result as expectations,
  Discard and Save. Two hosts draw it: the Workbench's tab
  (`PipelineTestEditorItem`) and the flow's details column (`FlowTestSidebar`).

  ## The host

  The host holds the state (`PipelineTestEditorItem.load/2`) and passes it
  as `state`. The component keeps the draft and tells its host each change
  through `notify`, a function of one argument, so that a host drawing it
  again finds it as it was:

    * `{:pte_put, changes}`: fields of the state changed;
    * `{:pte_saved, test}`: the test was saved
      (`PipelineTestEditorItem.saved/2` is the host's new state).

  A change the host makes itself (a save) bumps `rev`, and the component
  takes the state whole when `rev` or `key` moved; otherwise it takes only
  `owner_draft`, which the host settles.

  `dom_prefix` starts every id inside: the same test may be open in two
  places at once.

  ## Sections

  Without `section` it draws the whole test, the Workbench's tab. With one
  (`FlowTestEditing.section/1`) it draws in the flow's details column what
  the node picked has of the test: `:request`, `:response` (the whole-test
  expectations), `:step` (`PipelineTestEditorStep`), `:note`, or `:test`,
  the test itself (name, labels, Enabled, Store seed, Ignore and the Last
  run), or `:text`, the whole test as YAML (`Testing.PipelineTestText`).
  With `parallel`, the steps (`FlowTestEditing.step_rows/1`), it draws the whole
  test in columns instead: the test, the request and answers, and the
  expectations over the list of steps, where the `:step` section picked opens.
  Every event then still goes by `section`, as on the diagram.
  `flow_target` is where its way back to `:test` is sent. `view?`
  says the test is only being looked at: the same sections, read-only, with
  the `summary` slot for the Last run. `latest_run` is the run whose results
  the assertions show.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.YamlTextEditor, only: [yaml_text_editor: 1]

  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Testing.Assertions.IgnoreFields
  alias Alternera.Testing.AssertionSuggestions, as: Suggestions
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestText
  alias AlterneraWeb.Components.AssertionBuilder.Tree
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench.PipelineTestEditorForm, as: Form
  alias AlterneraWeb.Workbench.PipelineTestEditorItem
  alias AlterneraWeb.Workbench.PipelineTestEditorStep, as: Step
  alias AlterneraWeb.Workbench.PipelineTestEditorView, as: View

  @log "Workbench.PipelineTestEditor"

  @tabs ~w(request answers seed expectations ignore)

  @assertion_fields ~w(operator value field header_name target path)

  @impl Phoenix.LiveComponent
  def update(%{state: state} = assigns, socket) do
    socket =
      if socket.assigns[:key] == assigns.key and socket.assigns[:rev] == state.rev do
        # The state is what this component reported, but for what the host
        # settles beside it.
        assign(socket, :owner_draft, state.owner_draft)
      else
        socket
        |> assign(Map.take(state, [:test, :owner, :new_id, :draft, :loaded, :read_only]))
        |> assign(:request_draft, Map.get(state, :request_draft))
        |> assign(Map.take(state, [:masked, :active_tab, :last_run, :owner_draft, :error, :rev]))
        |> assign(:changed_elsewhere, Map.get(state, :changed_elsewhere, false))
        |> assign_new(:running, fn -> false end)
        |> assign_new(:opened, fn -> [] end)
        |> assign_new(:text_unreadable, fn -> false end)
        |> assign(:new_label, nil)
      end

    {:ok,
     socket
     |> assign(Map.take(assigns, [:key, :tenant_id, :current_user, :dom_prefix, :notify]))
     |> assign(:root_id, assigns.root_id)
     |> assign(:section, assigns[:section])
     |> assign(:parallel, assigns[:parallel])
     |> assign(:view?, assigns[:view?] == true)
     |> assign(:latest_run, assigns[:latest_run])
     |> assign(:flow_exchange, assigns[:flow_exchange])
     |> assign(:summary, assigns[:summary] || [])
     |> assign(:flow_target, assigns[:flow_target])
     |> assign(:fixable?, assigns[:fixable?] == true)
     |> sync_text()}
  end

  @impl Phoenix.LiveComponent
  def render(%{section: %{kind: :text}} = assigns) do
    assigns = assign(assigns, :text, PipelineTestText.render(assigns.draft))

    ~H"""
    <section id={@root_id} class="min-w-0 space-y-2 p-3" aria-label="Test as text">
      <.yaml_text_editor
        id={@dom_prefix <> "pipeline-test-text"}
        events="pipeline_test_text"
        language="test_yaml"
        text={@text}
        label="Test as YAML"
        read_only={@read_only}
        unreadable={@text_unreadable}
        target={@myself}
      >
        <:note>
          <%= if @read_only do %>
            The test as YAML, not the pipeline. Edit it to change it.
          <% else %>
            The test as YAML, not the pipeline. Changes go into the test's draft as you type;
            comments are not kept.
          <% end %>
        </:note>
      </.yaml_text_editor>
    </section>
    """
  end

  def render(%{parallel: rows} = assigns) when is_list(rows) do
    owner = if assigns.owner_draft, do: assigns.owner_draft.pipeline, else: assigns.owner

    assigns =
      assigns
      |> section_assigns()
      |> assign(:steps, PipelineTestDraft.request_steps(owner))

    ~H"""
    <section
      id={@root_id}
      class="grid min-w-0 items-start gap-4 p-3 [grid-template-columns:repeat(auto-fit,minmax(20rem,1fr))]"
      aria-label="Test in columns"
      data-test-view={@view? && "true"}
    >
      <div id={@dom_prefix <> "pte-column-test"} class="alternera-card min-w-0 p-3">
        {test_panel(assigns)}
      </div>
      <div id={@dom_prefix <> "pte-column-request"} class="alternera-card min-w-0 space-y-4 p-3">
        <section>
          <h4 class="alternera-flow-details-heading">Request</h4>
          <View.request_tab
            draft={@draft}
            read_only={@read_only}
            target={@myself}
            dom_prefix={@dom_prefix}
          />
        </section>
        <section>
          <h4 class="alternera-flow-details-heading">Answers</h4>
          <View.answers_tab
            draft={@draft}
            steps={@steps}
            read_only={@read_only}
            target={@myself}
            dom_prefix={@dom_prefix}
          />
        </section>
      </div>
      <div id={@dom_prefix <> "pte-column-expectations"} class="alternera-card min-w-0 space-y-4 p-3">
        <section>
          <h4 class="alternera-flow-details-heading">All expectations</h4>
          <View.suggestions
            :if={not @read_only and @section.kind != :step}
            suggested={@suggested}
            target={@myself}
            dom_prefix={@dom_prefix}
          />
          <View.expectations_tab
            draft={@draft}
            read_only={@read_only}
            results={@results}
            completions={@completions}
            target={@myself}
            dom_prefix={@dom_prefix}
            compact
            opened={@opened}
          />
        </section>
        <section id={@dom_prefix <> "pte-steps"}>
          <h4 class="alternera-flow-details-heading">Steps</h4>
          <ul class="divide-y divide-gray-200 dark:divide-gray-700">
            <li :for={{row, index} <- Enum.with_index(@parallel)} class="py-1.5">
              <button
                type="button"
                id={@dom_prefix <> "pte-step-row-#{index}"}
                phx-click={if row.open?, do: "close_node", else: "select_node"}
                phx-value-path={row.path}
                phx-target={@flow_target}
                aria-expanded={to_string(row.open?)}
                class="flex w-full items-center gap-1.5 text-left text-sm"
              >
                <.disclosure_chevron open={row.open?} size={:sm} spin={false} />
                <span class="min-w-0 flex-1 truncate font-medium">{row.title}</span>
                <span
                  :for={fact <- row.facts}
                  class={["alternera-pill shrink-0", fact_pill(fact.tone)]}
                >
                  {fact.text}
                </span>
              </button>
              <div :if={row.open? and @section.kind == :step} class="mt-2">
                <Step.step
                  section={@section}
                  draft={@draft}
                  results={@results}
                  fields={recorded(@section, @latest_run, @masked)}
                  known={@known}
                  completions={@completions}
                  suggested={@suggested}
                  read_only={@read_only}
                  target={@myself}
                  dom_prefix={@dom_prefix}
                  mock={false}
                />
              </div>
            </li>
          </ul>
          <p
            :if={@parallel == []}
            id={@dom_prefix <> "pte-steps-empty"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            This pipeline has no steps a test can name.
          </p>
        </section>
      </div>
    </section>
    """
  end

  def render(%{section: %{}} = assigns) do
    assigns = section_assigns(assigns)

    ~H"""
    <aside
      id={@root_id}
      class="alternera-flow-details overflow-auto"
      aria-label="Test"
      data-test-view={@view? && "true"}
      data-place={
        match?(%{kind: :step, step_id: id} when is_binary(id), @section) && "step:#{@section.step_id}"
      }
    >
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h3 id={@dom_prefix <> "pte-section-title"} class="truncate text-sm font-semibold">
            {section_title(@section)}
          </h3>
          <p class="text-xs text-gray-600 dark:text-gray-300">{section_note(@section, @view?)}</p>
        </div>
        <button
          :if={@section.kind != :test}
          type="button"
          id={@dom_prefix <> "pte-section-close"}
          phx-click="close_node"
          phx-target={@flow_target}
          aria-label="Back to the test"
          title="Back to the test"
          class="alternera-icon-btn"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="px-4 py-3">
        <%= case @section.kind do %>
          <% :request -> %>
            <View.request_tab
              draft={@draft}
              read_only={@read_only}
              target={@myself}
              dom_prefix={@dom_prefix}
            />
          <% :response -> %>
            <View.suggestions
              :if={not @read_only}
              suggested={@suggested}
              target={@myself}
              dom_prefix={@dom_prefix}
            />
            <View.expectations_tab
              draft={@draft}
              read_only={@read_only}
              results={@results}
              completions={@completions}
              target={@myself}
              dom_prefix={@dom_prefix}
              compact
              opened={@opened}
            />
          <% :step -> %>
            <Step.step
              section={@section}
              draft={@draft}
              results={@results}
              fields={recorded(@section, @latest_run, @masked)}
              known={@known}
              completions={@completions}
              suggested={@suggested}
              read_only={@read_only}
              target={@myself}
              dom_prefix={@dom_prefix}
            />
          <% :note -> %>
          <% :test -> %>
            {test_panel(assigns)}
        <% end %>
      </div>
    </aside>
    """
  end

  def render(assigns) do
    draft = assigns.draft
    owner_pipeline = if assigns.owner_draft, do: assigns.owner_draft.pipeline, else: assigns.owner

    assigns =
      assigns
      |> assign(:dirty, not assigns.read_only and draft != assigns.loaded)
      |> assign(:can_take, can_take?(assigns.last_run))
      |> assign(:steps, PipelineTestDraft.request_steps(owner_pipeline))
      |> assign(:redacted, redacted_headers(assigns.test))

    ~H"""
    <div id={@root_id}>
      <View.heading
        draft={@draft}
        owner={@owner}
        read_only={@read_only}
        dirty={@dirty}
        running={@running}
        can_take={@can_take}
        new_label={@new_label}
        error={@error}
        changed_elsewhere={@changed_elsewhere}
        target={@myself}
        dom_prefix={@dom_prefix}
      />

      <.callout
        :if={@redacted != []}
        id={@dom_prefix <> "pte-redacted"}
        kind={:warning}
        size={:sm}
        class="mt-3"
      >
        <:title>Recorded as [REDACTED]</:title>
        <p>
          A step reads {Enum.join(@redacted, ", ")}, which the recording stored as [REDACTED]. The test runs on that placeholder, not on the value the client sent.
        </p>
      </.callout>

      <.callout
        :if={@read_only}
        id={@dom_prefix <> "pte-read-only"}
        kind={:info}
        size={:sm}
        class="mt-3"
      >
        {if @masked,
          do:
            "You see recorded values masked, so the test is shown read-only, its recorded values masked.",
          else: "You may not change tests, so the test is shown read-only."}
      </.callout>

      <div class="mt-3 grid gap-4 xl:grid-cols-[minmax(0,1fr)_26rem]">
        <div class="min-w-0">
          <.alternera_tabs
            id={@dom_prefix <> "pte-tabs"}
            active={@active_tab}
            on_change="set_tab"
            target={@myself}
            size="sm"
            nav_label="Pipeline test"
            class="mb-3"
          >
            <:tab id="request" label="Request" />
            <:tab id="answers" label={counted("Answers", length(@draft["stubs"] || []))} />
            <:tab id="seed" label={counted("Store seed", length(@draft["store_seed"] || []))} />
            <:tab
              id="expectations"
              label={
                counted("Expectations", PipelineTestDraft.assertion_count(@draft["expectations"]))
              }
            />
            <:tab
              id="ignore"
              label={
                counted(
                  "Ignore",
                  length(@draft["ignored_headers"] || []) + length(@draft["ignored_paths"] || [])
                )
              }
            />
          </.alternera_tabs>
          <%= case @active_tab do %>
            <% "answers" -> %>
              <View.answers_tab
                draft={@draft}
                steps={@steps}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "seed" -> %>
              <View.seed_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "expectations" -> %>
              <View.expectations_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% "ignore" -> %>
              <View.ignore_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
            <% _request -> %>
              <View.request_tab
                draft={@draft}
                read_only={@read_only}
                target={@myself}
                dom_prefix={@dom_prefix}
              />
          <% end %>
        </div>
        <View.last_run
          last_run={@last_run}
          running={@running}
          owner_draft={@owner_draft}
          draft={@draft}
          read_only={@read_only}
          masked={@masked}
          tenant_id={@owner && @owner.tenant_id}
          target={@myself}
          dom_prefix={@dom_prefix}
        />
      </div>
    </div>
    """
  end

  # What the sections and the columns draw from the run and the draft.
  defp section_assigns(assigns) do
    assigns =
      assigns
      |> assign(
        :results,
        Compare.results(assigns.latest_run && assigns.latest_run[:assertion_results])
      )
      |> assign(:test_tab, assigns[:test_tab] || "seed")

    known = suggest_data(assigns)

    assign(assigns,
      known: known,
      results: with_mismatches(assigns.results, assigns, known),
      completions: Suggestions.completions(known),
      suggested: offered(assigns, known)
    )
  end

  # The test itself: its name, labels, Enabled, Store seed, Ignore, Last run.
  defp test_panel(assigns) do
    ~H"""
    <div class="[&>div]:static [&>div]:m-0 [&>div]:p-0 [&>div]:border-0">
      <View.heading
        draft={@draft}
        owner={@owner}
        owner_link={false}
        draft_line={false}
        read_only={@read_only}
        dirty={false}
        running={@running}
        can_take={false}
        new_label={@new_label}
        target={@myself}
        dom_prefix={@dom_prefix}
      />
    </div>
    <.alternera_tabs
      id={@dom_prefix <> "pte-tabs"}
      active={@test_tab}
      on_change="set_test_tab"
      target={@myself}
      size="sm"
      nav_label="Test"
      class="my-3"
    >
      <:tab id="seed" label={counted("Store seed", length(@draft["store_seed"] || []))} />
      <:tab
        id="ignore"
        label={
          counted(
            "Ignore",
            length(@draft["ignored_headers"] || []) + length(@draft["ignored_paths"] || [])
          )
        }
      />
    </.alternera_tabs>
    <View.seed_tab
      :if={@test_tab == "seed"}
      draft={@draft}
      read_only={@read_only}
      target={@myself}
      dom_prefix={@dom_prefix}
    />
    <View.ignore_tab
      :if={@test_tab == "ignore"}
      draft={@draft}
      read_only={@read_only}
      target={@myself}
      dom_prefix={@dom_prefix}
    />
    {render_slot(@summary)}
    <div :if={not @view?} class="mt-3">
      <View.last_run
        last_run={@last_run}
        running={@running}
        owner_draft={@owner_draft}
        draft={@draft}
        read_only={@read_only}
        masked={@masked}
        tenant_id={@owner && @owner.tenant_id}
        target={@myself}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  defp fact_pill(:pass), do: TestsPanel.outcome_pill(:passed)
  defp fact_pill(:fail), do: TestsPanel.outcome_pill(:failed)
  defp fact_pill(:info), do: "alternera-pill-gray"

  defp section_title(%{kind: :request}), do: "Request"
  defp section_title(%{kind: :response}), do: "Response"
  defp section_title(%{kind: :test}), do: "Test"
  defp section_title(%{title: title}), do: title

  defp section_note(%{kind: :request}, _view?), do: "The request this test sends."

  defp section_note(%{kind: :response}, _view?),
    do: "What the client gets back: the test's expectations."

  defp section_note(%{kind: :test}, true),
    do: "Pick a step of the flow to see what the test has of it."

  defp section_note(%{kind: :test}, false),
    do: "Pick a step of the flow to edit what the test has of it."

  defp section_note(%{note: note}, _view?), do: note

  defp counted(label, 0), do: label
  defp counted(label, count), do: "#{label} #{count}"

  defp can_take?(%{result: %{observed: %{}}}), do: true
  defp can_take?(_last_run), do: false

  defp redacted_headers(%PipelineTest{redaction_flags: flags}),
    do: for(%{"name" => name} <- List.wrap(flags), do: name)

  defp redacted_headers(_new), do: []

  # ---- Events ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def handle_event("set_tab", %{"tab" => tab}, socket) when tab in @tabs,
    do: {:noreply, put(socket, :active_tab, tab)}

  def handle_event("set_test_tab", %{"tab" => tab}, socket) when tab in ~w(seed ignore),
    do: {:noreply, assign(socket, :test_tab, tab)}

  def handle_event("noop", _params, socket), do: {:noreply, socket}

  # The hook asks once, as it mounts: the rendered text can be older.
  def handle_event("pipeline_test_text_open", _params, socket) do
    id = text_id(socket)
    text = PipelineTestText.render(socket.assigns.draft)

    {:noreply,
     socket
     |> assign(:shown_text, text)
     |> assign(:text_unreadable, false)
     |> push_event("pipeline_test_text:schema", %{id: id, schema: text_schema()})
     |> push_event("pipeline_test_text:set", %{id: id, text: text})}
  end

  # Read-only: nothing below changes the draft, runs or saves it.
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params, limit: 10)}) on the read-only " <>
        "test #{inspect(socket.assigns.key)}"
    )

    {:noreply, socket}
  end

  def handle_event("pipeline_test_text_change", %{"text" => text}, socket) do
    case PipelineTestText.parse(text) do
      {:ok, fields} ->
        socket = edit(socket, &PipelineTestText.merge(fields, &1))

        {:noreply,
         socket
         |> assign(:shown_text, PipelineTestText.render(socket.assigns.draft))
         |> assign(:text_unreadable, false)
         |> push_diagnostics([])}

      {:error, diagnostics} ->
        {:noreply, socket |> assign(:text_unreadable, true) |> push_diagnostics(diagnostics)}
    end
  end

  def handle_event("heading_change", %{"name" => name}, socket),
    do: {:noreply, edit(socket, &Map.put(&1, "name", name))}

  def handle_event("toggle_enabled", _params, socket),
    do: {:noreply, edit(socket, &Map.put(&1, "enabled", &1["enabled"] not in [true, "true"]))}

  def handle_event("label_new", _params, socket),
    do: {:noreply, assign(socket, :new_label, %{"key" => "", "value" => ""})}

  def handle_event("label_new_change", %{"label" => label}, socket),
    do: {:noreply, assign(socket, :new_label, label)}

  def handle_event("label_cancel", _params, socket),
    do: {:noreply, assign(socket, :new_label, nil)}

  def handle_event("label_add", %{"label" => %{"key" => key} = label}, socket) do
    case String.trim(key) do
      "" ->
        {:noreply, assign(socket, :new_label, label)}

      key ->
        value = String.trim(label["value"] || "")

        socket =
          edit(socket, fn draft ->
            labels = Enum.reject(draft["labels"] || [], &(hd(View.pair(&1)) == key))
            Map.put(draft, "labels", labels ++ [[key, value]])
          end)

        {:noreply, assign(socket, :new_label, nil)}
    end
  end

  def handle_event("label_remove", %{"index" => index}, socket),
    do: {:noreply, edit_list(socket, ["labels"], &Form.delete_at(&1, index))}

  def handle_event("request_change", %{"input" => input}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.put(
         draft,
         "input",
         %{
           "method" => input["method"] || "GET",
           "url" => input["url"] || "",
           "headers" => Form.pairs(input["headers"]),
           "body" => input["body"] || ""
         }
         # A call test's (`PipelineTestDraft.call?/1`) stays one.
         |> Map.merge(
           if PipelineTestDraft.call?(draft),
             do: %{
               "kind" => "call",
               "inputs" => Form.pairs(input["inputs"]),
               "context" => Form.pairs(input["context"])
             },
             else: %{}
         )
       )
     end)}
  end

  def handle_event("answers_change", %{"stubs" => stubs}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.update(draft, "stubs", [], fn current ->
         Enum.map(current, fn stub ->
           case Map.get(stubs, stub["key"]) do
             nil -> stub
             posted -> Form.answered(stub, posted)
           end
         end)
       end)
     end)}
  end

  def handle_event("seed_change", %{"seed" => rows}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.put(draft, "store_seed", Enum.map(Form.indexed(rows), &Form.seed_row/1))
     end)}
  end

  def handle_event("ignore_change", params, socket) do
    {:noreply,
     edit(socket, fn draft ->
       draft
       |> Map.put("ignored_headers", Form.indexed(params["ignored_headers"]))
       |> Map.put("ignored_paths", Form.indexed(params["ignored_paths"]))
     end)}
  end

  # A one-sided header rule (an every-run rule a save added) made to
  # cover both sides: the draft stops naming its side
  # (`PipelineTestDraft`'s `ignored(draft, stored)`).
  def handle_event("ignore_both_sides", %{"name" => name}, socket) when is_binary(name) do
    {:noreply,
     edit(socket, fn draft ->
       Map.update(draft, "ignored_header_sides", %{}, &Map.delete(&1 || %{}, name))
     end)}
  end

  def handle_event("add_row", %{"list" => list} = params, socket) do
    case Form.row_list(list, params) do
      {path, row} -> {:noreply, edit_list(socket, path, &(&1 ++ [row]))}
      nil -> {:noreply, unknown(socket, "add_row", params)}
    end
  end

  def handle_event("remove_row", %{"list" => list, "index" => index} = params, socket) do
    case Form.row_list(list, params) do
      {path, _row} -> {:noreply, edit_list(socket, path, &Form.delete_at(&1, index))}
      nil -> {:noreply, unknown(socket, "remove_row", params)}
    end
  end

  # A call answer for a Request step of the owner: the next call of that
  # step the test answers.
  def handle_event("add_call_answer", %{"step" => index}, socket) do
    steps = PipelineTestDraft.request_steps(owner_pipeline(socket))

    with {:ok, index} <- Tree.index(index),
         %{} = step <- Enum.at(steps, index) do
      {:noreply,
       edit(socket, fn draft ->
         stubs = draft["stubs"] || []

         ordinal =
           Enum.count(stubs, fn stub ->
             stub["kind"] == "call" and stub["pipeline_id"] == step["pipeline_id"] and
               stub["step_id"] == step["step_id"]
           end)

         Map.put(draft, "stubs", stubs ++ [PipelineTestDraft.call_stub(step, ordinal)])
       end)}
    else
      _none -> {:noreply, socket}
    end
  end

  def handle_event("remove_stub", %{"stub" => key}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       Map.update(draft, "stubs", [], &Enum.reject(&1, fn stub -> stub["key"] == key end))
     end)}
  end

  def handle_event("ignore_header", %{"name" => name}, socket),
    do: {:noreply, edit_list(socket, ["ignored_headers"], &Form.add_new(&1, name))}

  def handle_event("ignore_path", %{"name" => path}, socket),
    do: {:noreply, edit_list(socket, ["ignored_paths"], &Form.add_new(&1, path))}

  # The flow's sidebar: what a test holds of a step
  # (`PipelineTestEditorStep`).
  def handle_event("add_step_assertion", %{"type" => type}, socket) do
    case step_of(socket) do
      nil ->
        {:noreply, unknown(socket, "add_step_assertion", %{"type" => type})}

      step ->
        assertion =
          type
          |> PipelineTestDraft.new_assertion(step)
          |> first_field(socket)
          |> Suggestions.prefill(suggest_data(socket.assigns))

        {:noreply, edit(socket, &PipelineTestDraft.add_assertion(&1, assertion))}
    end
  end

  # A suggestion, found again here: only what is offered can be added.
  def handle_event("add_suggestion", %{"index" => index}, socket) do
    with {position, ""} <- Integer.parse(index),
         %{assertion: assertion} <-
           Enum.at(offered(socket.assigns, suggest_data(socket.assigns)), position) do
      row =
        Map.merge(assertion, %{
          "id" => Ecto.UUID.generate(),
          "enabled" => true,
          "description" => ""
        })

      {:noreply, edit(socket, &PipelineTestDraft.add_assertion(&1, row))}
    else
      _none -> {:noreply, unknown(socket, "add_suggestion", %{"index" => index})}
    end
  end

  def handle_event("remove_step_assertion", %{"id" => id}, socket),
    do: {:noreply, edit(socket, &PipelineTestDraft.remove_assertion(&1, id))}

  def handle_event("step_assertions_change", %{"assertions" => posted}, socket) do
    {:noreply,
     edit(socket, fn draft ->
       posted
       |> Enum.reduce(draft, fn {id, fields}, draft ->
         PipelineTestDraft.put_assertion(draft, id, Map.take(fields, @assertion_fields))
       end)
       |> Map.update!("expectations", fn tree ->
         Suggestions.refill(tree, draft["expectations"], suggest_data(socket.assigns))
       end)
     end)}
  end

  # The row's diff, found again here: only what it offers can be taken.
  def handle_event("accept_run_value", %{"id" => id}, socket) do
    case run_mismatch(socket, id) do
      %{actual: actual} ->
        {:noreply, edit(socket, &PipelineTestDraft.put_assertion(&1, id, %{"value" => actual}))}

      nil ->
        {:noreply, unknown(socket, "accept_run_value", %{"id" => id})}
    end
  end

  def handle_event("ignore_run_field", %{"id" => id, "path" => path}, socket) do
    case run_mismatch(socket, id) do
      %{paths: paths} ->
        if path in paths do
          {:noreply, edit(socket, &ignore_run_field(&1, id, path))}
        else
          {:noreply, unknown(socket, "ignore_run_field", %{"id" => id, "path" => path})}
        end

      nil ->
        {:noreply, unknown(socket, "ignore_run_field", %{"id" => id, "path" => path})}
    end
  end

  def handle_event("add_step_answer", _params, socket) do
    case socket.assigns.section do
      %{kind: :step, upstream?: true} ->
        {:noreply, edit(socket, &add_stub(&1, PipelineTestDraft.upstream_stub()))}

      %{kind: :step, plugin: "request"} = section ->
        {:noreply, edit(socket, &add_stub(&1, next_call(socket, section, &1)))}

      other ->
        {:noreply, unknown(socket, "add_step_answer", %{"section" => other})}
    end
  end

  def handle_event("run", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("run", _params, socket), do: {:noreply, run(socket)}

  def handle_event("take", _params, socket) do
    case socket.assigns.last_run do
      %{result: %{observed: %{} = observed}} ->
        {:noreply,
         socket
         |> edit(&Map.put(&1, "expectations", Compare.retake(&1["expectations"], observed)))
         |> sync_text()
         |> NotificationHelpers.notify_success("The last run's result is the expectations now")}

      _nothing ->
        Logger.warning("[#{@log}] take on #{socket.assigns.key}: no run result with observations")

        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Run the test first: there is no result to take"
         )}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply,
     socket
     |> assign(:draft, socket.assigns.loaded)
     |> assign(:error, nil)
     |> report(%{draft: socket.assigns.loaded, error: nil})
     |> sync_text()}
  end

  def handle_event("save", _params, socket), do: {:noreply, save(socket)}

  # The test was stored elsewhere since it was read, with unsaved changes
  # here (`changed_elsewhere`): the stored test in place of the draft, or
  # the draft kept on top of it (`PipelineTestEditorItem.take_stored/4`).
  def handle_event("read_stored", _params, socket), do: {:noreply, take_stored(socket, :theirs)}
  def handle_event("keep_mine", _params, socket), do: {:noreply, take_stored(socket, :mine)}

  # The assertion builder's events (`AssertionBuilder`), on the draft's
  # expectations (`AssertionBuilder.Tree`).
  def handle_event(event, params, socket) do
    case Form.expectations_event(
           event,
           params,
           socket.assigns.draft["expectations"] || Tree.new_group()
         ) do
      {:ok, tree} ->
        {:noreply,
         socket
         |> assign(:opened, added(event, socket.assigns.draft["expectations"], tree))
         |> edit(&Map.put(&1, "expectations", filled(socket, &1, tree)))}

      _unhandled ->
        {:noreply, unknown(socket, event, params)}
    end
  end

  # The rows Add assertion just made, which start open so the new row shows
  # what it checks; any other change opens none.
  defp added("add_assertion", old, new) do
    before = old |> Compare.all_assertions() |> MapSet.new(& &1["id"])
    for %{"id" => id} <- Compare.all_assertions(new), id not in before, do: id
  end

  defp added(_event, _old, _new), do: []

  # What the step recorded in the latest run, to choose from. Nil with no
  # run, and for a masked viewer, whose run holds recorded values.
  defp recorded(_section, nil, _masked), do: nil
  defp recorded(_section, _run, true), do: nil

  defp recorded(section, run, _masked),
    do: Suggestions.fields(section, %{observed: run[:observed]})

  # Only the flow's sidebar suggests; the Workbench's tab takes rows as typed.
  defp filled(%{assigns: %{section: %{}} = assigns}, draft, tree),
    do: Suggestions.refill(tree, draft["expectations"], suggest_data(assigns))

  defp filled(_socket, _draft, tree), do: tree

  defp fields_of(%{assigns: %{section: section, latest_run: run, masked: masked}}),
    do: recorded(section, run, masked) || []

  defp first_field(%{"type" => type} = assertion, %{assigns: assigns})
       when type in ["step_input", "step_output"],
       do: Suggestions.first_spy(assertion, assigns.section, suggest_data(assigns))

  defp first_field(%{"type" => "step_summary"} = assertion, socket) do
    case fields_of(socket) do
      [first | _rest] -> %{assertion | "field" => first.field, "value" => first.value}
      [] -> assertion
    end
  end

  defp first_field(assertion, _socket), do: assertion

  # What can be suggested here, nothing when the viewer sees values masked.
  defp suggest_data(assigns) do
    Suggestions.data(%{
      run: assigns.latest_run && assigns.latest_run[:observed],
      draft: assigns.draft,
      exchange: assigns.flow_exchange,
      masked: assigns.masked,
      shown: &Suggestions.redacted(&1, assigns.tenant_id)
    })
  end

  defp run_mismatch(%{assigns: assigns}, id) do
    assigns.draft["expectations"]
    |> Compare.all_assertions()
    |> Enum.find(&(&1["id"] == id))
    |> case do
      nil -> nil
      row -> Suggestions.mismatch(row, suggest_data(assigns))
    end
  end

  # A failed row's diff, for the assertion builder to show under its reason.
  defp with_mismatches(results, assigns, known) do
    for row <- Compare.all_assertions(assigns.draft["expectations"]),
        %{passed: false} = result <- [results[row["id"]]],
        mismatch = Suggestions.mismatch(row, known),
        into: results do
      {row["id"],
       Map.merge(result, %{
         mismatch: mismatch,
         read_only: assigns.read_only,
         fix: fix(assigns, row["id"])
       })}
    end
  end

  # Looked at in the flow (`view?`), and `fixable?` (the flow lets the run's
  # failures be fixed, `FlowTestsPanel.fixable?/2`): a failed row's Update
  # value and Ignore, saved at once by the flow (`FlowTestActions`, through
  # `flow_target`: nil on the flow's page, its LiveView), as
  # `AssertionDiff.assertion_mismatch/1` draws them.
  defp fix(%{view?: true, fixable?: true, test: %PipelineTest{} = test} = assigns, id) do
    failed = get_in(assigns, [:latest_run, :detail, :failed]) |> List.wrap()

    case Enum.find(failed, &(to_string(&1[:id]) == id)) do
      nil ->
        nil

      failure ->
        %{
          target: assigns.flow_target,
          test_id: test.id,
          failure_id: id,
          ignore: FlowTestActions.ignore_options(test, failure)
        }
    end
  end

  defp fix(_assigns, _id), do: nil

  defp ignore_run_field(draft, id, path) do
    ignored =
      draft["expectations"]
      |> Compare.all_assertions()
      |> Enum.find(&(&1["id"] == id))
      |> Map.get("ignore_fields")
      |> IgnoreFields.merge([path])

    PipelineTestDraft.put_assertion(draft, id, %{
      "ignore_fields" => ignored,
      "normalize_json" => true
    })
  end

  defp offered(%{section: section, draft: draft}, known),
    do: Suggestions.suggestions(section, known, Compare.all_assertions(draft["expectations"]))

  defp step_of(%{assigns: %{section: %{kind: :step} = section}}) do
    %{
      "pipeline_id" => section.pipeline_id,
      "step_id" => section.step_id,
      "upstream" => section.upstream?
    }
  end

  defp step_of(_socket), do: nil

  defp add_stub(draft, stub), do: Map.update(draft, "stubs", [stub], &(&1 ++ [stub]))

  # The next call of a Request step: its method and URL as the pipeline sets
  # them, its ordinal the next the test does not answer yet.
  defp next_call(socket, section, draft) do
    step =
      socket
      |> owner_pipeline()
      |> PipelineTestDraft.request_steps()
      |> Enum.find(
        %{"pipeline_id" => section.pipeline_id, "step_id" => section.step_id},
        fn step ->
          step["step_id"] == section.step_id
        end
      )

    ordinal =
      Enum.count(draft["stubs"] || [], fn stub ->
        stub["kind"] == "call" and stub["pipeline_id"] == section.pipeline_id and
          stub["step_id"] == section.step_id
      end)

    PipelineTestDraft.call_stub(step, ordinal)
  end

  defp unknown(socket, event, params) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params, limit: 10)}): the pipeline " <>
        "test editor does not offer it"
    )

    socket
  end

  # ---- The draft --------------------------------------------------------------

  # A change to the draft, kept here and reported to the host.
  defp text_id(socket), do: socket.assigns.dom_prefix <> "pipeline-test-text"

  defp push_diagnostics(socket, diagnostics) do
    push_event(socket, "pipeline_test_text:diagnostics", %{
      id: text_id(socket),
      diagnostics: diagnostics
    })
  end

  # A change from elsewhere (Discard, Take, a save) replaces the text; one
  # that changes nothing leaves what is being typed, comments included.
  defp sync_text(%{assigns: %{section: %{kind: :text}, shown_text: shown}} = socket) do
    text = PipelineTestText.render(socket.assigns.draft)

    if text == shown do
      socket
    else
      socket
      |> assign(:shown_text, text)
      |> assign(:text_unreadable, false)
      |> push_event("pipeline_test_text:set", %{id: text_id(socket), text: text})
    end
  end

  defp sync_text(socket), do: socket

  defp text_schema do
    %{
      fields: Enum.map(PipelineTestText.fields(), &%{key: &1, type: text_kind(&1)}),
      header: [%{key: "name", type: "string"}, %{key: "value", type: "string"}],
      assertions: [],
      conditions: []
    }
  end

  defp text_kind("enabled"), do: "boolean"
  defp text_kind(field) when field in ~w(labels request expectations), do: "map"

  defp text_kind(field) when field in ~w(answers store_seed ignored_headers ignored_paths),
    do: "list"

  defp text_kind(_field), do: "string"

  defp edit(socket, fun) do
    draft = fun.(socket.assigns.draft)

    socket
    |> assign(:draft, draft)
    |> report(%{draft: draft})
  end

  defp edit_list(socket, path, fun),
    do: edit(socket, &Form.update_list(&1, path, fun))

  # Fields of the component's state, kept here and reported to the host.
  defp put(socket, key, value), do: socket |> assign(key, value) |> report(%{key => value})

  defp report(socket, changes) do
    socket.assigns.notify.({:pte_put, changes})
    socket
  end

  defp owner_pipeline(%{assigns: %{owner_draft: %{pipeline: pipeline}}}), do: pipeline
  defp owner_pipeline(socket), do: socket.assigns.owner

  # ---- Run and save ------------------------------------------------------------

  # The draft, unsaved, through the tenant's saved pipelines, the owner as
  # its unsaved draft (`owner_draft`) when there is one; a request's test
  # through that request's drafts.
  defp run(socket) do
    %{draft: draft, owner: owner, test: original, tenant_id: tenant_id} = socket.assigns
    request_draft = socket.assigns.request_draft
    owner_draft = socket.assigns.owner_draft

    case PipelineTestDraft.to_test(draft, to_string(owner.id), original) do
      {:ok, test} ->
        against =
          cond do
            owner_draft -> {:draft, owner_draft.name}
            request_draft -> {:draft, owner.name}
            true -> :saved
          end

        socket
        |> assign(running: true, error: nil)
        |> report(%{running: true, error: nil})
        |> start_async(:pte_run, fn ->
          pipelines = PipelineTests.tenant_pipelines(tenant_id, request_draft)

          pipelines =
            if owner_draft,
              do: TestsPanel.draft_pipelines(pipelines, owner_draft.pipeline),
              else: pipelines

          {against, PipelineTests.run(test, tenant_id, pipelines: pipelines)}
        end)

      {:error, message} ->
        Logger.warning("[#{@log}] #{socket.assigns.key} could not run: #{message}")
        socket |> put(:error, message) |> NotificationHelpers.notify_error(message)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:pte_run, {:ok, {against, result}}, socket) do
    {:noreply,
     socket
     |> put(:running, false)
     |> put(:last_run, %{result: result, against: against})}
  end

  def handle_async(:pte_run, {:exit, reason}, socket) do
    Logger.error("[#{@log}] The run of #{socket.assigns.key} exited: #{inspect(reason)}")

    {:noreply,
     socket
     |> put(:running, false)
     |> NotificationHelpers.notify_error("The test could not run")}
  end

  defp save(socket) do
    %{current_user: user, tenant_id: tenant_id, request_draft: request_draft} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        if request_draft == nil or Drafts.open?(request_draft) do
          store(socket)
        else
          Logger.warning("[#{@log}] save refused: the request of the test's draft is closed")
          refuse(socket, "The request is closed, so its tests cannot be changed.")
        end

      access ->
        TestWriteAccess.log_refusal("#{@log} save", user, tenant_id, access)
        refuse(socket, TestWriteAccess.refusal_message(access, "change tests"))
    end
  end

  defp store(socket) do
    %{draft: draft, owner: owner, test: original, current_user: user, tenant_id: tenant_id} =
      socket.assigns

    case PipelineTestDraft.save(
           draft,
           to_string(owner.id),
           original,
           user,
           tenant_id,
           request_draft_id(socket.assigns)
         ) do
      {:ok, test} ->
        socket.assigns.notify.({:pte_saved, test})
        name_warning(socket, original, test)

      # Logged by `save/5`. Refused because the test was stored
      # since it was read: the draft line offers what to do.
      {:error, message} ->
        socket
        |> put(:changed_elsewhere, changed_elsewhere?(original, user, tenant_id))
        |> refuse(message)
    end
  end

  defp refuse(socket, message),
    do: socket |> put(:error, message) |> NotificationHelpers.notify_error(message)

  defp changed_elsewhere?(nil, _user, _tenant_id), do: false

  defp changed_elsewhere?(original, user, tenant_id),
    do: PipelineTestEditorItem.changed_since?(original, user, tenant_id)

  defp take_stored(socket, which) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineTestEditorItem.take_stored(socket.assigns, which, user, tenant_id) do
      {:ok, changes} ->
        socket |> assign(changes) |> report(changes) |> sync_text()

      # Logged by `take_stored/4`.
      {:error, message} ->
        socket |> put(:error, message) |> NotificationHelpers.notify_error(message)
    end
  end

  # A name new to this save that breaks one of the tenant's warning
  # conventions (a refusing one has refused the save already).
  defp name_warning(socket, original, test) do
    with true <- original == nil or original.name != test.name,
         [_ | _] = warnings <- Conventions.check(:test_name, test.name, test.tenant_id) do
      NotificationHelpers.notify_warning(socket, Enum.map_join(warnings, " ", &elem(&1, 1)))
    else
      _ -> socket
    end
  end

  defp request_draft_id(%{request_draft: %{id: id}}), do: id
  defp request_draft_id(_assigns), do: nil
end
