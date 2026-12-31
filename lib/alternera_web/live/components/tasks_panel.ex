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
  Who, Comes from, Due, State) in one table, a system's Tasks tab. With
  `filters` (Work's, `WorkLive.Filter`) the list keeps the tasks they keep.

  **Done** asks the minutes the task took, which are recorded as the
  person's time. **Give to the assistant** opens a fresh assistant
  conversation with the task's brief (`Work.Tasks.brief/1`); the assistant
  starts and finishes the task itself, and its time is read from that
  conversation. After a change the panel sends its LiveView
  `{:tasks_changed, scope}`.

  A task's title opens its page in the panel (`Live.Components.TaskDetails`):
  its steps, the tasks it waits on, its comments and
  activity, and its properties, each saved as it changes. On a request the
  panel tells its LiveView `{:task_open, open?}`, which gives the page's
  width to the task.

  The open task lives in the address as `?task=<id>`: the host passes its
  current address as `uri` and the task its LiveView read from it as
  `open_task`. Opening or closing a task patches the address, so each is a
  step in the browser's history, and the panel follows `open_task` as it
  changes: Back closes a task, or opens the one before it. Without a
  `uri` it opens and closes in place.

  `can_admin` is whether the reader may change, link and delete a task
  that is not theirs. `Work.Task` and `Work.PipelineChange` allow that to a
  tenant admin and a developer, so the hosts that know the developer pass
  `SystemsLive.Components.can_build?/3`; a host that passes only its admin
  gate shows a developer less than the policy allows, never more.
  """

  use AlterneraWeb, :live_component

  require Logger

  import AlterneraWeb.Live.Components.TaskDetails, only: [task_details: 1, who_options: 1]

  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Components.RecordPage
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.WorkLive.Filter, as: WorkFilter

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       tasks: [],
       agent: %{},
       adding: false,
       finishing: nil,
       error: nil,
       steps_added: 0,
       filters: nil,
       layout: :list,
       members: [],
       people: [],
       reminded: nil,
       pipeline_choices: nil,
       open: nil,
       open_task: nil,
       uri: nil,
       # A record page's Tasks tab: the list in one card under a Tasks
       # label with this help topic.
       boxed: false,
       intro_help: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    asked = Map.get(assigns, :open_task)
    asked_before = socket.assigns.open_task
    socket = socket |> assign(assigns) |> load()

    # The task named in the address (`?task=`: a click on a task, Back and
    # Forward, a comment's "On task" in a conversation) opens when it
    # changes, and closes when it is taken away.
    socket =
      cond do
        asked == asked_before -> load_open(socket)
        is_binary(asked) -> socket |> with_people() |> open(asked) |> tell_if_open()
        true -> close(socket)
      end

    {:ok, socket}
  end

  # The box a comment was written in (TaskDetails' activity): a reply's
  # under its comment, else the task's comment box.
  defp comment_box(_socket, reply_to) when is_binary(reply_to) and reply_to != "",
    do: "reply-body-#{reply_to}"

  defp comment_box(socket, _reply_to), do: "#{socket.assigns.id}-task-comment-body"

  defp tell_if_open(socket) do
    if socket.assigns.open, do: tell_open(socket, true)
    socket
  end

  defp parse_to(value, from) do
    case Integer.parse(value || "") do
      {to, ""} -> to
      _blank -> from
    end
  end

  # The tenant's pipelines by name, to link a revision of.
  defp pipeline_choices(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    Alternera.Pipelines.Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Enum.map(pipelines, &{&1.name, &1.id})

      {:error, error} ->
        Logger.error("Tasks: failed to read the pipelines of #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # The open task's page, read again after every change.
  defp load_open(%{assigns: %{open: nil}} = socket), do: socket

  defp load_open(%{assigns: %{open: %{task: %{id: id}}}} = socket), do: open(socket, id)

  defp open(socket, id) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case Tasks.details(tenant_id, user, id) do
      {:ok, nil} ->
        close(socket)

      {:ok, details} ->
        assign(socket, :open, details)

      {:error, error} ->
        Logger.error("Tasks: failed to read task #{id} in #{tenant_id}: #{inspect(error)}")
        assign(socket, :error, "The task could not be read.")
    end
  end

  defp close(socket) do
    if socket.assigns.open, do: tell_open(socket, false)
    assign(socket, :open, nil)
  end

  # A close the person asked for: the address loses its `task`, which
  # closes the task (`update/2`); in place when the host gave no address.
  defp close_in_address(%{assigns: %{uri: nil}} = socket), do: close(socket)

  defp close_in_address(%{assigns: %{uri: uri}} = socket) do
    if Map.has_key?(query(uri), "task"),
      do: socket |> close() |> push_patch(to: with_task(uri, nil)),
      else: close(socket)
  end

  @doc "The address `uri` (path and query) with its `task` set to `id`, or taken away for nil."
  def with_task(uri, id) do
    params =
      case id do
        nil -> Map.delete(query(uri), "task")
        id -> Map.put(query(uri), "task", id)
      end

    path = URI.parse(uri).path || "/"

    case URI.encode_query(params) do
      "" -> path
      encoded -> path <> "?" <> encoded
    end
  end

  defp query(uri), do: URI.decode_query(URI.parse(uri).query || "")

  defp tell_open(%{assigns: %{scope: {:intake, _id}}}, open?),
    do: send(self(), {:task_open, open?})

  defp tell_open(_socket, _open?), do: :ok

  defp refresh(socket), do: socket |> load() |> load_open()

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
        tasks = narrow(tasks, socket.assigns.filters, user)
        assign(socket, tasks: tasks, agent: Tasks.agent_minutes(tenant_id, tasks))

      {:error, error} ->
        Logger.error("Tasks: failed to list #{inspect(scope)} in #{tenant_id}: #{inspect(error)}")
        assign(socket, tasks: [], agent: %{}, error: "The tasks could not be read.")
    end
  end

  defp narrow(tasks, nil, _user), do: tasks
  defp narrow(tasks, filters, user), do: WorkFilter.keep_tasks(tasks, filters, user)

  # Whether Work's filter narrows beyond its default (your own tasks).
  defp filtered?(nil), do: false
  defp filtered?(filters), do: WorkFilter.count(filters) > 0

  # ---- Events -------------------------------------------------------------

  @impl true
  # Add a task under the list, or Work's New task: a task open in the panel
  # closes, so the form is there to write in.
  def handle_event("open_add", _params, socket),
    do:
      {:noreply,
       socket |> close_in_address() |> with_people() |> assign(adding: true, error: nil)}

  def handle_event("open_task", %{"task" => id}, socket) do
    socket = assign(socket, finishing: nil, error: nil)

    case socket.assigns.uri do
      nil ->
        socket = socket |> with_people() |> open(id)
        if socket.assigns.open, do: tell_open(socket, true)
        {:noreply, socket}

      uri ->
        {:noreply, push_patch(socket, to: with_task(uri, id))}
    end
  end

  def handle_event("close_task", _params, socket),
    do:
      {:noreply,
       socket |> close_in_address() |> assign(finishing: nil, error: nil, pipeline_choices: nil)}

  # A pipeline revision linked to the open task by hand
  # (`Work.PipelineChanges`): the form opened with the tenant's pipelines,
  # then each revision from `from` to `to` linked.
  def handle_event("choose_pipeline_change", _params, socket),
    do: {:noreply, assign(socket, :pipeline_choices, pipeline_choices(socket))}

  def handle_event("cancel_pipeline_change", _params, socket),
    do: {:noreply, assign(socket, :pipeline_choices, nil)}

  def handle_event("add_pipeline_change", %{"pipeline_id" => pipeline_id} = params, socket)
      when pipeline_id != "" do
    with %{task: task} <- socket.assigns.open,
         {from, ""} when from > 0 <- Integer.parse(params["from"] || ""),
         to = parse_to(params["to"], from),
         true <- to >= from and to - from < 200 do
      results =
        for revision <- from..to do
          PipelineChanges.link(
            task.tenant_id,
            %{task_id: task.id, pipeline_id: pipeline_id, revision: revision},
            socket.assigns.current_user
          )
        end

      changed(socket)
      socket = assign(socket, pipeline_choices: nil)

      if Enum.all?(results, &match?({:ok, _}, &1)),
        do: {:noreply, socket |> assign(error: nil) |> load_open()},
        else:
          {:noreply,
           socket |> load_open() |> assign(error: "Not every revision could be linked.")}
    else
      _invalid ->
        Logger.warning("Tasks: ignored a pipeline change with revisions #{inspect(params)}")

        {:noreply,
         assign(socket, error: "Give the revisions as numbers, the first not after the last.")}
    end
  end

  def handle_event("add_pipeline_change", _params, socket),
    do: {:noreply, assign(socket, error: "Pick a pipeline.")}

  def handle_event("save_task", %{"task" => params}, socket) do
    {:noreply, socket} = edit_open(socket, edits(params), "Not saved")

    if Tasks.parse_minutes(params["estimate"]) == :error do
      {:noreply,
       assign(socket, :error, "Write the estimate in minutes or hours, such as 90 or 1 h 30 min.")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_step", %{"index" => index}, socket) do
    lines =
      socket.assigns.open.task.steps
      |> List.update_at(
        String.to_integer(index),
        &Map.update(&1, "done", true, fn done -> !done end)
      )

    edit_open(socket, %{steps: lines}, "Not saved")
  end

  def handle_event("add_step", %{"step" => %{"text" => text}}, socket) do
    lines = socket.assigns.open.task.steps ++ [%{"text" => text, "done" => false}]
    {:noreply, socket} = edit_open(socket, %{steps: lines}, "The step was not added")

    {:noreply,
     if(socket.assigns.error, do: socket, else: update(socket, :steps_added, &(&1 + 1)))}
  end

  def handle_event("drop_step", %{"index" => index}, socket) do
    lines = List.delete_at(socket.assigns.open.task.steps, String.to_integer(index))
    edit_open(socket, %{steps: lines}, "The step was not removed")
  end

  def handle_event("add_wait", %{"wait" => %{"id" => ""}}, socket), do: {:noreply, socket}

  def handle_event("add_wait", %{"wait" => %{"id" => id}}, socket) do
    ids = socket.assigns.open.task.waits_on_ids ++ [id]
    edit_open(socket, %{waits_on_ids: ids}, "Not saved")
  end

  def handle_event("drop_wait", %{"id" => id}, socket) do
    ids = List.delete(socket.assigns.open.task.waits_on_ids, id)
    edit_open(socket, %{waits_on_ids: ids}, "Not saved")
  end

  def handle_event("comment", %{"comment" => %{"text" => text} = comment}, socket) do
    task = socket.assigns.open.task

    if String.trim(text) == "" do
      {:noreply, socket}
    else
      case Tasks.comment(task, socket.assigns.current_user, text, comment["reply_to"]) do
        {:ok, _entry} ->
          {:noreply,
           socket
           |> assign(:error, nil)
           |> load_open()
           |> push_event("prose-reset", %{id: comment_box(socket, comment["reply_to"]), value: ""})}

        {:error, error} ->
          Logger.error("Tasks: failed to comment on #{task.id}: #{inspect(error)}")

          {:noreply,
           assign(socket, :error, "The comment was not saved: " <> ErrorMessage.human(error))}
      end
    end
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
      {:noreply, socket |> assign(finishing: nil, error: nil) |> refresh()}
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
      {:noreply, refresh(socket)}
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
            {:noreply, socket |> refresh() |> give(task)}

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
  # to (`Work.Tasks.remind/2`).
  def handle_event("remind", %{"task" => id}, socket) do
    with %{} = task <- find(socket, id),
         :ok <- Tasks.remind(task, socket.assigns.current_user) do
      {:noreply, socket |> assign(error: nil, reminded: id) |> load_open()}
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
      socket = if open_id(socket) == id, do: close_in_address(socket), else: socket
      {:noreply, refresh(socket)}
    else
      nil ->
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Tasks: failed to delete #{id}: #{inspect(error)}")
        {:noreply, assign(socket, :error, "Not deleted: " <> ErrorMessage.human(error))}
    end
  end

  # A field the page sent, as the task's attribute; what was not sent is left.
  defp edits(params) do
    params
    |> Enum.flat_map(fn
      {"title", title} -> [title: title]
      {"notes", notes} -> [notes: blank(notes)]
      {"due_on", due} -> [due_on: date(due)]
      {"priority", priority} when priority in ~w(low normal high) -> [priority: priority]
      {"estimate", text} -> estimate(text)
      {"who", _who} -> Map.to_list(assignee(params))
      _other -> []
    end)
    |> Map.new()
  end

  defp estimate(text) do
    case Tasks.parse_minutes(text) do
      {:ok, minutes} -> [estimate_minutes: minutes]
      :error -> []
    end
  end

  # Who a task goes to from the Who select, every field set so that the
  # one chosen replaces the one before.
  defp assignee(params) do
    Map.merge(
      %{for_assistant: false, assignee_user_id: nil, assignee_person_id: nil},
      who(Map.delete(params, "start"))
    )
  end

  defp edit_open(socket, attrs, failed) do
    task = socket.assigns.open.task

    case Tasks.edit(task, socket.assigns.current_user, attrs) do
      {:ok, _task} ->
        changed(socket)
        {:noreply, socket |> assign(:error, nil) |> refresh()}

      {:error, error} ->
        Logger.error("Tasks: failed to change #{task.id}: #{inspect(error)}")

        {:noreply,
         socket |> assign(:error, failed <> ": " <> ErrorMessage.human(error)) |> refresh()}
    end
  end

  defp give(socket, task),
    do: push_event(socket, "alternera:ask-assistant-now", %{text: Tasks.brief(task), fresh: true})

  defp find(socket, id) do
    case socket.assigns.open do
      %{task: %{id: ^id} = task} -> task
      _ -> Enum.find(socket.assigns.tasks, &(&1.id == id))
    end
  end

  defp open_id(%{assigns: %{open: %{task: %{id: id}}}}), do: id
  defp open_id(_socket), do: nil

  defp with_people(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    people =
      case People.list(tenant_id, user) do
        {:ok, people} ->
          people

        {:error, error} ->
          Logger.error("Tasks: failed to list people of #{tenant_id}: #{inspect(error)}")
          []
      end

    assign(socket, members: Submissions.members(tenant_id, user), people: people)
  end

  defp can_edit?(task, user, can_admin),
    do:
      can_admin or task.for_assistant or task.created_by_id == user.id or
        task.assignee_user_id == user.id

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

  # The open task's way to what it is on: not on that request's or
  # system's own page.
  defp comes_from_link(_tenant_query, %{intake_id: id}, {:intake, id}), do: nil

  defp comes_from_link(tenant_query, task, scope) do
    href = comes_from_href(tenant_query, task)
    if href && not own_task?(task, scope), do: {comes_from(task), href}
  end

  @doc "Who does the task, in words."
  @spec who_name(map()) :: String.t()
  def who_name(%{for_assistant: true}), do: "The assistant"
  def who_name(%{assignee_user: %{} = user}), do: Submissions.user_name(user)
  def who_name(%{assignee_person: %{name: name}}), do: name
  def who_name(_task), do: "Nobody yet"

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

      <.task_details
        :if={@open}
        id={"#{@id}-task"}
        details={@open}
        comes_from={comes_from_link(@tenant_query, @open.task, @scope)}
        tasks={@tasks}
        agent={@agent}
        target={@myself}
        steps_added={@steps_added}
        can_edit={can_edit?(@open.task, @current_user, @can_admin)}
        can_delete={@can_admin or @open.task.created_by_id == @current_user.id}
        current_user={@current_user}
        members={@members}
        people={@people}
        finishing={@finishing}
        reminded={@reminded}
        state_pill={state_pill(@open.task, @agent)}
        time={time(@open.task, @agent)}
        can_link={@can_admin}
        pipeline_choices={@pipeline_choices}
      />

      <div :if={is_nil(@open)} id={"#{@id}-list"}>
        <%!-- Boxed (a record page's Tasks tab) the list is one card that
             opens with the label every record-page card has. --%>
        <div class={@boxed && "alternera-card alternera-tasks-box"} id={"#{@id}-box"}>
          <RecordPage.card_head :if={@boxed} title="Tasks" help={@intro_help} />
          <p
            :if={@tasks == [] and not @adding and filtered?(@filters)}
            class={["alternera-page-note", if(@boxed, do: "p-4", else: "mb-3")]}
            id={"#{@id}-empty"}
          >
            No task matches the filter.
          </p>
          <p
            :if={@tasks == [] and not @adding and not filtered?(@filters)}
            class={["alternera-page-note", if(@boxed, do: "p-4", else: "mb-3")]}
            id={"#{@id}-empty"}
          >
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

          <div :if={@tasks != []} class={!@boxed && "alternera-card"} style="overflow-x:auto">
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
                      <button
                        type="button"
                        id={"open-#{task.id}"}
                        class={[
                          "alternera-task-title",
                          @layout == :list && "font-medium text-blue-600 dark:text-blue-400"
                        ]}
                        phx-click="open_task"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        {task.title}
                      </button>
                      <span
                        :if={task.steps != []}
                        class="ml-1 text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap"
                        title="Steps done"
                      >
                        {Enum.count(task.steps, & &1["done"])}/{length(task.steps)}
                      </span>
                      <.alternera_badge
                        :if={task.request_version}
                        color="gray"
                        id={"version-#{task.id}"}
                        class="ml-1"
                        title="The version of the request this task brings what was built up to"
                      >
                        For version {task.request_version}
                      </.alternera_badge>
                      <span
                        :if={task.priority == :high}
                        class="alternera-pill alternera-pill-orange ml-1"
                      >
                        High
                      </span>
                      <span
                        :if={
                          @layout == :list and not task.for_assistant and
                            not mine?(task, @current_user)
                        }
                        class="ml-2 inline-flex items-center"
                      >
                        <.alternera_avatar for={who_picture(task)} shape={:round} />{who_name(task)}
                      </span>
                      <%!-- The result opens the task too, for a pointer; the title
                    stays the one control a keyboard reaches. --%>
                      <small
                        :if={task.result}
                        id={"result-#{task.id}"}
                        class="block alternera-page-note alternera-task-result"
                        phx-click="open_task"
                        phx-value-task={task.id}
                        phx-target={@myself}
                      >
                        {task.result}
                      </small>
                    </td>
                    <td :if={@layout == :subject}>
                      <.task_who task={task} />
                    </td>
                    <td :if={@layout == :subject and own_task?(task, @scope)}>This system</td>
                    <td :if={
                      @layout == :list or (@layout == :subject and not own_task?(task, @scope))
                    }>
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
                            data-keep-typed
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
        </div>

        <form
          :if={@adding}
          id={"#{@id}-add-form"}
          class="alternera-card p-4 mt-3 alternera-task-form"
          data-keep-typed
          phx-submit="add"
          phx-target={@myself}
        >
          <label class="block text-sm font-medium mb-1" for={"#{@id}-title"}>What to do</label>
          <%!-- The form opens under the list (Add a task) or from Work's
               New task at the top of the page: its first field takes the
               focus, which brings it into view. --%>
          <input
            id={"#{@id}-title"}
            name="task[title]"
            class="alternera-input w-full"
            required
            phx-mounted={JS.focus()}
          />
          <p class="block text-sm font-medium mt-3 mb-1" aria-hidden="true">More about it</p>
          <RecordPage.prose_field
            id={"#{@id}-notes"}
            name="task[notes]"
            label="More about it"
            empty="What to do, where, for whom"
            composer
            send="adds the task"
          />
          <div class="flex flex-wrap gap-3 mt-3">
            <div>
              <label class="block text-sm font-medium mb-1" for={"#{@id}-who"}>Who does it</label>
              <select id={"#{@id}-who"} name="task[who]" class="alternera-input-sm">
                <.who_options current_user={@current_user} members={@members} people={@people} />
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
            <button
              type="button"
              class="alternera-link-btn"
              phx-click="cancel_add"
              phx-target={@myself}
            >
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
    </div>
    """
  end
end
