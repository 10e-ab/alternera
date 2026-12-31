defmodule AlterneraWeb.Live.Components.TaskDetails do
  @moduledoc """
  One task's page inside `Live.Components.TasksPanel`, opened from its
  title in the list: what to do, its **Steps**, **Comments
  and activity**, and a card of its properties
  (who, due, state, priority, estimate, time, version, what it waits on
  and what waits on it). Every event goes to the panel (`target`), which
  saves through `Work.Tasks` and reads the task again.

  Someone who may not change the task (`can_edit` false: not its creator,
  its user, a tenant admin or a developer, nor a task for the assistant)
  reads it and
  comments; its fields are shown as text.
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.Intakes.Submissions
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers

  attr :id, :string, required: true
  attr :details, :map, required: true, doc: "`Work.Tasks.details/3`"

  attr :comes_from, :any,
    default: nil,
    doc: "`{name, href}` of what the task is on, where the page does not show it"

  attr :tasks, :list, required: true, doc: "the panel's tasks, for Waits on"
  attr :agent, :map, required: true
  attr :target, :any, required: true
  attr :can_edit, :boolean, required: true
  attr :can_delete, :boolean, required: true
  attr :current_user, :map, required: true
  attr :members, :list, required: true
  attr :people, :list, required: true
  attr :steps_added, :integer, default: 0, doc: "how many the reader added: each empties the box"
  attr :finishing, :string, default: nil
  attr :reminded, :string, default: nil
  attr :state_pill, :any, required: true, doc: "{colour, words}"
  attr :time, :string, required: true
  attr :can_link, :boolean, default: false, doc: "may link pipeline revisions to the task"

  attr :pipeline_choices, :list,
    default: nil,
    doc: "the pipelines to link a revision of, once the form is opened"

  def task_details(assigns) do
    assigns = assign(assigns, :task, assigns.details.task)

    ~H"""
    <div id={@id} class="alternera-task-details" data-task={@task.id}>
      <%!-- The heading is a card like the rest, so the task's first box
           lines up with the page's side navigation. --%>
      <header class="alternera-card p-4 mb-4" id={"#{@id}-head"}>
        <button
          type="button"
          id={"#{@id}-back"}
          class="alternera-link-btn text-sm mb-2"
          phx-click="close_task"
          phx-target={@target}
        >
          <.icon name="hero-arrow-left" class="w-3.5 h-3.5" /> All tasks
        </button>

        <div class="flex flex-wrap items-start gap-3">
          <div class="min-w-0 grow basis-72">
            <h2 class="text-xl font-semibold text-gray-900 dark:text-white" id={"#{@id}-title"}>
              {@task.title}
              <.alternera_badge
                :if={@task.request_version}
                color="gray"
                id={"#{@id}-version"}
                class="ml-1 align-middle"
                title="The version of the request this task brings what was built up to"
              >
                For version {@task.request_version}
              </.alternera_badge>
            </h2>
            <p class="text-sm text-gray-500 dark:text-gray-300 mt-1">
              {added_line(@task)}
              <span :if={@comes_from} class="block">
                <.link
                  id={"#{@id}-comes-from"}
                  navigate={elem(@comes_from, 1)}
                  class="alternera-link"
                >
                  {elem(@comes_from, 0)}
                </.link>
              </span>
            </p>
          </div>
          <%!-- The state and the actions on one centred line, so the pill
             sits level with the buttons beside it. --%>
          <div class="flex flex-wrap items-center gap-3" id={"#{@id}-head-actions"}>
            <% {colour, words} = @state_pill %>
            <.alternera_badge color={colour} id={"#{@id}-state"}>{words}</.alternera_badge>
            <.header_actions
              id={@id}
              task={@task}
              target={@target}
              current_user={@current_user}
              finishing={@finishing}
              reminded={@reminded}
            />
          </div>
        </div>
      </header>

      <div class="alternera-task-grid">
        <div class="space-y-4 min-w-0">
          <.what_to_do
            id={@id}
            task={@task}
            target={@target}
            can_edit={@can_edit}
            zone={TimezoneHelpers.user_timezone(@current_user)}
          />
          <.steps
            id={@id}
            task={@task}
            target={@target}
            can_edit={@can_edit}
            added={@steps_added}
          />
          <.pipeline_changes
            id={@id}
            ranges={@details.pipelines}
            target={@target}
            can_link={@can_link}
            choices={@pipeline_choices}
            zone={TimezoneHelpers.user_timezone(@current_user)}
          />
          <.activity
            id={@id}
            task={@task}
            thread={@details.thread}
            target={@target}
            zone={TimezoneHelpers.user_timezone(@current_user)}
          />
        </div>

        <.properties
          id={@id}
          task={@task}
          details={@details}
          tasks={@tasks}
          target={@target}
          can_edit={@can_edit}
          can_delete={@can_delete}
          current_user={@current_user}
          members={@members}
          people={@people}
          time={@time}
        />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :map, required: true
  attr :finishing, :string, default: nil
  attr :reminded, :string, default: nil

  defp header_actions(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <%= if @finishing == @task.id do %>
        <form
          id={"#{@id}-finish"}
          class="inline-flex items-center gap-2"
          data-keep-typed
          phx-submit="finished"
          phx-target={@target}
        >
          <input type="hidden" name="task" value={@task.id} />
          <input
            name="minutes"
            class="alternera-input-sm w-28"
            inputmode="numeric"
            placeholder="Minutes"
            aria-label="Minutes it took you"
          />
          <button type="submit" class="alternera-btn alternera-btn-primary alternera-btn-sm">
            Done
          </button>
          <button
            type="button"
            class="alternera-link-btn"
            phx-click="cancel_finish"
            phx-target={@target}
          >
            Cancel
          </button>
        </form>
      <% else %>
        <span :if={@reminded == @task.id} class="alternera-page-note">Reminded</span>
        <button
          :if={remindable?(@task, @current_user) and @reminded != @task.id}
          type="button"
          id={"#{@id}-remind"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="remind"
          phx-value-task={@task.id}
          phx-target={@target}
        >
          Remind
        </button>
        <button
          :if={@task.state != :done}
          type="button"
          id={"#{@id}-give"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="give"
          phx-value-task={@task.id}
          phx-target={@target}
        >
          {if @task.for_assistant and @task.state != :not_started,
            do: "Open the assistant's work",
            else: "Give to the assistant"}
        </button>
        <button
          :if={@task.state != :done and not @task.for_assistant}
          type="button"
          id={"#{@id}-done"}
          class="alternera-btn alternera-btn-primary alternera-btn-sm"
          phx-click="finish"
          phx-value-task={@task.id}
          phx-target={@target}
        >
          Done…
        </button>
        <button
          :if={@task.state == :done}
          type="button"
          id={"#{@id}-reopen"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          phx-click="reopen"
          phx-value-task={@task.id}
          phx-target={@target}
        >
          Open again
        </button>
      <% end %>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :target, :any, required: true
  attr :can_edit, :boolean, required: true
  attr :zone, :string, required: true

  defp what_to_do(assigns) do
    ~H"""
    <section class="alternera-card p-4" id={"#{@id}-what"}>
      <h3 class="text-sm font-semibold mb-2">What to do</h3>
      <form
        :if={@can_edit}
        id={"#{@id}-text-form"}
        phx-change="save_task"
        phx-target={@target}
        class="space-y-2"
      >
        <label class="sr-only" for={"#{@id}-title-input"}>Title</label>
        <input
          id={"#{@id}-title-input"}
          name="task[title]"
          value={@task.title}
          class="alternera-input-sm w-full font-medium"
          phx-debounce="blur"
          required
        />
        <%!-- Markdown, shown rendered; the editor's textarea is the form's
             task[notes], posted once when the writing ends. The id carries
             the task's, so another task gets a fresh editor. --%>
        <RecordPage.prose_field
          id={"#{@id}-notes-#{@task.id}"}
          name="task[notes]"
          value={@task.notes}
          label="More about it"
          empty="More about it: what to do, where, for whom"
          shown_class="alternera-task-text"
        />
      </form>
      <div
        :if={not @can_edit and @task.notes}
        id={"#{@id}-notes"}
        class="alternera-task-text alternera-md"
      >
        {AlterneraWeb.Markdown.prose(@task.notes)}
      </div>
      <p :if={not @can_edit and is_nil(@task.notes)} class="alternera-page-note">
        Nothing more is written about it.
      </p>
      <%!-- A record, not a field: the assistant's own account of the work,
           written when it finished. Set apart from the editable text above
           by its frame, the made colour's stripe and its byline, and it
           has no edit control. --%>
      <figure :if={@task.result} class="alternera-record mt-4" id={"#{@id}-result"}>
        <figcaption class="alternera-record-head">
          <.icon name="hero-check-badge" class="alternera-record-icon" />
          <span class="alternera-record-title">The assistant's report</span>
          <span class="alternera-record-by" id={"#{@id}-result-by"}>
            Written when it finished the task{if @task.done_at,
              do: " · " <> Calendar.strftime(local(@task.done_at, @zone), "%-d %b %H:%M")}
          </span>
        </figcaption>
        <div class="alternera-task-text alternera-md" id={"#{@id}-result-text"}>
          {AlterneraWeb.Markdown.prose(@task.result)}
        </div>
        <p class="alternera-record-foot">
          <.icon name="hero-lock-closed" class="size-3.5 shrink-0" />
          <span>Kept as written; add to it in a comment.</span>
        </p>
      </figure>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :ranges, :list, required: true, doc: "`Work.PipelineChanges.for_task/2`"
  attr :target, :any, required: true
  attr :can_link, :boolean, required: true
  attr :choices, :list, default: nil
  attr :zone, :string, required: true, doc: "the reader's time zone"

  # The pipeline revisions saved for the task, one row per pipeline: the
  # range, and Compare, which opens the pipeline's History comparing the
  # revision before the task's first with its last (`compare=a,b`, the
  # Workbench tab or the flow page). A tenant admin or a developer
  # links one more.
  defp pipeline_changes(assigns) do
    ~H"""
    <section
      :if={@ranges != [] or @can_link}
      class="alternera-card p-4"
      id={"#{@id}-pipelines"}
    >
      <h3 class="text-sm font-semibold mb-2">Pipeline changes</h3>
      <p :if={@ranges == []} class="alternera-page-note" id={"#{@id}-pipelines-empty"}>
        No pipeline was saved for this task. A save is linked by itself while the task is working.
      </p>
      <table :if={@ranges != []} class="alternera-table alternera-table-compact text-sm">
        <thead>
          <tr>
            <th>Pipeline</th>
            <th>Revisions</th>
            <th>Saved</th>
            <th></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={range <- @ranges} id={"#{@id}-pipeline-#{range.pipeline_id}"}>
            <td class="min-w-0">
              <.item_link
                :if={range.pipeline}
                item={FlowComponents.workbench_key(range.pipeline_id)}
                class="alternera-open-link"
                title="Open the pipeline as it is now"
              >
                {range.pipeline.name}
              </.item_link>
              <span :if={is_nil(range.pipeline)}>A pipeline you cannot see</span>
              <span
                :if={Enum.any?(range.links, &(&1.how == :by_hand))}
                class="block text-xs text-gray-500 dark:text-gray-400"
              >
                Linked by hand
              </span>
            </td>
            <td class="tabular-nums whitespace-nowrap">{range_words(range)}</td>
            <td
              class="tabular-nums whitespace-nowrap"
              title="When the newest of these revisions was saved"
            >
              {Calendar.strftime(local(range.saved_at, @zone), "%-d %b %H:%M")}
            </td>
            <td class="text-right">
              <.item_link
                :if={range.pipeline}
                id={"#{@id}-pipeline-#{range.pipeline_id}-compare"}
                item={compare_key(range)}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                title={compare_title(range)}
              >
                {if range.from > 0, do: "Compare", else: "Open"}
              </.item_link>
            </td>
          </tr>
        </tbody>
      </table>
      <%= cond do %>
        <% not @can_link -> %>
        <% is_nil(@choices) -> %>
          <button
            type="button"
            class="alternera-link-btn mt-2"
            id={"#{@id}-pipelines-add"}
            phx-click="choose_pipeline_change"
            phx-target={@target}
          >
            Add a pipeline change
          </button>
        <% true -> %>
          <form
            id={"#{@id}-pipelines-form"}
            data-keep-typed
            phx-submit="add_pipeline_change"
            phx-target={@target}
            class="mt-3 space-y-2"
          >
            <label class="block text-xs text-gray-500 dark:text-gray-400">
              Pipeline
              <select name="pipeline_id" class="alternera-input-sm mt-1 block w-full" required>
                <option value="">Pick a pipeline…</option>
                <option :for={{name, id} <- @choices} value={id}>{name}</option>
              </select>
            </label>
            <div class="flex flex-wrap items-end gap-2">
              <label class="text-xs text-gray-500 dark:text-gray-400">
                From revision
                <input
                  type="number"
                  name="from"
                  min="1"
                  class="alternera-input-sm mt-1 block w-24"
                  required
                />
              </label>
              <label class="text-xs text-gray-500 dark:text-gray-400">
                To revision
                <input type="number" name="to" min="1" class="alternera-input-sm mt-1 block w-24" />
              </label>
              <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-sm">
                Link
              </button>
              <button
                type="button"
                id={"#{@id}-pipelines-cancel"}
                class="alternera-btn alternera-btn-outline alternera-btn-sm"
                phx-click="cancel_pipeline_change"
                phx-target={@target}
              >
                Cancel
              </button>
            </div>
          </form>
      <% end %>
    </section>
    """
  end

  defp range_words(%{from: 0, to: to}), do: "Created · 1 → #{to}"
  defp range_words(%{from: from, to: to}), do: "#{from} → #{to}"

  defp compare_title(%{from: 0, to: to}),
    do: "Open the pipeline's History: the task created it, up to revision #{to}"

  defp compare_title(%{from: from, to: to}),
    do: "Open the pipeline's History comparing revision #{from} with #{to}"

  defp compare_key(%{from: 0} = range),
    do: FlowComponents.workbench_key(range.pipeline_id, nil, tab: :history)

  defp compare_key(range),
    do: "pipeline-flow:#{range.pipeline_id}?compare=#{range.from},#{range.to}"

  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :target, :any, required: true
  attr :can_edit, :boolean, required: true
  attr :added, :integer, required: true

  defp steps(assigns) do
    assigns = assign(assigns, :done, Enum.count(assigns.task.steps, & &1["done"]))

    ~H"""
    <section class="alternera-card p-4" id={"#{@id}-steps"}>
      <h3 class="text-sm font-semibold mb-2">
        Steps
        <span :if={@task.steps != []} class="font-normal text-gray-500 dark:text-gray-300 ml-1">
          {@done} of {length(@task.steps)}
        </span>
      </h3>
      <p :if={@task.steps == []} class="alternera-page-note mb-2">
        No steps yet: break the task into the things to do.
      </p>
      <ul class="space-y-1.5 text-sm">
        <li
          :for={{line, index} <- Enum.with_index(@task.steps)}
          id={"#{@id}-step-#{index}"}
          class="flex items-start gap-2 group"
        >
          <input
            type="checkbox"
            id={"#{@id}-step-#{index}-box"}
            class="alternera-check mt-0.5"
            checked={line["done"]}
            disabled={not @can_edit}
            phx-click="toggle_step"
            phx-value-index={index}
            phx-target={@target}
          />
          <label
            for={"#{@id}-step-#{index}-box"}
            class={["grow", line["done"] && "line-through text-gray-500 dark:text-gray-400"]}
          >
            {line["text"]}
          </label>
          <button
            :if={@can_edit}
            type="button"
            class="alternera-icon-btn"
            aria-label={"Remove #{line["text"]}"}
            phx-click="drop_step"
            phx-value-index={index}
            phx-target={@target}
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </li>
      </ul>
      <form
        :if={@can_edit}
        id={"#{@id}-add-step"}
        class="flex gap-2 mt-3"
        data-keep-typed
        phx-submit="add_step"
        phx-target={@target}
      >
        <label class="sr-only" for={"#{@id}-add-step-text"}>A step to add</label>
        <input
          id={"#{@id}-add-step-text"}
          name="step[text]"
          data-typed-round={@added}
          class="alternera-input-sm grow"
          placeholder="Add a step, such as: Ask the ERP team for a test tenant"
          maxlength="500"
        />
        <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-sm">
          Add
        </button>
      </form>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :target, :any, required: true

  attr :thread, :list, required: true, doc: "`Work.Tasks.details/3`'s thread"
  attr :zone, :string, required: true, doc: "the reader's time zone"

  defp activity(assigns) do
    assigns =
      assign(assigns,
        replies: Enum.group_by(assigns.thread, & &1.parent_id),
        home: Tasks.home(assigns.task)
      )

    ~H"""
    <section class="alternera-card p-4" id={"#{@id}-activity"}>
      <h3 class="text-sm font-semibold mb-1">Comments and activity</h3>
      <p :if={@home} class="alternera-page-note mb-2" id={"#{@id}-activity-where"}>
        Comments are part of the {home_words(@home)} conversation, marked with this task.
      </p>
      <ol class="space-y-2 text-sm">
        <li
          :for={entry <- Map.get(@replies, nil, [])}
          id={"task-entry-#{entry.id}"}
          data-kind={entry.kind}
        >
          <.entry_line entry={entry} zone={@zone} />
          <%= if entry.kind == :comment do %>
            <ol
              :if={Map.has_key?(@replies, entry.id)}
              class="alternera-task-replies mt-2 space-y-2"
            >
              <li :for={reply <- @replies[entry.id]} id={"task-entry-#{reply.id}"} data-kind="reply">
                <.entry_line entry={reply} zone={@zone} />
              </li>
            </ol>
            <button
              type="button"
              id={"reply-#{entry.id}"}
              class="alternera-link-btn text-xs mt-1"
              phx-click={
                JS.show(to: "#reply-form-#{entry.id}")
                |> JS.hide()
                |> JS.dispatch("prose:focus", to: "#reply-body-#{entry.id}")
              }
            >
              Reply
            </button>
            <form
              id={"reply-form-#{entry.id}"}
              class="hidden alternera-task-replies mt-2"
              phx-submit={
                JS.hide(to: "#reply-form-#{entry.id}")
                |> JS.push("comment", target: @target)
                |> JS.show(to: "#reply-#{entry.id}")
              }
            >
              <input type="hidden" name="comment[reply_to]" value={entry.id} />
              <RecordPage.prose_field
                id={"reply-body-#{entry.id}"}
                name="comment[text]"
                label={"Reply to #{entry.author_name || "the comment"}"}
                empty="Write a reply"
                composer
                send="replies"
              />
              <div class="flex items-center gap-2 mt-1">
                <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-xs">
                  Reply
                </button>
                <button
                  type="button"
                  class="alternera-link-btn text-xs"
                  phx-click={
                    JS.hide(to: "#reply-form-#{entry.id}") |> JS.show(to: "#reply-#{entry.id}")
                  }
                >
                  Cancel
                </button>
              </div>
            </form>
          <% end %>
        </li>
      </ol>
      <form id={"#{@id}-comment"} class="mt-3" phx-submit="comment" phx-target={@target}>
        <RecordPage.prose_field
          id={"#{@id}-comment-body"}
          name="comment[text]"
          label="A comment"
          empty={comment_placeholder(@task)}
          composer
          send="comments"
        />
        <button
          type="submit"
          id={"#{@id}-comment-send"}
          class="alternera-btn alternera-btn-secondary alternera-btn-sm mt-2"
        >
          Comment
        </button>
      </form>
    </section>
    """
  end

  attr :entry, :map, required: true
  attr :zone, :string, required: true

  defp entry_line(assigns) do
    ~H"""
    <b>{@entry.author_name || "Someone"}</b>
    <span :if={@entry.kind != :comment}>{@entry.text}</span>
    <span class="text-gray-500 dark:text-gray-300 whitespace-nowrap">
      · {Calendar.strftime(local(@entry.at, @zone), "%-d %b %H:%M")}
    </span>
    <div
      :if={@entry.kind == :comment}
      class="alternera-task-text alternera-md mt-0.5"
      id={"task-entry-text-#{@entry.id}"}
    >
      {AlterneraWeb.Markdown.prose(@entry.text)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :task, :map, required: true
  attr :details, :map, required: true
  attr :tasks, :list, required: true
  attr :target, :any, required: true
  attr :can_edit, :boolean, required: true
  attr :can_delete, :boolean, required: true
  attr :current_user, :map, required: true
  attr :members, :list, required: true
  attr :people, :list, required: true
  attr :time, :string, required: true

  defp properties(assigns) do
    waiting_ids = MapSet.new(assigns.task.waits_on_ids)

    assigns =
      assign(
        assigns,
        :candidates,
        Enum.reject(assigns.tasks, &(&1.id == assigns.task.id or &1.id in waiting_ids))
      )

    ~H"""
    <aside class="alternera-card p-4 self-start text-sm" id={"#{@id}-properties"}>
      <form
        :if={@can_edit}
        id={"#{@id}-properties-form"}
        phx-change="save_task"
        phx-target={@target}
        class="space-y-3"
      >
        <div>
          <label class="block text-xs font-medium mb-1" for={"#{@id}-who"}>Who</label>
          <select id={"#{@id}-who"} name="task[who]" class="alternera-input-sm w-full">
            <.who_options
              task={@task}
              current_user={@current_user}
              members={@members}
              people={@people}
            />
          </select>
        </div>
        <div>
          <label class="block text-xs font-medium mb-1" for={"#{@id}-due"}>Due</label>
          <input
            id={"#{@id}-due"}
            type="date"
            name="task[due_on]"
            value={@task.due_on}
            class="alternera-input-sm w-full"
          />
        </div>
        <div class="grid grid-cols-2 gap-2">
          <div>
            <label class="block text-xs font-medium mb-1" for={"#{@id}-priority"}>Priority</label>
            <select id={"#{@id}-priority"} name="task[priority]" class="alternera-input-sm w-full">
              <option
                :for={priority <- Alternera.Work.Task.priorities()}
                value={priority}
                selected={priority == @task.priority}
              >
                {priority_label(priority)}
              </option>
            </select>
          </div>
          <div>
            <label class="block text-xs font-medium mb-1" for={"#{@id}-estimate"}>Estimate</label>
            <input
              id={"#{@id}-estimate"}
              name="task[estimate]"
              value={@task.estimate_minutes && Tasks.say_minutes(@task.estimate_minutes)}
              class="alternera-input-sm w-full"
              placeholder="1 h 30 min"
              phx-debounce="blur"
            />
          </div>
        </div>
      </form>

      <.alternera_detail_list layout="rows" class={@can_edit && "mt-3"}>
        <:item :if={not @can_edit} label="Who">{Tasks.who_name(@task) |> capitalize()}</:item>
        <:item :if={not @can_edit} label="Due">{due_text(@task.due_on)}</:item>
        <:item :if={not @can_edit} label="Priority">{priority_label(@task.priority)}</:item>
        <:item :if={not @can_edit} label="Estimate">
          {if @task.estimate_minutes, do: Tasks.say_minutes(@task.estimate_minutes), else: "None"}
        </:item>
        <:item label="Time spent">{@time}</:item>
        <:item :if={@task.request_version} label="For version">
          Version {@task.request_version}
        </:item>
      </.alternera_detail_list>

      <div class="mt-4" id={"#{@id}-waits-on"}>
        <h3 class="text-xs font-medium mb-1">Waits on</h3>
        <p :if={@details.waits_on == []} class="alternera-page-note">Nothing</p>
        <ul class="space-y-1">
          <li :for={other <- @details.waits_on} class="flex items-start gap-1">
            <.task_link task={other} target={@target} />
            <button
              :if={@can_edit}
              type="button"
              class="alternera-icon-btn"
              aria-label={"No longer wait on #{other.title}"}
              phx-click="drop_wait"
              phx-value-id={other.id}
              phx-target={@target}
            >
              <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
            </button>
          </li>
        </ul>
        <form
          :if={@can_edit and @candidates != []}
          id={"#{@id}-add-wait"}
          phx-change="add_wait"
          phx-target={@target}
          class="mt-1"
        >
          <label class="sr-only" for={"#{@id}-add-wait-id"}>Add a task it waits on</label>
          <select id={"#{@id}-add-wait-id"} name="wait[id]" class="alternera-input-xs w-full">
            <option value="">Add a task it waits on…</option>
            <option :for={other <- @candidates} value={other.id}>{other.title}</option>
          </select>
        </form>
      </div>

      <div class="mt-4" id={"#{@id}-blocks"}>
        <h3 class="text-xs font-medium mb-1">Blocks</h3>
        <p :if={@details.blocks == []} class="alternera-page-note">Nothing waits on it</p>
        <ul class="space-y-1">
          <li :for={other <- @details.blocks}><.task_link task={other} target={@target} /></li>
        </ul>
      </div>

      <button
        :if={@can_delete}
        type="button"
        id={"#{@id}-delete"}
        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs mt-5"
        phx-click="delete"
        phx-value-task={@task.id}
        phx-target={@target}
        data-confirm={"Delete the task #{@task.title}?"}
      >
        Delete the task
      </button>
    </aside>
    """
  end

  attr :task, :map, required: true
  attr :target, :any, required: true

  defp task_link(assigns) do
    ~H"""
    <button
      type="button"
      class={["alternera-link text-left", @task.state == :done && "line-through"]}
      phx-click="open_task"
      phx-value-task={@task.id}
      phx-target={@target}
    >
      {@task.title}
    </button>
    """
  end

  attr :task, :map, default: nil
  attr :current_user, :map, required: true
  attr :members, :list, required: true
  attr :people, :list, required: true

  @doc "The options of a Who select: me, the assistant, nobody, people who log in, people without a login."
  def who_options(assigns) do
    assigns = assign(assigns, :chosen, chosen(assigns.task, assigns.current_user))

    ~H"""
    <option value={"user:#{@current_user.id}"} selected={@chosen == "user:#{@current_user.id}"}>
      Me
    </option>
    <option value="assistant" selected={@chosen == "assistant"}>The assistant</option>
    <option value="" selected={@chosen == ""}>Nobody yet</option>
    <optgroup :if={@members != []} label="People who log in">
      <option
        :for={member <- @members}
        :if={member.id != @current_user.id}
        value={"user:#{member.id}"}
        selected={@chosen == "user:#{member.id}"}
      >
        {member.name}
      </option>
    </optgroup>
    <optgroup :if={@people != []} label="People without a login">
      <option
        :for={person <- @people}
        :if={is_nil(person.user_id)}
        value={"person:#{person.id}"}
        selected={@chosen == "person:#{person.id}"}
      >
        {person.name}
      </option>
    </optgroup>
    """
  end

  # A new task starts as the actor's own.
  defp chosen(nil, user), do: "user:#{user.id}"
  defp chosen(%{for_assistant: true}, _user), do: "assistant"
  defp chosen(%{assignee_user_id: id}, _user) when is_binary(id), do: "user:#{id}"
  defp chosen(%{assignee_person_id: id}, _user) when is_binary(id), do: "person:#{id}"
  defp chosen(_task, _user), do: ""

  defp added_line(task) do
    [
      where(task),
      task.created_by && "added by #{Submissions.user_name(task.created_by)}",
      "on " <> Calendar.strftime(task.inserted_at, "%-d %b %Y")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp where(%{intake: %{title: _}}), do: "Task on this request"
  defp where(%{alert: %{number: number}}), do: "Task from alert ALR-#{number}"
  defp where(%{system: %{name: name}}), do: "Task on #{name}"
  defp where(_task), do: "Task"

  defp remindable?(task, user),
    do:
      task.state != :done and task.assignee_user_id != user.id and
        (is_binary(task.assignee_person_id) or is_binary(task.assignee_user_id))

  # When something happened, in the reader's own time zone.
  defp local(at, zone) do
    case DateTime.shift_zone(at, zone) do
      {:ok, local} ->
        local

      {:error, error} ->
        Logger.warning("Task page: time zone #{inspect(zone)} not usable: #{inspect(error)}")
        at
    end
  end

  defp home_words({:intake, _id}), do: "request's"
  defp home_words({:system, _id}), do: "system's"

  defp comment_placeholder(task) do
    case Tasks.who_name(task) do
      who when who in ["the assistant", "nobody yet"] -> "Write a comment"
      who -> "Write a comment; #{who} is told"
    end
  end

  @doc "A priority in words."
  def priority_label(:low), do: "Low"
  def priority_label(:normal), do: "Normal"
  def priority_label(:high), do: "High"

  defp due_text(nil), do: "No date"
  defp due_text(date), do: Calendar.strftime(date, "%-d %b %Y")

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalize(text), do: text
end
