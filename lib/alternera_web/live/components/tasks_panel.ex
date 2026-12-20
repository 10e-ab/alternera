defmodule AlterneraWeb.Live.Components.TasksPanel do
  @moduledoc """
  One task list for people and for the assistant (plan 072 phase 5,
  `builder-page.html`): the Tasks view of Work, the Work tab of a request,
  and the Tasks tab of a system and a person.

  `scope` picks the tasks: `:all` (Work), `{:intake, id}`, `{:system, id}`
  (the system's own tasks and those of the requests that name it)
  or `{:person, id, user_id}` (given to the person or to their login). `layout` picks the columns: `:list` (Task, Comes
  from, Due, State) grouped as Yours, The assistant's and Other people's,
  `:request` (Task, Who, State, Time) in one table, or `:subject` (Task,
  Who, Comes from, Due, State) in one table, a system's Tasks tab. With `mine` the
  list keeps the actor's own tasks and the assistant's ones they added.

  **Done** asks the minutes the task took, which are recorded as the
  person's time. **Give to the assistant** opens a fresh assistant
  conversation with the task's brief (`Work.Tasks.brief/1`); the assistant
  starts and finishes the task itself, and its time is read from that
  conversation. After a change the panel sends its LiveView
  `{:tasks_changed, scope}`.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Conversations.Threads
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Work.Tasks
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       tasks: [],
       agent: %{},
       adding: false,
       finishing: nil,
       error: nil,
       mine: false,
       layout: :list,
       find: "",
       members: [],
       people: [],
       reminded: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    {:ok, socket |> assign(assigns) |> load()}
  end

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user, scope: scope} = socket.assigns

    filters =
      case scope do
        {:intake, id} -> %{intake_id: id}
        {:system, id} -> %{about_system: id}
        {:person, id, user_id} -> %{person: {id, user_id}}
        :all -> %{}
      end

    case Tasks.list(tenant_id, user, filters) do
      {:ok, tasks} ->
        tasks = tasks |> keep_mine(socket.assigns.mine, user) |> found(socket.assigns.find)
        assign(socket, tasks: tasks, agent: Tasks.agent_minutes(tenant_id, tasks))

      {:error, error} ->
        Logger.error("Tasks: failed to list #{inspect(scope)} in #{tenant_id}: #{inspect(error)}")
        assign(socket, tasks: [], agent: %{}, error: "The tasks could not be read.")
    end
  end

  defp keep_mine(tasks, false, _user), do: tasks

  defp keep_mine(tasks, true, user),
    do:
      Enum.filter(
        tasks,
        &(&1.assignee_user_id == user.id or (&1.for_assistant and &1.created_by_id == user.id))
      )

  defp found(tasks, ""), do: tasks

  defp found(tasks, text) do
    words = String.downcase(text)

    Enum.filter(tasks, fn task ->
      [task.title, task.intake && task.intake.title, task.system && task.system.name]
      |> Enum.reject(&is_nil/1)
      |> Enum.any?(&String.contains?(String.downcase(&1), words))
    end)
  end

  # ---- Events -------------------------------------------------------------

  @impl true
  def handle_event("open_add", _params, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    people =
      case People.list(tenant_id, user) do
        {:ok, people} ->
          people

        {:error, error} ->
          Logger.error("Tasks: failed to list people of #{tenant_id}: #{inspect(error)}")
          []
      end

    {:noreply,
     assign(socket, adding: true, members: Submissions.members(tenant_id), people: people)}
  end

  def handle_event("cancel_add", _params, socket),
    do: {:noreply, assign(socket, adding: false, error: nil)}

  def handle_event("add", %{"task" => params}, socket) do
    %{tenant_id: tenant_id, current_user: user, scope: scope} = socket.assigns

    attrs =
      params
      |> who()
      |> Map.merge(%{
        title: params["title"],
        notes: blank(params["notes"]),
        due_on: date(params["due_on"])
      })
      |> Map.merge(from(scope))

    case Tasks.add(tenant_id, user, attrs) do
      {:ok, task} ->
        changed(socket)
        socket = socket |> assign(adding: false, error: nil) |> load()

        {:noreply,
         if(task.for_assistant and params["start"] == "true",
           do: give(socket, task),
           else: socket
         )}

      {:error, error} ->
        Logger.error("Tasks: failed to add a task in #{tenant_id}: #{inspect(error)}")

        {:noreply,
         assign(socket, :error, "The task was not added: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("finish", %{"task" => id}, socket),
    do: {:noreply, assign(socket, :finishing, id)}

  def handle_event("cancel_finish", _params, socket),
    do: {:noreply, assign(socket, :finishing, nil)}

  def handle_event("finished", %{"task" => id, "minutes" => minutes}, socket) do
    with %{} = task <- find(socket, id),
         {:ok, _task} <- Tasks.finish(task, socket.assigns.current_user, minutes(minutes)) do
      changed(socket)
      {:noreply, socket |> assign(finishing: nil, error: nil) |> load()}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Tasks: failed to finish #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not marked done: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("reopen", %{"task" => id}, socket) do
    with %{} = task <- find(socket, id),
         {:ok, _task} <- Tasks.set_state(task, socket.assigns.current_user, :not_started) do
      changed(socket)
      {:noreply, load(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Tasks: failed to open #{id} again: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not opened again: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("give", %{"task" => id}, socket) do
    case find(socket, id) do
      %{for_assistant: true} = task ->
        {:noreply, give(socket, task)}

      %{} = task ->
        case Tasks.edit(task, socket.assigns.current_user, %{for_assistant: true}) do
          {:ok, task} ->
            changed(socket)
            {:noreply, socket |> load() |> give(task)}

          {:error, error} ->
            Logger.error("Tasks: failed to give #{id} to the assistant: #{inspect(error)}")

            {:noreply,
             assign(socket, :error, "Not given to the assistant: " <> ErrorMessage.human(error))}
        end

      nil ->
        {:noreply, socket}
    end
  end

  # A reminder goes into the conversation of the person the task is given
  # to (someone in People, or the People entry of a login).
  def handle_event("remind", %{"task" => id}, socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    with %{} = task <- find(socket, id),
         {:ok, person_id} <- person_of(tenant_id, user, task),
         {:ok, _} <-
           Threads.add_message(tenant_id, user, {:person, person_id}, %{
             kind: :note,
             body:
               "A reminder about the task \"#{task.title}\"" <>
                 if(task.due_on,
                   do: ", due #{Calendar.strftime(task.due_on, "%-d %b")}.",
                   else: "."
                 )
           }) do
      {:noreply, assign(socket, error: nil, reminded: id)}
    else
      nil ->
        {:noreply, socket}

      {:error, :no_person} ->
        {:noreply, assign(socket, :error, "There is nobody in People to remind for this task.")}

      {:error, error} ->
        Logger.error("Tasks: failed to remind about #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "No reminder sent: " <> ErrorMessage.human(error))}
    end
  end

  def handle_event("delete", %{"task" => id}, socket) do
    with %{} = task <- find(socket, id),
         :ok <- Tasks.delete(task, socket.assigns.current_user) do
      changed(socket)
      {:noreply, load(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Tasks: failed to delete #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not deleted: " <> ErrorMessage.human(error))}
    end
  end

  defp person_of(_tenant_id, _user, %{assignee_person_id: id}) when is_binary(id), do: {:ok, id}

  defp person_of(tenant_id, user, %{assignee_user_id: user_id}) when is_binary(user_id) do
    case People.list(tenant_id, user) do
      {:ok, people} ->
        case Enum.find(people, &(&1.user_id == user_id)) do
          nil -> {:error, :no_person}
          person -> {:ok, person.id}
        end

      error ->
        error
    end
  end

  defp person_of(_tenant_id, _user, _task), do: {:error, :no_person}

  defp give(socket, task),
    do: push_event(socket, "alternera:ask-assistant-now", %{text: Tasks.brief(task), fresh: true})

  defp find(socket, id), do: Enum.find(socket.assigns.tasks, &(&1.id == id))

  defp changed(socket), do: send(self(), {:tasks_changed, socket.assigns.scope})

  defp from({:intake, id}), do: %{intake_id: id}
  defp from({:system, id}), do: %{system_id: id}
  defp from(_scope), do: %{}

  # "me", "assistant", "user:<id>", "person:<id>", "" (nobody yet)
  defp who(%{"start" => "true"}), do: %{for_assistant: true}
  defp who(%{"who" => "assistant"}), do: %{for_assistant: true}
  defp who(%{"who" => "user:" <> id}), do: %{assignee_user_id: id}
  defp who(%{"who" => "person:" <> id}), do: %{assignee_person_id: id}
  defp who(_params), do: %{}

  defp blank(nil), do: nil
  defp blank(text), do: if(String.trim(text) == "", do: nil, else: text)

  defp date(text) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp date(_none), do: nil

  defp minutes(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end

  defp minutes(_none), do: nil

  # ---- For the template ---------------------------------------------------

  defp groups(tasks, user) do
    [
      {"Yours", Enum.filter(tasks, &(&1.assignee_user_id == user.id))},
      {"The assistant's", Enum.filter(tasks, & &1.for_assistant)},
      {"Other people's",
       Enum.reject(tasks, &(&1.assignee_user_id == user.id or &1.for_assistant))}
    ]
    |> Enum.reject(fn {_label, tasks} -> tasks == [] end)
  end

  defp comes_from(%{intake: %{title: title}}), do: "Request: " <> title

  defp comes_from(%{alert: %{number: number}, system: %{name: name}}),
    do: "Alert ALR-#{number} on #{name}"

  defp comes_from(%{system: %{name: name}}), do: "System: " <> name
  defp comes_from(_task), do: "-"

  defp comes_from_href(tenant_query, %{intake_id: id}) when is_binary(id),
    do: SystemsComponents.href(tenant_query, "/requests/#{id}", %{"tab" => "work"})

  defp comes_from_href(tenant_query, %{alert: %{number: number}}),
    do: SystemsComponents.href(tenant_query, "/alerts/ALR-#{number}")

  defp comes_from_href(tenant_query, %{system_id: id}) when is_binary(id),
    do: SystemsComponents.href(tenant_query, "/systems/#{id}", %{"tab" => "tasks"})

  defp comes_from_href(_tenant_query, _task), do: nil

  defp who_name(%{for_assistant: true}), do: "The assistant"
  defp who_name(%{assignee_user: %{} = user}), do: Submissions.user_name(user)
  defp who_name(%{assignee_person: %{name: name}}), do: name
  defp who_name(_task), do: "Nobody yet"

  # Whose picture a task shows: the person's, or a member's name on its
  # colour; none for the assistant or nobody.
  defp who_picture(%{for_assistant: true}), do: nil
  defp who_picture(%{assignee_person: %{name: _} = person}), do: person
  defp who_picture(%{assignee_user: %{} = user}), do: %{name: Submissions.user_name(user)}
  defp who_picture(_task), do: nil

  defp due(%{due_on: nil}), do: "No date"

  defp due(%{due_on: date, state: state}) do
    text = Calendar.strftime(date, "%-d %b")

    if state != :done and Date.compare(date, Date.utc_today()) == :lt,
      do: text <> " · late",
      else: text
  end

  # {colour, words}; orange marks what is late or waits on someone.
  defp state_pill(task, agent) do
    late? =
      task.due_on && task.state != :done && Date.compare(task.due_on, Date.utc_today()) == :lt

    case task.state do
      _ when late? ->
        {"orange", "Late"}

      :done ->
        {"sky", "Done"}

      :waiting when task.for_assistant ->
        {"amber", "Waiting for an answer"}

      :waiting ->
        {"amber", "Waiting"}

      :working when task.for_assistant ->
        {"blue", "Working · #{Tasks.say_minutes(Map.get(agent, task.id, 0))} so far"}

      :working ->
        {"blue", "Working"}

      :not_started ->
        {"gray", "Not started"}
    end
  end

  defp time(task, agent) do
    agent_minutes = Map.get(agent, task.id, 0)
    people = Tasks.person_minutes(task)

    [
      agent_minutes > 0 && "#{Tasks.say_minutes(agent_minutes)} agent",
      people > 0 && Tasks.say_minutes(people)
    ]
    |> Enum.filter(& &1)
    |> case do
      [] -> "-"
      parts -> Enum.join(parts, " · ")
    end
  end

  defp mine?(task, user), do: task.assignee_user_id == user.id

  # A task set on the system whose tab this is, not from a request or alert.
  defp own_task?(%{intake_id: nil, alert_id: nil, system_id: id}, {:system, id}), do: true
  defp own_task?(_task, _scope), do: false

  attr :task, :map, required: true

  defp task_who(assigns) do
    ~H"""
    <span class="inline-flex items-center">
      <.alternera_avatar
        for={who_picture(@task)}
        shape={:round}
        text={if @task.for_assistant, do: "AI", else: "?"}
      />
      {who_name(@task)}
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="alternera-tasks">
      <.callout :if={@error} kind={:error} id={"#{@id}-error"} class="mb-3">{@error}</.callout>

      <p :if={@tasks == [] and not @adding} class="alternera-page-note mb-3" id={"#{@id}-empty"}>
        No tasks yet. A task can be given to someone, or to the assistant, which works from {if match?(
                                                                                                  {:intake,
                                                                                                   _},
                                                                                                  @scope
                                                                                                ),
                                                                                                do:
                                                                                                  "this request",
                                                                                                else:
                                                                                                  "where the task comes from"}.
      </p>

      <div :if={@tasks != []} class="alternera-card" style="overflow-x:auto">
        <table class="alternera-table" id={"#{@id}-table"}>
          <thead :if={@layout == :request}>
            <tr>
              <th>Task</th><th>Who</th><th>State</th><th>Time</th><th></th>
            </tr>
          </thead>
          <thead :if={@layout == :list}>
            <tr>
              <th>Task</th><th>Comes from</th><th>Due</th><th>State</th><th></th>
            </tr>
          </thead>
          <thead :if={@layout == :subject}>
            <tr>
              <th>Task</th><th>Who</th><th>Comes from</th><th>Due</th><th>State</th><th></th>
            </tr>
          </thead>
          <tbody>
            <%= for {label, tasks} <- if(@layout == :list, do: groups(@tasks, @current_user), else: [{nil, @tasks}]) do %>
              <tr :if={label} class="alternera-row-group">
                <td colspan="6">{label}</td>
              </tr>
              <tr :for={task <- tasks} id={"task-#{task.id}"} data-state={task.state}>
                <td style="min-width:14rem">
                  <b>{task.title}</b>
                  <span
                    :if={
                      @layout == :list and not task.for_assistant and not mine?(task, @current_user)
                    }
                    class="ml-2 inline-flex items-center"
                  >
                    <.alternera_avatar for={who_picture(task)} shape={:round} />{who_name(task)}
                  </span>
                  <small :if={task.result} class="block alternera-page-note">{task.result}</small>
                </td>
                <td :if={@layout == :subject}>
                  <.task_who task={task} />
                </td>
                <td :if={@layout == :subject and own_task?(task, @scope)}>This system</td>
                <td :if={@layout == :list or (@layout == :subject and not own_task?(task, @scope))}>
                  <% href = comes_from_href(@tenant_query, task) %>
                  <.link :if={href} navigate={href} class="alternera-link">{comes_from(task)}</.link>
                  <span :if={is_nil(href)}>{comes_from(task)}</span>
                </td>
                <td :if={@layout in [:list, :subject]}>{due(task)}</td>
                <td :if={@layout == :request}>
                  <.task_who task={task} />
                </td>
                <td>
                  <% {colour, words} = state_pill(task, @agent) %>
                  <span class={"alternera-pill alternera-pill-#{colour}"}>{words}</span>
                </td>
                <td :if={@layout == :request} class="whitespace-nowrap">{time(task, @agent)}</td>
                <td class="text-right whitespace-nowrap">
                  <%= cond do %>
                    <% @finishing == task.id -> %>
                      <form
                        id={"finish-#{task.id}"}
                        class="inline-flex items-center gap-2"
                        phx-submit="finished"
                        phx-target={@myself}
                      >
                        <input type="hidden" name="task" value={task.id} />
                        <input
                          name="minutes"
                          class="alternera-input-xs w-20"
                          inputmode="numeric"
                          placeholder="Minutes"
                          aria-label="Minutes it took you"
                        />
                        <button
                          type="submit"
                          class="alternera-btn alternera-btn-primary alternera-btn-xs"
                        >Done</button>
                        <button
                          type="button"
                          class="alternera-link-btn"
                          phx-click="cancel_finish"
                          phx-target={@myself}
                        >
                          Cancel
                        </button>
                      </form>
                    <% task.state == :done -> %>
                      <button
                        type="button"
                        id={"reopen-#{task.id}"}
                        class="alternera-link-btn"
                        phx-click="reopen"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        Open again
                      </button>
                    <% task.for_assistant -> %>
                      <button
                        type="button"
                        id={"give-#{task.id}"}
                        class="alternera-btn alternera-btn-outline alternera-btn-xs"
                        phx-click="give"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        {if task.state == :not_started, do: "Give to the assistant", else: "Open"}
                      </button>
                    <% not mine?(task, @current_user) and (task.assignee_person_id || task.assignee_user_id) -> %>
                      <span :if={@reminded == task.id} class="alternera-page-note mr-2">Reminded</span>
                      <button
                        :if={@reminded != task.id}
                        type="button"
                        id={"remind-#{task.id}"}
                        class="alternera-btn alternera-btn-outline alternera-btn-xs"
                        phx-click="remind"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        Remind
                      </button>
                    <% true -> %>
                      <button
                        type="button"
                        id={"done-#{task.id}"}
                        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
                        phx-click="finish"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        Done
                      </button>
                  <% end %>
                  <button
                    :if={@can_admin or task.created_by_id == @current_user.id}
                    type="button"
                    class="alternera-icon-btn ml-1"
                    aria-label={"Delete #{task.title}"}
                    phx-click="delete"
                    phx-value-task={task.id}
                    phx-target={@myself}
                    data-confirm={"Delete the task #{task.title}?"}
                  >
                    <.icon name="hero-trash" class="h-4 w-4" />
                  </button>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <form
        :if={@adding}
        id={"#{@id}-add-form"}
        class="alternera-card p-4 mt-3 alternera-task-form"
        phx-submit="add"
        phx-target={@myself}
      >
        <label class="block text-sm font-medium mb-1" for={"#{@id}-title"}>What to do</label>
        <input id={"#{@id}-title"} name="task[title]" class="alternera-input w-full" required />
        <label class="block text-sm font-medium mt-3 mb-1" for={"#{@id}-notes"}>More about it</label>
        <textarea id={"#{@id}-notes"} name="task[notes]" rows="2" class="alternera-input w-full"></textarea>
        <div class="flex flex-wrap gap-3 mt-3">
          <div>
            <label class="block text-sm font-medium mb-1" for={"#{@id}-who"}>Who does it</label>
            <select id={"#{@id}-who"} name="task[who]" class="alternera-input-sm">
              <option value={"user:#{@current_user.id}"}>Me</option>
              <option value="assistant">The assistant</option>
              <option value="">Nobody yet</option>
              <optgroup :if={@members != []} label="People who log in">
                <option
                  :for={member <- @members}
                  :if={member.id != @current_user.id}
                  value={"user:#{member.id}"}
                >
                  {member.name}
                </option>
              </optgroup>
              <optgroup :if={@people != []} label="People without a login">
                <option
                  :for={person <- @people}
                  :if={is_nil(person.user_id)}
                  value={"person:#{person.id}"}
                >
                  {person.name}
                </option>
              </optgroup>
            </select>
          </div>
          <div>
            <label class="block text-sm font-medium mb-1" for={"#{@id}-due"}>Due</label>
            <input id={"#{@id}-due"} type="date" name="task[due_on]" class="alternera-input-sm" />
          </div>
        </div>
        <div class="flex items-center gap-2 mt-4">
          <button
            type="submit"
            id={"#{@id}-save"}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Add the task
          </button>
          <button
            type="submit"
            name="task[start]"
            value="true"
            id={"#{@id}-save-and-give"}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Add and give to the assistant
          </button>
          <button type="button" class="alternera-link-btn" phx-click="cancel_add" phx-target={@myself}>
            Cancel
          </button>
        </div>
        <p class="alternera-page-note mt-2">
          The assistant works from {if match?({:intake, _}, @scope),
            do: "this request: its flows, answers, example and files",
            else: "what the task says"}, and its time is recorded on the task.
        </p>
      </form>

      <button
        :if={not @adding}
        type="button"
        id={"#{@id}-add"}
        class="alternera-btn alternera-btn-secondary alternera-btn-sm mt-3"
        phx-click="open_add"
        phx-target={@myself}
      >
        Add a task
      </button>
    </div>
    """
  end
end
