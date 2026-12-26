defmodule AlterneraWeb.DraftUpToDate do
  @moduledoc """
  *Bring up to date*: the dialog that brings a request's draft up to date
  with its pipeline (`Intakes.DraftUpToDate`), on the request's page and in
  the open draft.

  It draws nothing until its `open` event, which the page's button sends to
  it (`button/1`, by the component's DOM id). It then reads the draft and the
  pipeline afresh and shows what comes in from the pipeline, what the draft
  keeps and, for each thing changed in both places, the two versions and a
  choice. Nothing is chosen beforehand. Each choice merges again, since one
  can do away with another or bring one up; the button at the bottom works
  once none is open.

  When the draft or the pipeline was saved meanwhile, the dialog says so and
  shows what they say now, with no choice made: the choices were about the
  versions before. A choice finds that out for the pipeline, the write for
  both. A write refused for anything else keeps the choices.

  Once written, the draft's tests and the pipeline's run on the draft, and
  the dialog says what they came to. The page behind learns of the new draft
  as of any save, from `RequestDraft.topic/1`, so it keeps the component
  drawn whether or not the draft is behind.
  """

  use AlterneraWeb, :live_component

  require Logger

  import AlterneraWeb.Components.Callout, only: [callout: 1]

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Drafts
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestVerdict
  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.PipelinesLive.EditingPanels

  # The refusals after which what is shown no longer holds.
  @moved [:pipeline_changed, :draft_changed, :up_to_date, :draft_gone, :pipeline_gone]

  @picks %{"theirs" => :theirs, "mine" => :mine, "both" => :both}

  attr :for, :string, required: true, doc: "the component's id"
  attr :id, :string, required: true
  attr :variant, :string, default: "secondary"
  attr :size, :string, default: "medium"
  attr :class, :string, default: ""

  @doc "The button that opens the dialog of the component `for`."
  def button(assigns) do
    ~H"""
    <.alternera_button
      id={@id}
      variant={@variant}
      size={@size}
      class={@class}
      busy
      phx-click="open"
      phx-target={"##{@for}"}
    >
      Bring up to date
    </.alternera_button>
    """
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       open?: false,
       preview: nil,
       behind: 0,
       error: nil,
       opened: MapSet.new(),
       done: nil,
       tests: nil
     )}
  end

  # `draft` (the row), `name` (its pipeline's) and `current_user`.
  @impl true
  def update(assigns, socket),
    do: {:ok, assign(socket, Map.take(assigns, [:id, :draft, :name, :current_user]))}

  @impl true
  def handle_event("open", _params, socket) do
    {:noreply,
     socket
     |> assign(open?: true, error: nil, opened: MapSet.new(), done: nil, tests: nil)
     |> read()}
  end

  def handle_event("close", _params, socket),
    do: {:noreply, assign(socket, open?: false, preview: nil)}

  def handle_event("pick", %{"key" => key, "side" => side}, socket) do
    with %{} = preview <- socket.assigns.preview,
         {:ok, pick} <- Map.fetch(@picks, side) do
      {:noreply, pick(socket, preview, Map.put(preview.picks, key, pick))}
    else
      _nothing_shown -> {:noreply, socket}
    end
  end

  def handle_event("toggle_change_diff", %{"key" => key}, socket) do
    opened = socket.assigns.opened

    opened =
      if MapSet.member?(opened, key),
        do: MapSet.delete(opened, key),
        else: MapSet.put(opened, key)

    {:noreply, assign(socket, :opened, opened)}
  end

  def handle_event("bring", _params, %{assigns: %{preview: %{ready?: true} = preview}} = socket) do
    case Drafts.bring_up_to_date(preview, socket.assigns.current_user) do
      {:ok, draft} ->
        {:noreply, socket |> assign(preview: nil, error: nil, done: draft) |> run_tests(draft)}

      {:error, error} ->
        # Logged by `Intakes.DraftUpToDate`.
        socket = if error in @moved, do: read(socket), else: socket
        {:noreply, assign(socket, :error, words(error))}
    end
  end

  def handle_event("bring", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:tests, {:ok, {:ok, _run, results}}, socket) do
    outcomes = Enum.map(results, & &1.outcome)
    failed = Enum.count(outcomes, &PipelineTestVerdict.failing?/1)

    {:noreply, assign(socket, :tests, {:ran, length(outcomes), failed})}
  end

  def handle_async(:tests, result, socket) do
    Logger.error(
      "Requests: the tests of draft #{socket.assigns.draft.id} did not run once it was " <>
        "brought up to date: #{inspect(result)}"
    )

    {:noreply, assign(socket, :tests, :failed)}
  end

  defp run_tests(socket, draft) do
    user = socket.assigns.current_user

    socket
    |> assign(:tests, :running)
    |> start_async(:tests, fn ->
      PipelineTests.run_scope({:request_draft, draft}, draft.tenant_id,
        trigger: :manual,
        actor: user
      )
    end)
  end

  # As stored now, with no choice made.
  defp read(socket) do
    %{draft: draft, current_user: user} = socket.assigns

    case Drafts.fetch(
           to_string(draft.intake_id),
           to_string(draft.pipeline_id),
           user,
           draft.tenant_id
         ) do
      {:ok, entry} ->
        socket |> assign(:behind, entry.behind) |> show(entry.draft, %{})

      {:error, error} ->
        error = if error == :not_found, do: :draft_gone, else: error
        assign(socket, preview: nil, error: words(error))
    end
  end

  # The merge again with the choices, unless the pipeline was saved since they
  # were made: they were not made about what it says now.
  defp pick(socket, %{revision: revision} = preview, picks) do
    case Drafts.up_to_date(preview.draft, picks) do
      {:ok, %{revision: ^revision} = preview} ->
        assign(socket, preview: preview, error: nil)

      {:ok, _of_a_later_revision} ->
        socket |> read() |> assign(:error, words(:pipeline_changed))

      {:error, error} ->
        assign(socket, preview: nil, error: words(error))
    end
  end

  defp show(socket, draft, picks) do
    case Drafts.up_to_date(draft, picks) do
      {:ok, preview} -> assign(socket, preview: preview, error: nil)
      {:error, error} -> assign(socket, preview: nil, error: words(error))
    end
  end

  defp words(error), do: Drafts.refusal(error) || ErrorMessage.human(error)

  # ── the dialog ──────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.alternera_modal
        :if={@open?}
        id={"#{@id}-dialog"}
        title={"Bring the draft of #{@name} up to date"}
        size={if(@preview && @preview.conflicts != [], do: "4xl", else: "2xl")}
        on_cancel="close"
        on_cancel_target={@myself}
      >
        <:body>
          <div class="space-y-5 text-sm text-gray-700 dark:text-gray-300">
            <.callout :if={@error} kind={:error} id={"#{@id}-error"} role="alert">{@error}</.callout>
            <.done :if={@done} id={@id} draft={@done} tests={@tests} />
            <.preview
              :if={@preview}
              id={@id}
              preview={@preview}
              behind={@behind}
              opened={@opened}
              target={@myself}
            />
          </div>
        </:body>
        <:actions>
          <.alternera_button
            :if={@preview}
            id={"#{@id}-bring"}
            busy
            disabled={not @preview.ready?}
            phx-click="bring"
            phx-target={@myself}
          >
            Bring up to date
          </.alternera_button>
          <.alternera_button
            id={"#{@id}-close"}
            variant="secondary"
            phx-click="close"
            phx-target={@myself}
          >
            {if @preview, do: "Cancel", else: "Close"}
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :draft, :map, required: true
  attr :tests, :any, required: true

  defp done(assigns) do
    ~H"""
    <.callout kind={:success} id={"#{@id}-done"} role="status">
      The draft is up to date with version {@draft.base_revision} of the pipeline.
    </.callout>
    <.callout :if={bad?(@tests)} kind={:warning} id={"#{@id}-tests"} role="status">
      {tests_words(@tests)}
    </.callout>
    <p :if={not bad?(@tests)} id={"#{@id}-tests"} role="status">{tests_words(@tests)}</p>
    """
  end

  defp bad?({:ran, _count, failed}), do: failed > 0
  defp bad?(tests), do: tests == :failed

  defp tests_words(:running), do: "The tests are running on the draft."
  defp tests_words(:failed), do: "The tests could not be run. Run them from the draft's Tests."
  defp tests_words({:ran, 0, _failed}), do: "The draft has no tests to run."

  defp tests_words({:ran, 1, 0}), do: "The one test passed on the draft."
  defp tests_words({:ran, count, 0}), do: "All #{count} tests passed on the draft."

  defp tests_words({:ran, 1, 1}),
    do: "The one test did not pass on the draft. Open its Tests to see why."

  defp tests_words({:ran, count, failed}),
    do: "#{failed} of #{count} tests did not pass on the draft. Open its Tests to see why."

  attr :id, :string, required: true
  attr :preview, :map, required: true
  attr :behind, :integer, required: true
  attr :opened, :any, required: true
  attr :target, :any, required: true

  defp preview(assigns) do
    conflicts = assigns.preview.conflicts

    assigns =
      assign(assigns,
        conflicts: Enum.with_index(conflicts),
        total: length(conflicts),
        chosen: Enum.count(conflicts, & &1.pick),
        remarks: remarks(assigns.preview)
      )

    ~H"""
    <p id={"#{@id}-lede"}>
      The pipeline was saved {times(@behind)} since the draft last matched it.
      <%= if @total == 0 do %>
        Nothing was changed in both places. The pipeline's changes come into the draft, and
        everything you did in the draft stays.
      <% else %>
        {places(@total)} changed in both places. Choose which version the draft
        gets; the rest is put together by itself.
      <% end %>
      The pipeline itself is not touched.
    </p>

    <section :if={@total > 0} id={"#{@id}-both"} aria-labelledby={"#{@id}-both-heading"}>
      <h3
        id={"#{@id}-both-heading"}
        class="mb-2 flex items-center justify-between gap-3 font-semibold text-gray-900 dark:text-gray-100"
      >
        Changed in both places
        <span id={"#{@id}-chosen"} class="text-xs font-normal text-gray-500 dark:text-gray-400">
          {@chosen} of {@total} chosen
        </span>
      </h3>
      <div class="space-y-3">
        <.both
          :for={{conflict, index} <- @conflicts}
          id={"#{@id}-both-#{index}"}
          conflict={conflict}
          target={@target}
        />
      </div>
    </section>

    <section :if={@remarks != []} id={"#{@id}-notes"}>
      <h3 class="mb-1 font-semibold text-gray-900 dark:text-gray-100">Worth a look afterwards</h3>
      <ul class="list-disc space-y-1 pl-5">
        <li :for={remark <- @remarks}>{remark}</li>
      </ul>
    </section>

    <.changes
      id={"#{@id}-incoming"}
      title="Comes in from the pipeline"
      none="Nothing: the draft says the same already."
      items={@preview.incoming}
      opened={@opened}
      target={@target}
    />
    <.changes
      id={"#{@id}-kept"}
      title="Stays as you made it in the draft"
      none="Nothing: the draft says what the pipeline says."
      items={@preview.kept}
      opened={@opened}
      target={@target}
    />
    """
  end

  defp times(1), do: "once"
  defp times(count), do: "#{count} times"

  defp places(1), do: "One thing was"
  defp places(count), do: "#{count} things were"

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :none, :string, required: true
  attr :items, :list, required: true
  attr :opened, :any, required: true
  attr :target, :any, required: true

  # The key a row toggles by carries the list's id: one item can be in both.
  defp changes(assigns) do
    assigns =
      update(assigns, :items, fn items, %{id: id} ->
        Enum.map(items, &%{&1 | key: "#{id}:#{&1.key}"})
      end)

    ~H"""
    <section id={@id}>
      <h3 class="mb-1 font-semibold text-gray-900 dark:text-gray-100">{@title}</h3>
      <p :if={@items == []} class="text-gray-500 dark:text-gray-400">{@none}</p>
      <ol :if={@items != []} class="divide-y divide-gray-100 dark:divide-gray-700">
        <EditingPanels.change_row
          :for={item <- @items}
          item={item}
          participants={[]}
          open?={MapSet.member?(@opened, item.key)}
          target={@target}
          id_prefix={@id}
        />
      </ol>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :conflict, :map, required: true
  attr :target, :any, required: true

  defp both(assigns) do
    ~H"""
    <div id={@id} data-both={@conflict.key} class="alternera-card p-4">
      <h4 id={"#{@id}-about"} class="mb-2 font-medium text-gray-900 dark:text-gray-100">
        {about(@conflict)}
      </h4>
      <div class="grid gap-3 md:grid-cols-2">
        <div
          :for={{side, title} <- [theirs: "In the pipeline", mine: "In the draft"]}
          id={"#{@id}-#{side}"}
          class="min-w-0"
        >
          <p class="mb-1 text-xs font-medium text-gray-500 dark:text-gray-400">{title}</p>
          <.version conflict={@conflict} side={side} />
        </div>
      </div>
      <div
        role="radiogroup"
        aria-labelledby={"#{@id}-about"}
        class="alternera-segmented mt-3"
        id={"#{@id}-choice"}
      >
        <button
          :for={choice <- choices(@conflict)}
          type="button"
          role="radio"
          id={"#{@id}-#{choice}-pick"}
          aria-checked={to_string(@conflict.pick == choice)}
          class="alternera-segment px-3"
          phx-click="pick"
          phx-value-key={@conflict.key}
          phx-value-side={choice}
          phx-target={@target}
        >
          {choice_label(choice)}
        </button>
      </div>
    </div>
    """
  end

  defp choices(%{choices: choices}), do: Enum.filter([:theirs, :mine, :both], &(&1 in choices))

  defp choice_label(:theirs), do: "Use the pipeline's"
  defp choice_label(:mine), do: "Keep the draft's"
  defp choice_label(:both), do: "Keep both"

  # ── one version of what both changed ────────────────────────────────────

  attr :conflict, :map, required: true
  attr :side, :atom, required: true

  defp version(%{conflict: %{kind: :removed} = conflict, side: side} = assigns) do
    assigns =
      assign(assigns,
        removed?: conflict.removed_by == side,
        inside: Enum.reject(conflict.inside, &(&1 == conflict.name)),
        changes: %{"step" => change(conflict.base, conflict[side])}
      )

    ~H"""
    <p :if={@removed?}>Removed.</p>
    <div :if={not @removed?} class="space-y-2">
      <.changed_inside :if={@inside != []} names={@inside} />
      <VersionDiff.version_changes changes={@changes} header={false} max_height="max-h-64" />
    </div>
    """
  end

  defp version(%{conflict: %{kind: :moved}} = assigns) do
    ~H"""
    <p>Moved to {EditingPanels.place(@conflict[@side])}.</p>
    """
  end

  defp version(%{conflict: %{kind: :renamed}} = assigns) do
    ~H"""
    <p>Renamed to <code class="font-mono">{@conflict[@side]}</code>.</p>
    """
  end

  defp version(%{conflict: %{kind: kind}} = assigns) when kind in [:order, :implementation] do
    ~H"""
    <ol class="list-decimal space-y-0.5 pl-5">
      <li :for={step <- List.wrap(@conflict[@side])}>
        <code class="font-mono">{step_name(step)}</code>
      </li>
    </ol>
    """
  end

  defp version(%{conflict: %{fields: [_ | _]} = conflict, side: side} = assigns) do
    changes =
      for field <- conflict.fields, field[side] != field.base, into: %{} do
        {EditingPanels.field_label(field.field), change(field.base, field[side])}
      end

    # A loop with its own steps on this side: the choice is about them too.
    inside = if conflict.holder == side, do: conflict.inside, else: []
    assigns = assign(assigns, changes: changes, inside: inside)

    ~H"""
    <div class="space-y-2">
      <.changed_inside :if={@inside != []} names={@inside} />
      <VersionDiff.version_changes
        :if={@inside == [] or @changes != %{}}
        changes={@changes}
        max_height="max-h-64"
      />
    </div>
    """
  end

  defp version(%{conflict: conflict, side: side} = assigns) do
    assigns =
      assign(assigns,
        gone?: is_nil(conflict[side]),
        changes: %{"value" => change(conflict.base, conflict[side])}
      )

    ~H"""
    <p :if={@gone?}>Removed.</p>
    <VersionDiff.version_changes
      :if={not @gone?}
      changes={@changes}
      header={false}
      max_height="max-h-64"
    />
    """
  end

  attr :names, :list, required: true

  defp changed_inside(assigns) do
    ~H"""
    <p>Changed inside it: {Enum.map_join(@names, ", ", &EditingPanels.place/1)}</p>
    """
  end

  # A value not there stays nil, which the diff says as "(none)".
  defp change(from, to) do
    values = EditingPanels.diff_values(%{from: from, to: to})
    %{from: from && values.from, to: to && values.to}
  end

  defp step_name(%{"id" => id}), do: id
  defp step_name(other), do: to_string(other)

  defp about(%{kind: :setting, name: name}), do: EditingPanels.meta_label(name)
  defp about(%{kind: :label, name: name}), do: "Label #{name}"
  defp about(%{kind: :parameter, name: name}), do: "Input #{name}"
  defp about(%{kind: :context, name: name}), do: "Context name #{name}"
  defp about(%{kind: :match}), do: "Match conditions"
  defp about(%{kind: :implementation}), do: "Implementation"
  defp about(%{kind: :moved, name: name}), do: "Where #{EditingPanels.place(name)} stands"
  defp about(%{kind: :renamed, name: name}), do: "The name of step #{name}"
  defp about(%{kind: :order, name: "parameters"}), do: "The order of the inputs"
  defp about(%{kind: :order, name: "context"}), do: "The order of the context names"
  defp about(%{kind: :order, name: name}), do: "The order in #{EditingPanels.place(name)}"

  defp about(%{name: name}) do
    if String.contains?(name, "/"), do: EditingPanels.place(name), else: "Step #{name}"
  end

  # ── what to look at afterwards ──────────────────────────────────────────

  defp remarks(preview) do
    renumbered =
      for {old, new} <- Enum.sort(preview.renumbered) do
        "The draft's step #{old} is named #{new} from now on: the pipeline has another step " <>
          "named #{old}."
      end

    renumbered ++ Enum.map(preview.notes, &remark/1)
  end

  defp remark(%{kind: :same_place} = note) do
    "Both added steps at the same place in #{EditingPanels.place(note.list)}. The pipeline's " <>
      "come first (#{Enum.join(note.theirs, ", ")}), then the draft's " <>
      "(#{Enum.join(note.mine, ", ")})."
  end

  defp remark(%{kind: :missing_step} = note),
    do: "#{Enum.join(note.readers, ", ")} uses step #{note.step}, which is not there any more."

  defp remark(%{kind: :left_read} = note) do
    "#{Enum.join(note.readers, ", ")} may still use the name #{note.step} for the step that is " <>
      "named #{note.now} now. Check it."
  end
end
