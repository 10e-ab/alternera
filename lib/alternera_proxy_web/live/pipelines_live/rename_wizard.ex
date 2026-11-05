defmodule AlterneraProxyWeb.PipelinesLive.RenameWizard do
  @moduledoc """
  The save-time wizard for a renamed name (`docs/user/pipelines.md`,
  *Renaming parameters, context and stores*): when a save renames an input
  parameter other pipelines pass in their Call and For each steps, an
  inner parameter the pipelines inside fill, a context name the pipelines
  inside read, or a store other pipelines use, Save asks, one affected
  pipeline at a time, whether to update it too. What stays as it is either
  way (the values kept under a store's old name) is said above the steps.

  Both editors open it from their Save, the flow page's canvas
  (`FlowEditing.save/2`, the state's `rename_wizard`) and the Parallel
  editor (`PipelinesLive.Editor`, the `:rename_wizard` assign). It is plain
  state and a function component rather than a LiveComponent, because the
  canvas is a state machine of pure functions (`FlowEvents.handle/4`) whose
  host is a LiveView or a Workbench item: each host keeps the wizard in its
  state, sends it the events `events/0` names (`event/2`) and draws
  `wizard/1`.

  `prepare/3` reads the session's draft and the stored pipeline, finds the
  names the draft renames and builds the plan (`RenamePlan.for_session/3`);
  no affected pipeline, no wizard, and the save goes through as before.
  Each step shows the pipeline, the steps whose names change (what each
  does with the name, old and new), what the plan leaves as it is or is not
  sure of (a script's `pipeline.call`, a match that only overlaps the
  wrapper's), and, when someone has the
  pipeline open with unsaved edits, a box, ticked, to carry the rename
  into their draft. **Yes** and **No** answer and go on; after the last
  pipeline the summary saves. **Save only this pipeline** on every step
  saves the edited pipeline alone.

  At the final save the host calls `final/2`: the plan is built again, and
  a pipeline that moved since the wizard showed it sends the wizard back
  to that pipeline with a notice instead of saving. The writes go to
  `Session.commit/3` as `with:` (`Editing.RenameApply`), so the edited
  pipeline and every Yes are saved in one transaction. A refused write
  rolls everything back; `failed/2` shows which pipeline refused and why,
  and offers to save without it.
  """

  use Phoenix.Component

  require Logger

  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_modal: 1]
  import AlterneraProxyWeb.CoreComponents, only: [icon: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]

  alias AlterneraProxy.Editing.RenameApply
  alias AlterneraProxy.Editing.RenamePlan

  @events ~w(rename_wizard_answer rename_wizard_carry rename_wizard_back rename_wizard_go
             rename_wizard_cancel rename_wizard_save rename_wizard_save_only rename_wizard_without)

  @typedoc "The wizard's state, nil when closed."
  @type t :: %{
          pipeline: map(),
          changes: [RenamePlan.change()],
          notes: [String.t()],
          items: [RenamePlan.item()],
          index: non_neg_integer(),
          choices: %{String.t() => RenameApply.choice()},
          notice: String.t() | nil,
          failure: %{key: String.t(), name: String.t(), message: String.t()} | nil,
          close?: boolean()
        }

  @doc "The events the wizard's buttons send, for the host to route to `event/2`."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc """
  The wizard for saving the draft of `session` (an editing session's pid),
  as `actor`: `:none` when the save renames nothing another pipeline uses
  (save as before), `{:open, wizard}`, or `{:error, message}` when the plan
  could not be read (logged).
  """
  @spec prepare(pid(), String.t(), term()) :: :none | {:open, t()} | {:error, String.t()}
  def prepare(session, tenant_id, actor) do
    case RenamePlan.for_session(session, tenant_id, actor) do
      {:ok, edited, changes, items} ->
        {:open, new(edited, changes, items, RenamePlan.general_notes(edited, changes))}

      other ->
        other
    end
  end

  defp new(edited, changes, items, notes) do
    %{
      pipeline: edited,
      changes: changes,
      notes: notes,
      items: items,
      index: 0,
      choices: Map.new(items, &{RenameApply.key(&1), %{update?: nil, carry?: true}}),
      notice: nil,
      failure: nil,
      close?: false
    }
  end

  @doc """
  The wizard after one of its `events/0`: `{:ok, wizard}`, or what the host
  is to do: `:cancel` (close, nothing saved), `:save_only` (save the edited
  pipeline alone), `:save` (the final save, through `final/2`).
  """
  @spec event(t(), String.t(), map()) :: {:ok, t()} | :cancel | :save_only | :save
  def event(wizard, "rename_wizard_answer", %{"answer" => answer}) when answer in ~w(yes no) do
    wizard
    |> put_choice(current_key(wizard), :update?, answer == "yes")
    |> Map.update!(:index, &min(&1 + 1, length(wizard.items)))
    |> Map.put(:notice, nil)
    |> ok()
  end

  def event(wizard, "rename_wizard_carry", _params) do
    key = current_key(wizard)
    ok(put_choice(wizard, key, :carry?, not wizard.choices[key].carry?))
  end

  def event(wizard, "rename_wizard_back", _params),
    do: ok(%{wizard | index: max(wizard.index - 1, 0), notice: nil})

  def event(wizard, "rename_wizard_go", %{"index" => index}) do
    case Integer.parse(to_string(index)) do
      {at, ""} when at >= 0 -> ok(%{wizard | index: min(at, length(wizard.items)), notice: nil})
      _bad -> ok(wizard)
    end
  end

  def event(wizard, "rename_wizard_without", _params) do
    case wizard.failure do
      %{key: key} ->
        ok(%{
          put_choice(wizard, key, :update?, false)
          | failure: nil,
            index: length(wizard.items)
        })

      nil ->
        ok(wizard)
    end
  end

  def event(_wizard, "rename_wizard_cancel", _params), do: :cancel
  def event(_wizard, "rename_wizard_save_only", _params), do: :save_only
  def event(%{failure: nil} = wizard, "rename_wizard_save", _params), do: final_or_stay(wizard)
  def event(wizard, "rename_wizard_save", _params), do: ok(wizard)

  def event(wizard, event, params) do
    Logger.warning("Rename wizard ignored #{event}: #{inspect(params)}")
    ok(wizard)
  end

  # Save only once every pipeline is answered: the summary is the last step.
  defp final_or_stay(wizard) do
    case Enum.find_index(wizard.items, &(choice(wizard, &1).update? == nil)) do
      nil -> :save
      at -> ok(%{wizard | index: at, notice: "Answer Yes or No for this pipeline first."})
    end
  end

  defp ok(wizard), do: {:ok, wizard}

  defp put_choice(wizard, nil, _field, _value), do: wizard

  defp put_choice(wizard, key, field, value),
    do: update_in(wizard, [:choices, key], &Map.put(&1, field, value))

  defp current_key(%{items: items, index: index}) do
    case Enum.at(items, index) do
      nil -> nil
      item -> RenameApply.key(item)
    end
  end

  defp choice(wizard, item), do: Map.fetch!(wizard.choices, RenameApply.key(item))

  @doc """
  The writes for the final save, as `actor`: the plan is built
  again, and `{:ok, writes}` when nothing the person said Yes to moved since
  the wizard showed it; `{:moved, wizard}` with the wizard back on the first
  pipeline that moved, its new plan shown and its answer asked again;
  `{:error, message}` when the plan could not be read.
  """
  @spec final(t(), term()) ::
          {:ok, [(-> {:ok, term()} | {:error, term()})]} | {:moved, t()} | {:error, String.t()}
  def final(wizard, actor) do
    case RenamePlan.plan(wizard.pipeline, wizard.changes) do
      {:ok, fresh} ->
        case moved(wizard, fresh) do
          [] ->
            {:ok, writes(wizard, fresh, actor)}

          [first | _] = keys ->
            choices =
              Map.new(fresh, fn item ->
                key = RenameApply.key(item)
                old = Map.get(wizard.choices, key, %{update?: nil, carry?: true})
                {key, if(key in keys, do: %{old | update?: nil}, else: old)}
              end)

            index = Enum.find_index(fresh, &(RenameApply.key(&1) == first)) || 0

            {:moved,
             %{
               wizard
               | items: fresh,
                 choices: choices,
                 index: index,
                 notice: "This pipeline changed since the wizard showed it: look at it again."
             }}
        end

      {:error, _logged} ->
        {:error, "The pipelines this rename reaches could not be read."}
    end
  end

  # The keys of the items said Yes to whose stored version or draft is not
  # the one the wizard showed, and those that are new in the plan.
  defp moved(wizard, fresh) do
    shown = Map.new(wizard.items, &{RenameApply.key(&1), &1})

    for item <- fresh,
        key = RenameApply.key(item),
        before = Map.get(shown, key),
        before == nil or (choice(wizard, before).update? and moved?(before, item)),
        do: key
  end

  defp moved?(before, item) do
    not same_time?(before.updated_at, item.updated_at) or
      draft_rev(before) != draft_rev(item) or
      RenamePlan.count(before) != RenamePlan.count(item)
  end

  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(a, b), do: a == b

  defp draft_rev(%{draft: %{rev: rev}}), do: rev
  defp draft_rev(_item), do: nil

  defp writes(wizard, items, actor),
    do: RenameApply.rename_writes(items, wizard.choices, wizard.pipeline, wizard.changes, actor)

  @doc """
  The save's `info` (`Session.commit/3`) without the warnings its checks
  gave about a pipeline the same save updated: they ran on the edited
  pipeline before the others were written, and say a caller passes an old
  name, or an endpoint fills one, it no longer does. Without a wizard,
  `info` as it is.
  """
  @spec settled(t() | nil, map()) :: map()
  def settled(nil, info), do: info

  def settled(wizard, info),
    do: RenameApply.settled(info, wizard.items, wizard.choices, wizard.changes)

  @doc """
  The wizard after the final save refused the write at `index` of the
  writes (`{:with, index, reason}` of `Session.commit/3`): it names that
  pipeline and why, and offers to save without it.
  """
  @spec failed(t(), non_neg_integer(), term()) :: t()
  def failed(wizard, index, reason) do
    item = wizard.items |> Enum.filter(&(choice(wizard, &1).update? == true)) |> Enum.at(index)

    failure =
      case item do
        nil ->
          %{key: nil, name: "A pipeline", message: message(reason)}

        item ->
          %{key: RenameApply.key(item), name: item.name, message: message(reason)}
      end

    %{wizard | failure: failure, index: length(wizard.items)}
  end

  defp message({:pipeline, _id, error}), do: AlterneraProxy.ErrorMessage.human(error)
  defp message({:draft, _id, :gone}), do: "The draft is gone."

  defp message({:draft, _id, _error}),
    do: "The draft changed since the wizard read it. Save again to read it anew."

  defp message(other), do: AlterneraProxy.ErrorMessage.human(other)

  # -- drawing ------------------------------------------------------------------------

  attr :id, :string, required: true
  attr :wizard, :map, required: true
  attr :target, :any, default: nil

  @doc "The wizard's modal: one step per affected pipeline, then the summary."
  def wizard(assigns) do
    wizard = assigns.wizard
    item = Enum.at(wizard.items, wizard.index)

    assigns =
      assign(assigns,
        item: item,
        total: length(wizard.items),
        choice: item && choice(wizard, item),
        new_names: Map.new(wizard.changes, fn {kind, old, new} -> {{kind, old}, new} end),
        inputs?: Enum.all?(wizard.changes, &match?({:input, _old, _new}, &1)),
        one?: length(wizard.changes) == 1
      )

    ~H"""
    <.alternera_modal
      id={@id}
      title={title(@wizard.changes)}
      size="lg"
      on_cancel="rename_wizard_cancel"
      on_cancel_target={@target}
    >
      <:body>
        <p class="text-sm text-gray-600 dark:text-gray-300 mb-3">
          {pipelines_text(@total, @inputs?)}
          <span class="font-medium">{@wizard.pipeline.name}</span>{if @inputs?,
            do: ".",
            else: " renames."} Update each to {if @inputs?, do: "pass", else: "use"} the new {if @one?,
            do: "name",
            else: "names"}, or leave it on the old.
        </p>
        <nav
          id={"#{@id}-steps"}
          class="flex flex-wrap gap-1 mb-4"
          aria-label="Affected pipelines"
        >
          <button
            :for={{step, at} <- Enum.with_index(@wizard.items)}
            type="button"
            id={"#{@id}-go-#{at}"}
            phx-click="rename_wizard_go"
            phx-value-index={at}
            phx-target={@target}
            aria-current={at == @wizard.index && "step"}
            class={[
              "alternera-btn alternera-btn-xs",
              if(at == @wizard.index, do: "alternera-btn-primary", else: "alternera-btn-outline")
            ]}
          >
            {step.name}
            <span class="ml-1 opacity-80">
              {answer_text(Map.fetch!(@wizard.choices, RenameApply.key(step)).update?)}
            </span>
          </button>
          <button
            type="button"
            id={"#{@id}-go-summary"}
            phx-click="rename_wizard_go"
            phx-value-index={@total}
            phx-target={@target}
            aria-current={@wizard.index == @total && "step"}
            class={[
              "alternera-btn alternera-btn-xs",
              if(@wizard.index == @total, do: "alternera-btn-primary", else: "alternera-btn-outline")
            ]}
          >
            Summary
          </button>
        </nav>

        <.callout :if={@wizard.notice} kind={:warning} class="mb-3">{@wizard.notice}</.callout>
        <.callout :if={@wizard.notes != []} id={"#{@id}-general"} kind={:info} class="mb-3">
          <p :for={note <- @wizard.notes}>{note}</p>
        </.callout>

        <div :if={@item} id={"#{@id}-item"}>
          <h3 class="text-base font-semibold text-gray-900 dark:text-gray-100">
            {@item.name}
            <span class="ml-1 text-xs font-normal text-gray-500 dark:text-gray-400">
              {@wizard.index + 1} of {@total}
            </span>
          </h3>
          <p :if={@item.id == nil} class="text-sm text-gray-600 dark:text-gray-300 mt-1">
            This pipeline is not created yet: Yes updates its draft alone.
          </p>

          <.sites
            :if={@item.stored}
            id={"#{@id}-stored"}
            title="Saved pipeline"
            sites={@item.stored.sites}
            new_names={@new_names}
          />

          <div :if={@item.draft} id={"#{@id}-draft"} class="mt-3">
            <.sites
              id={"#{@id}-draft-sites"}
              title="Unsaved draft"
              sites={@item.draft.sites}
              new_names={@new_names}
            />
            <p class="text-sm text-gray-700 dark:text-gray-300 mt-2">
              <.icon name="hero-pencil-square" class="w-4 h-4 mr-1 align-text-bottom" />
              {draft_text(@item.draft)}
            </p>
            <label
              :if={@item.stored}
              class="mt-1 flex items-start gap-2 text-sm text-gray-800 dark:text-gray-200"
            >
              <input
                type="checkbox"
                id={"#{@id}-carry"}
                class="alternera-check mt-0.5"
                checked={@choice.carry?}
                phx-click="rename_wizard_carry"
                phx-target={@target}
              />
              <span>
                Carry the rename into the draft too. Without it, the draft's editor is asked to take the saved version or overwrite it.
              </span>
            </label>
          </div>

          <ul
            :if={@item.notes != []}
            id={"#{@id}-notes"}
            class="mt-3 list-disc pl-5 text-sm text-gray-700 dark:text-gray-300"
          >
            <li :for={note <- @item.notes}>{note}</li>
          </ul>

          <p class="mt-4 text-sm font-medium text-gray-900 dark:text-gray-100">
            Update this pipeline?
          </p>
        </div>

        <div :if={!@item} id={"#{@id}-summary"}>
          <.callout :if={@wizard.failure} kind={:error} class="mb-3">
            <:title>{@wizard.failure.name} refused the change</:title>
            {@wizard.failure.message} Nothing was saved.
          </.callout>
          <p class="text-sm text-gray-700 dark:text-gray-300">
            Save writes this pipeline and every pipeline answered Yes together, or none of them.
          </p>
          <ul class="mt-2 space-y-1 text-sm">
            <li :for={step <- @wizard.items} class="flex items-center gap-2">
              <span class="font-medium text-gray-900 dark:text-gray-100">{step.name}</span>
              <span class="text-gray-600 dark:text-gray-300">
                {summary_text(step, Map.fetch!(@wizard.choices, RenameApply.key(step)))}
              </span>
            </li>
          </ul>
        </div>
      </:body>
      <:actions>
        <button
          type="button"
          id={"#{@id}-save-only"}
          phx-click="rename_wizard_save_only"
          phx-target={@target}
          class="alternera-btn alternera-btn-outline"
        >
          Save only this pipeline
        </button>
        <button
          :if={@wizard.index > 0}
          type="button"
          id={"#{@id}-back"}
          phx-click="rename_wizard_back"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary"
        >
          Back
        </button>
        <%= if @item do %>
          <button
            type="button"
            id={"#{@id}-no"}
            phx-click="rename_wizard_answer"
            phx-value-answer="no"
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary"
          >
            No
          </button>
          <button
            type="button"
            id={"#{@id}-yes"}
            phx-click="rename_wizard_answer"
            phx-value-answer="yes"
            phx-target={@target}
            class="alternera-btn alternera-btn-primary"
          >
            Yes
          </button>
        <% else %>
          <button
            :if={@wizard.failure && @wizard.failure.key}
            type="button"
            id={"#{@id}-without"}
            phx-click="rename_wizard_without"
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary"
          >
            Save without {@wizard.failure.name}
          </button>
          <button
            :if={!@wizard.failure}
            type="button"
            id={"#{@id}-save"}
            phx-click="rename_wizard_save"
            phx-target={@target}
            class="alternera-btn alternera-btn-primary"
          >
            Save
          </button>
        <% end %>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :sites, :list, required: true
  attr :new_names, :map, required: true

  defp sites(assigns) do
    ~H"""
    <div id={@id} class="mt-3">
      <p class="text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400">
        {@title}
      </p>
      <table class="alternera-table alternera-table-compact text-sm mt-1">
        <thead>
          <tr>
            <th>Step</th>
            <th>Uses</th>
            <th>Becomes</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={site <- @sites}>
            <td class="font-mono">{site.node || "a step"}</td>
            <td>
              <span class="text-gray-600 dark:text-gray-300">{use_text(site)}</span>
              <span class="font-mono line-through decoration-gray-400">{site.name}</span>
            </td>
            <td class="font-mono">{Map.get(@new_names, {site.kind, site.name})}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # The modal's title: what the save renames, by kind.
  defp title(changes) do
    renamed =
      changes
      |> Enum.group_by(&elem(&1, 0), fn {_kind, old, new} -> "#{old} → #{new}" end)
      |> Enum.sort_by(fn {kind, _names} ->
        Enum.find_index([:input, :inner, :context, :store], &(&1 == kind))
      end)
      |> Enum.map_join("; ", fn {kind, names} ->
        "#{kind_text(kind, length(names))} #{Enum.join(names, ", ")}"
      end)

    "Renamed #{renamed}"
  end

  defp kind_text(:input, 1), do: "input"
  defp kind_text(:input, _many), do: "inputs"
  defp kind_text(:inner, 1), do: "inner parameter"
  defp kind_text(:inner, _many), do: "inner parameters"
  defp kind_text(:context, _count), do: "context"
  defp kind_text(:store, 1), do: "store"
  defp kind_text(:store, _many), do: "stores"

  # What a step does with the name: passes an input, fills an inner
  # parameter, reads or writes a context name.
  defp use_text(%{kind: :input}), do: "passes"
  defp use_text(%{kind: :inner}), do: "fills"
  defp use_text(%{role: :write}), do: "writes"
  defp use_text(%{role: :read}), do: "reads"
  defp use_text(_site), do: "uses"

  defp pipelines_text(1, true), do: "One pipeline calls"
  defp pipelines_text(count, true), do: "#{count} pipelines call"
  defp pipelines_text(1, false), do: "One pipeline uses what"
  defp pipelines_text(count, false), do: "#{count} pipelines use what"

  defp answer_text(true), do: "· Yes"
  defp answer_text(false), do: "· No"
  defp answer_text(nil), do: ""

  defp summary_text(%{stored: nil}, %{update?: true}), do: "its draft updated"

  defp summary_text(%{draft: %{}}, %{update?: true, carry?: true}),
    do: "updated, its draft too"

  defp summary_text(_item, %{update?: true}), do: "updated"
  defp summary_text(_item, %{update?: false}), do: "left on the old name"
  defp summary_text(_item, %{update?: nil}), do: "not answered yet"

  defp draft_text(%{editing: [_ | _] = names}),
    do:
      "#{Enum.join(names, ", ")} #{if length(names) == 1, do: "is", else: "are"} editing this pipeline."

  defp draft_text(%{last_editor: name}) when is_binary(name),
    do: "#{name} has unsaved changes to this pipeline."

  defp draft_text(_draft), do: "This pipeline has unsaved changes."
end
