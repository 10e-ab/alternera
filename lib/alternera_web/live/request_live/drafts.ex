defmodule AlterneraWeb.RequestLive.Drafts do
  @moduledoc """
  The Draft section of a request's page: the drafts the request holds of
  the pipelines it links to or names (`Alternera.Intakes.Drafts`).

    * One card for the section, its label in the card's head, and in it
      one card per draft: its pipeline, the revision it was taken from and
      when, how much it changes, who saved it last, and how many versions
      it is behind the pipeline, with the way into its editor and, for
      those who may write it, the button that puts it into the pipeline
      (`FlowRequestDraft.into_label/1`) or, while it is behind, the one
      that brings it up to date first (`DraftUpToDate`), and Discard.
    * Under them, the pipelines without a draft, to take one of
      (`free/2`), or why none can be taken: the request is built or
      declined, or has no pipeline.

  A tenant admin and a developer see the section from the start, before the
  request is submitted too (`shown?/2`), its builder once it is submitted,
  and everyone who reads the request once there is a draft, without the
  buttons that write. How much a draft
  changes reads the revision it was taken from, so `RequestLive.Show`
  counts it only while the section is open. Show handles the events sent
  here (`take_draft`, `put_draft_into_pipeline`, `discard_draft`) and decides again who may send them.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.RequestLive.Components, only: [day: 1]

  alias Alternera.Intakes.Flow
  alias AlterneraWeb.AlertRuleChanges
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.DraftUpToDate
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  attr :request, :map, required: true
  attr :drafts, :list, required: true, doc: "`Intakes.Drafts.for_request/2`"
  attr :changes, :map, required: true, doc: "`Intakes.Drafts.changes/1` by the draft's id"
  attr :candidates, :list, required: true, doc: "`Intakes.Drafts.candidates/2`"
  attr :can_build, :boolean, required: true, doc: "whether the reader may write drafts"
  attr :tenant_query, :map, required: true
  attr :current_user, :any, required: true

  attr :release_control, :boolean,
    required: true,
    doc: "whether only a release makes a saved pipeline live (`Releases.control?/1`)"

  @doc "The Draft section."
  def drafts_section(assigns) do
    open = open?(assigns.request)

    assigns =
      assign(assigns,
        open: open,
        writes: open and assigns.can_build,
        free: free(assigns.candidates, assigns.drafts)
      )

    assigns = assign(assigns, :tail?, tail?(assigns))

    ~H"""
    <%!-- One card, its label in its head: a label or a sentence above the
         first card would start this column lower than the nav and the rail. --%>
    <section id="request-drafts" class="alternera-card">
      <RecordPage.card_head
        id="request-drafts-heading"
        title="Pipeline drafts"
        help={:request_drafts}
      />
      <div class="grid gap-3.5 p-4">
        <p class="alternera-page-note" id="request-drafts-lede">
          You work on a copy. The live pipeline stays as it is.
        </p>

        <div
          :for={entry <- @drafts}
          id={"request-draft-#{entry.draft.id}"}
          class="alternera-card px-5 py-4 flex flex-wrap items-center justify-between gap-x-6 gap-y-3"
        >
          <div class="min-w-0 grow basis-80">
            <div class="flex flex-wrap items-center gap-2">
              <b class="break-words" id={"request-draft-#{entry.draft.id}-name"}>{entry.pipeline.name}</b>
              <.alternera_badge
                color={if entry.behind > 0, do: "amber", else: "sky"}
                variant="pill"
                id={"request-draft-#{entry.draft.id}-behind"}
              >
                {behind_words(entry.behind)}
              </.alternera_badge>
            </div>
            <p class="alternera-page-note mt-1" id={"request-draft-#{entry.draft.id}-about"}>
              {about(entry.draft, @changes[entry.draft.id], entry.alert_rules)}
            </p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.link
              id={"request-draft-#{entry.draft.id}-open"}
              class="alternera-btn alternera-btn-secondary alternera-btn-sm"
              navigate={editor_path(@tenant_query, @request.id, entry.pipeline.id)}
              data-workbench-open={
                FlowComponents.workbench_key(entry.pipeline.id, nil, request_draft: @request.id)
              }
            >
              Open the draft
            </.link>
            <DraftUpToDate.button
              :if={@writes and entry.behind > 0}
              id={"request-draft-#{entry.draft.id}-up-to-date"}
              for={"request-draft-#{entry.draft.id}-update"}
              size="sm"
            />
            <.alternera_button
              :if={@writes and entry.behind == 0}
              id={"request-draft-#{entry.draft.id}-into-pipeline"}
              variant="secondary"
              size="sm"
              busy
              phx-click="put_draft_into_pipeline"
              phx-value-id={entry.draft.id}
              phx-value-read={FlowRequestDraft.read_mark(entry.draft, entry.alert_rules)}
              data-confirm={
                FlowRequestDraft.into_confirm(
                  entry.pipeline.name,
                  entry.draft,
                  @release_control,
                  entry.alert_rules
                )
              }
            >
              {FlowRequestDraft.into_label(@release_control)}
            </.alternera_button>
            <.alternera_button
              :if={@writes}
              id={"request-draft-#{entry.draft.id}-discard"}
              variant="danger-outline"
              size="sm"
              phx-click="discard_draft"
              phx-value-id={entry.draft.id}
              data-confirm={"Discard the draft of #{entry.pipeline.name}? Its changes and the tests written for it go with it."}
            >
              Discard
            </.alternera_button>
          </div>
          <.live_component
            :if={@writes}
            module={DraftUpToDate}
            id={"request-draft-#{entry.draft.id}-update"}
            draft={entry.draft}
            name={entry.pipeline.name}
            current_user={@current_user}
          />
        </div>

        <div :if={@tail?} id="request-drafts-tail">
          <%= cond do %>
            <% not @open -> %>
              <p class="alternera-page-note" id="request-drafts-closed">
                {closed_words(@request.status, @drafts)}
              </p>
            <% not @can_build -> %>
              <p :if={@drafts == []} class="alternera-page-note" id="request-drafts-none">
                No pipeline is being changed yet. A tenant admin or a developer starts one.
              </p>
            <% @candidates == [] and @drafts == [] -> %>
              <div class="alternera-card px-5 py-4" id="request-drafts-no-pipeline">
                <p class="text-sm">This request has no pipeline to change yet.</p>
                <p class="alternera-page-note mt-1">
                  Name the pipeline on one of the flows under Landscape, or have the assistant link it to the request.
                </p>
                <button
                  type="button"
                  id="request-drafts-to-flows"
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm mt-3"
                  phx-click="tab"
                  phx-value-tab="systems"
                >
                  Open Landscape
                </button>
                <AskAssistant.button
                  id="request-drafts-ask-link"
                  label="Ask the assistant to link one"
                  variant="secondary"
                  size="sm"
                  class="mt-3"
                  text={link_prompt(@request)}
                />
              </div>
            <% @free == [] -> %>
            <% match?([_], @free) -> %>
              <% [{id, name}] = @free %>
              <.alternera_button
                id="request-draft-take"
                variant="secondary"
                title={"Create a draft of #{name}"}
                size="sm"
                phx-click="take_draft"
                phx-value-pipeline={id}
              >
                {take_words(@drafts)}
              </.alternera_button>
            <% true -> %>
              <.actions_menu
                id="request-draft-take"
                palette_scope="Draft"
                class="relative inline-block"
                menu_id="request-draft-take-menu"
                width="left-0 right-auto w-80 max-w-[90vw]"
                trigger_class="alternera-btn alternera-btn-secondary alternera-btn-sm"
              >
                <:trigger>
                  {take_words(@drafts)}
                  <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-1" />
                </:trigger>
                <:group>
                  <button
                    :for={{id, name} <- @free}
                    type="button"
                    id={"request-draft-take-#{id}"}
                    class="alternera-menu-item"
                    phx-click="take_draft"
                    phx-value-pipeline={id}
                  >
                    {name}
                  </button>
                </:group>
              </.actions_menu>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  # Whether anything is drawn under the drafts: the wrapper is left out
  # otherwise, so that the card's grid adds no gap for an empty row.
  defp tail?(%{open: false}), do: true
  defp tail?(%{can_build: false, drafts: drafts}), do: drafts == []
  defp tail?(%{candidates: [], drafts: []}), do: true
  defp tail?(%{free: free}), do: free != []

  attr :pipelines, :list, required: true, doc: "`{id, name}`, at least one"
  attr :look, :string, required: true, doc: "the button's classes"

  @doc """
  Create draft on the Next step card: creates the draft and opens it; a
  menu when there are several pipelines.
  """
  def create_button(%{pipelines: [{id, _name}]} = assigns) do
    assigns = assign(assigns, :id, id)

    ~H"""
    <button
      type="button"
      id="request-next-draft-create"
      class={[@look, "mt-2"]}
      phx-click="take_draft"
      phx-value-pipeline={@id}
      phx-value-open="true"
      phx-disable-with="Creating…"
    >
      Create draft
    </button>
    """
  end

  def create_button(assigns) do
    ~H"""
    <.actions_menu
      id="request-next-draft-create"
      palette_scope="Create draft"
      class="relative mt-2"
      menu_id="request-next-draft-menu"
      width="left-0 right-0 w-full max-h-72 overflow-y-auto"
      trigger_class={@look}
    >
      <:trigger>
        Create draft <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-1" />
      </:trigger>
      <:group>
        <button
          :for={{id, name} <- @pipelines}
          type="button"
          id={"request-next-draft-create-#{id}"}
          class="alternera-menu-item"
          phx-click="take_draft"
          phx-value-pipeline={id}
          phx-value-open="true"
        >
          <span class="min-w-0 break-words">{name}</span>
        </button>
      </:group>
    </.actions_menu>
    """
  end

  @doc "`Intakes.Steps.create_words/1`."
  defdelegate create_words(pipelines), to: Alternera.Intakes.Steps

  @doc """
  Whether the section is shown in any status, to whoever is not the
  request's builder too: there is a draft, or the reader may take one.
  """
  @spec shown?([map()], boolean()) :: boolean()
  def shown?(drafts, can_build), do: can_build or drafts != []

  @doc "Whether the request takes and drops drafts: it is neither built nor declined."
  @spec open?(map()) :: boolean()
  def open?(%{status: status}), do: status in Flow.open()

  @doc "The pipelines the request may still take a draft of, `{id, name}` by name."
  @spec free([{String.t(), String.t()}], [map()]) :: [{String.t(), String.t()}]
  def free(candidates, drafts) do
    taken = MapSet.new(drafts, & &1.pipeline.id)
    Enum.reject(candidates, fn {id, _name} -> id in taken end)
  end

  @doc "The pipelines the request holds a draft of, by id, to the request: what a link opens."
  @spec held([map()]) :: %{String.t() => String.t()}
  def held(drafts), do: Map.new(drafts, &{&1.pipeline.id, &1.request.id})

  @doc "How far a draft is behind its pipeline, in words."
  @spec behind_words(non_neg_integer()) :: String.t()
  def behind_words(0), do: "Up to date"
  def behind_words(1), do: "1 version behind"
  def behind_words(n), do: "#{n} versions behind"

  @doc "What is said once the draft is in: `result` is `Intakes.Drafts.put_into_pipeline/2`'s."
  @spec into_done(map(), boolean()) :: String.t()
  def into_done(%{pipeline: pipeline} = result, release_control) do
    saved =
      cond do
        not result.changed? ->
          "#{pipeline.name} already said what the draft says."

        release_control ->
          "The draft is saved into #{pipeline.name}. The next release makes it live."

        pipeline.enabled == false ->
          "The draft is saved into #{pipeline.name}, which is switched off."

        true ->
          "The draft of #{pipeline.name} is live."
      end

    tests =
      case result.tests do
        0 -> nil
        1 -> "Its test moved to the pipeline."
        n -> "Its #{n} tests moved to the pipeline."
      end

    [saved, rules_done(result.alert_rules), tests]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp rules_done(%{live: 0, waiting: 0}), do: nil
  defp rules_done(%{live: n, waiting: 0}), do: "#{AlertRuleChanges.count(n)} changed with it."

  defp rules_done(%{live: 0, waiting: n}),
    do: "#{AlertRuleChanges.count(n)} will change when it is released."

  defp rules_done(%{live: live, waiting: n}),
    do:
      "#{AlertRuleChanges.count(live)} changed with it, and " <>
        "#{AlertRuleChanges.count(n)} will when it is released."

  @doc """
  The line under a draft's name. `changes` is `Intakes.Drafts.changes/1`;
  nil, when it is not known, leaves its part out. `alert_rules` are those the
  draft changes.
  """
  @spec about(map(), map() | nil, [map()]) :: String.t()
  def about(draft, changes, alert_rules \\ []) do
    [
      "Copied from version #{draft.base_revision} on #{day(draft.taken_at)}",
      changes_words(changes, alert_rules),
      saved_words(draft)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp changes_words(changes, []), do: changes_words(changes)

  defp changes_words(changes, rules) do
    rules = AlertRuleChanges.count(length(rules)) <> " changed"

    if changes in [nil, %{steps: 0, settings: 0}],
      do: rules,
      else: changes_words(changes) <> " · " <> rules
  end

  defp changes_words(nil), do: nil
  defp changes_words(%{steps: 0, settings: 0}), do: "nothing changed yet"
  defp changes_words(%{steps: steps, settings: 0}), do: "#{count(steps, "step")} changed"
  defp changes_words(%{steps: 0, settings: n}), do: "#{count(n, "setting")} changed"

  defp changes_words(%{steps: steps, settings: settings}),
    do: "#{count(steps, "step")} and #{count(settings, "setting")} changed"

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"

  defp saved_words(%{saved_at: nil}), do: "not saved yet"
  defp saved_words(%{saved_at: at, saved_by_name: nil}), do: "last saved #{day(at)}"
  defp saved_words(%{saved_at: at, saved_by_name: name}), do: "last saved by #{name}, #{day(at)}"

  defp closed_words(status, drafts) do
    state = "This request is #{status |> Flow.label() |> String.downcase()}"

    case drafts do
      [] -> "#{state}, so no pipeline can be changed for it."
      [_] -> "#{state}. It keeps its draft, and no other pipeline can be changed for it."
      _ -> "#{state}. It keeps its drafts, and no other pipeline can be changed for it."
    end
  end

  defp take_words([]), do: "Create a draft"
  defp take_words(_drafts), do: "Create another draft"

  @doc "The page of request `request_id`'s draft of a pipeline."
  @spec editor_path(map(), String.t(), String.t()) :: String.t()
  def editor_path(tenant_query, request_id, pipeline_id) do
    SystemsComponents.href(tenant_query, FlowComponents.flow_path(pipeline_id), %{
      "request_draft" => request_id
    })
  end

  defp link_prompt(request) do
    "Link a pipeline to request #{request.id} (#{request.title}) with link_request. " <>
      "Read the request with get_request, tell me which existing pipelines it is about, " <>
      "and ask me which of them to link before you do."
  end
end
