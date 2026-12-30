defmodule Alternera.ExportImport.WorkRecords do
  @moduledoc """
  The task list (plan 072 phase 5) in an export, format version 24: each
  task under `work_tasks/<id>.yaml` with the time people recorded on it,
  written only when the export carries the requests (`requests: true`),
  since tasks are the record of the work that followed them. The
  builder's plan of a request (section checks, estimate, decisions, owners' yeses)
  travels on the request itself (`IntakeRecords`).

  What a task comes from travels by name: a request by its id with its type
  key, title and submission time, a system by its key; who does it as a
  user's email, a person's name or `assistant`; who added it as their
  email (`created_by`), named again when a member of the target tenant has
  that email. What else it belongs to travels by what tells it apart in
  another tenant: the version of its request it brings what was built up
  to as its number (`request_version`), the change of its request it gets
  ready for as that revision's id, number, day and creation time
  (`request_change`: the import recreates a request's revisions at their
  times, so the one made at that instant is it), and the alert it is
  about as the alert's id, key and opening time (`alert`), which is what
  an alert is matched on (`AlertRecords`). The pipeline revisions made for
  a task (`Work.PipelineChange`) do not travel: a revision number counts
  the saves of a pipeline in its own tenant, and an imported pipeline
  starts its own count, with none of the earlier revisions. The assistant's time is not
  carried: it is read from its conversation, which an export does not
  hold, so an imported task keeps its result but counts no agent time.

  A task carries its priority, estimate, steps, the ids
  in the file of the tasks it waits on (version 26), and
  its activity (`activity`: id, the comment a reply answers as
  `reply_to`, kind, text, who as they were named, their email, when). Its
  comments in its request's or system's conversation travel with it
  (`comments`: id, `reply_to`, text, who, their email, when said and
  added) and not with the conversation, which the import writes first:
  they go back into that conversation once the task is written. An
  imported task gets a new id, so the tasks
  it waits on are set once every task of the file is written, each read
  through the id it was given or matched to.

  The import runs after the requests, systems, people and alerts. A task whose
  request or system is in neither the tenant nor the file is refused with
  that reason. Writes run as the system actor through the resources'
  `:import` and `:import_update` actions.

  A task the tenant already has is found by its id, else by its title,
  origin and creation time, else by its origin and creation time alone
  when exactly one task has them (a task retitled since it was imported).
  Under Create only it is left as it is. Under the other two modes it is
  brought up to the file when it differs: its fields, state, result and
  what it waits on are written from the file; its request version, the
  request change it belongs to and its alert are set to the file's when
  the file names one that is found here, and kept otherwise; who added
  it is set only when the task here names nobody; its assistant
  conversation, which does not travel, is kept; and each recorded time, activity entry and comment of the file
  that the task lacks is added. Nothing is deleted: a time, entry or
  comment written in the tenant stays, and so does a task only the
  tenant has.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Alerts.Alert
  alias Alternera.Changes.Transaction
  alias Alternera.Conversations.Message
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.ImportedBy
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeVersion
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.Work.Task
  alias Alternera.Work.TaskEntry
  alias Alternera.Work.Tasks
  alias Alternera.Work.TimeEntry

  @groups [:work_tasks]
  @entry_kinds Enum.map(TaskEntry.kinds(), &to_string/1)
  @empty_group %{created: 0, updated: 0, unchanged: 0, skipped: 0, failed: 0, errors: []}

  @doc "The groups, in the order an import writes them; each is its archive directory."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "The archive entry name of a document."
  @spec entry_name(atom(), map()) :: String.t()
  def entry_name(_group, doc), do: to_string(doc["id"])

  # ---- Export ------------------------------------------------------------------

  @doc """
  `{:ok, %{work_tasks: [doc]}}` of the tenant, read as the system actor, or
  `{:error, message}` (logged).

  `only: %{requests: ids, systems: ids}` (the Export page's ticked
  records) keeps the tasks of those requests and the tasks set on those
  systems themselves (on no request); a task on neither is left out,
  unless `other: true` asks for those too (the tasks that come from no
  request and no system).
  """
  @spec export(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    query = Task |> Ash.Query.load([:time_entries, :entries]) |> only(Keyword.get(opts, :only))

    with {:ok, tasks} <- read(query, tenant_id, "tasks"),
         {:ok, comments} <- comments(tenant_id),
         {:ok, names} <- names(tenant_id),
         {:ok, changes} <- request_changes(tasks, tenant_id),
         {:ok, alerts} <- alerts(tasks, tenant_id) do
      names = Map.merge(names, %{changes: changes, alerts: alerts})

      users =
        tasks
        |> Enum.flat_map(
          &[
            &1.assignee_user_id,
            &1.created_by_id
            | Enum.map(&1.time_entries ++ &1.entries, fn e -> e.user_id end)
          ]
        )
        |> Kernel.++(Enum.map(comments, & &1.author_user_id))
        |> emails()

      comments = Enum.group_by(comments, & &1.task_id)
      tasks = Enum.map(tasks, &Map.put(&1, :comments, Map.get(comments, &1.id, [])))

      {:ok,
       %{work_tasks: tasks |> Enum.map(&task_doc(&1, names, users)) |> Enum.sort_by(& &1["id"])}}
    end
  end

  defp only(query, nil), do: query

  defp only(query, only) do
    requests = Map.get(only, :requests, [])
    systems = Map.get(only, :systems, [])

    other = Map.get(only, :other, false) == true

    Ash.Query.filter(
      query,
      intake_id in ^requests or (is_nil(intake_id) and system_id in ^systems) or
        (^other and is_nil(intake_id) and is_nil(system_id))
    )
  end

  # The request changes the tasks get ready for, by id: what tells each
  # from the other revisions of its request in another tenant.
  defp request_changes(tasks, tenant_id) do
    case tasks |> Enum.map(& &1.request_change_id) |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        {:ok, %{}}

      ids ->
        with {:ok, versions} <-
               read(Ash.Query.filter(IntakeVersion, id in ^ids), tenant_id, "request changes") do
          {:ok,
           Map.new(versions, fn version ->
             {version.id,
              compact(%{
                "id" => version.id,
                "number" => version.number,
                "starts_on" => version.starts_on && Date.to_iso8601(version.starts_on),
                "created_at" => time(version.inserted_at)
              })}
           end)}
        end
    end
  end

  # The alerts the tasks are about, by id: what an alert is matched on.
  defp alerts(tasks, tenant_id) do
    case tasks |> Enum.map(& &1.alert_id) |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        {:ok, %{}}

      ids ->
        with {:ok, alerts} <- read(Ash.Query.filter(Alert, id in ^ids), tenant_id, "alerts") do
          {:ok,
           Map.new(alerts, fn alert ->
             {alert.id,
              compact(%{
                "id" => alert.id,
                "key" => alert.key,
                "title" => alert.title,
                "opened_at" => time(alert.opened_at)
              })}
           end)}
        end
    end
  end

  defp read(query, tenant_id, what) do
    case Ash.read(query, tenant: tenant_id, authorize?: false) do
      {:ok, records} ->
        {:ok, records}

      {:error, error} ->
        Logger.error(
          "Work records: failed to read the #{what} of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the #{what} could not be read"}
    end
  end

  defp names(tenant_id) do
    with {:ok, requests} <-
           read(Ash.Query.load(Intake, intake_type: [:key]), tenant_id, "requests"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, people} <- read(Person, tenant_id, "people") do
      {:ok,
       %{
         requests:
           Map.new(requests, fn intake ->
             {intake.id,
              %{
                "id" => intake.id,
                "type" => intake.intake_type.key,
                "title" => intake.title,
                "submitted_at" => time(intake.submitted_at)
              }}
           end),
         systems: Map.new(systems, &{&1.id, &1.key}),
         people: Map.new(people, &{&1.id, &1.name})
       }}
    end
  end

  defp emails(ids) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id, :email])
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, users} ->
            Map.new(users, &{&1.id, to_string(&1.email)})

          {:error, error} ->
            Logger.error("Export: failed to read the users of tasks: #{inspect(error)}")
            %{}
        end
    end
  end

  defp task_doc(task, names, users) do
    compact(%{
      "id" => task.id,
      "title" => task.title,
      "notes" => task.notes,
      "request" => Map.get(names.requests, task.intake_id),
      "system" => Map.get(names.systems, task.system_id),
      "alert" => Map.get(names.alerts, task.alert_id),
      "request_version" => task.request_version,
      "request_change" => Map.get(names.changes, task.request_change_id),
      "assignee" => assignee_doc(task, names, users),
      "state" => to_string(task.state),
      "due_on" => task.due_on && Date.to_iso8601(task.due_on),
      "priority" => if(task.priority != :normal, do: to_string(task.priority)),
      "estimate_minutes" => task.estimate_minutes,
      "steps" => task.steps,
      "waits_on" => task.waits_on_ids,
      "result" => task.result,
      "started_at" => time(task.started_at),
      "done_at" => time(task.done_at),
      "created_by" => Map.get(users, task.created_by_id),
      "added" => time(task.inserted_at),
      "time" =>
        task.time_entries
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.map(
          &compact(%{
            "minutes" => &1.minutes,
            "note" => &1.note,
            "user" => Map.get(users, &1.user_id),
            "added" => time(&1.inserted_at)
          })
        ),
      "comments" =>
        Enum.map(
          task.comments,
          &compact(%{
            "id" => &1.id,
            "reply_to" => &1.reply_to_id,
            "text" => &1.body,
            "by" => &1.author_name,
            "user" => Map.get(users, &1.author_user_id),
            "said_at" => time(&1.said_at),
            "added" => time(&1.inserted_at)
          })
        ),
      "activity" =>
        Enum.map(
          task.entries,
          &compact(%{
            "id" => &1.id,
            "reply_to" => &1.parent_id,
            "kind" => to_string(&1.kind),
            "text" => &1.text,
            "by" => &1.author_name,
            "user" => Map.get(users, &1.user_id),
            "added" => time(&1.inserted_at)
          })
        )
    })
  end

  defp assignee_doc(%{for_assistant: true}, _names, _users), do: %{"assistant" => true}

  defp assignee_doc(%{assignee_user_id: id}, _names, users) when is_binary(id),
    do: %{"user" => Map.get(users, id)}

  defp assignee_doc(%{assignee_person_id: id}, names, _users) when is_binary(id),
    do: %{"person" => Map.get(names.people, id)}

  defp assignee_doc(_task, _names, _users), do: nil

  defp time(nil), do: nil
  defp time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp compact(doc), do: doc |> Enum.reject(fn {_k, v} -> v in [nil, [], false] end) |> Map.new()

  # ---- Preview -----------------------------------------------------------------

  @doc """
  What importing `tasks` would do: `{summary, changes, errors}`. A
  request, system or alert the import is about to create (`file`:
  `:requests`, `:systems`, `:alerts`, each the file's documents) counts as
  found: a task here that names an alert of the file the tenant has not
  got yet is an update, as apply, which writes the alerts first, makes it.

  `opts`: `:mode` (default `:create_only`) and `:requests`, the tenant's
  request for each request of the file (`IntakeRecords.request_ids/2`),
  and `:actor`, who imports (`ImportedBy`).
  """
  @spec preview([map()], String.t(), map(), keyword()) :: {map(), [map()], [String.t()]}
  def preview(tasks, tenant_id, file, opts \\ [])
  def preview([], _tenant_id, _file, _opts), do: {%{}, [], []}

  def preview(tasks, tenant_id, file, opts) do
    mode = Keyword.get(opts, :mode, :create_only)

    case targets(tenant_id, mode, opts) do
      {:ok, targets} ->
        users = targets.members
        targets = add_file_subjects(targets, file)
        plan = plan_all(tasks, targets, users, mode)

        changes =
          for {doc, plan} <- plan,
              action = elem(plan, 0),
              action in [:create, :update],
              do: %{
                resource_type: "task",
                name: doc["title"],
                action: action,
                diff: %{},
                errors: []
              }

        left_alone = Enum.count(plan, &match?({_doc, {:skipped, _id}}, &1))

        errors =
          for({doc, {:refused, reason}} <- plan, do: "#{name(doc)}: #{reason}") ++
            ImportedBy.changed_in_part(
              Enum.count(plan, &match?({_doc, {:update, _task}}, &1)),
              "tasks",
              targets.by
            ) ++ ImportedBy.left_alone(left_alone, "tasks")

        summary = %{
          work_tasks: %{
            create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
            update: Enum.count(plan, &match?({_, {:update, _}}, &1)),
            skip:
              Enum.count(
                plan,
                &match?({_, {action, _}} when action in [:unchanged, :skipped, :refused], &1)
              )
          }
        }

        {summary, changes, errors}

      {:error, message} ->
        {%{}, [], [message]}
    end
  end

  defp name(doc), do: "task #{inspect(doc["title"])}"

  # One the tenant already has keeps its id: what is on it is compared.
  defp add_file_subjects(targets, file) do
    %{
      targets
      | request_keys:
          Enum.reduce(Map.get(file, :requests, []), targets.request_keys, fn doc, acc ->
            Map.put_new(acc, {doc["type"], doc["title"], doc["submitted_at"]}, :in_file)
          end),
        systems:
          Enum.reduce(
            Map.get(file, :systems, []),
            targets.systems,
            &Map.put_new(&2, &1["key"], :in_file)
          ),
        alerts:
          for %{} = doc <- Map.get(file, :alerts, []), reduce: targets.alerts do
            acc ->
              Map.put_new(
                acc,
                {doc["key"] || doc["title"], instant(doc["opened_at"])},
                [:in_file]
              )
          end
    }
  end

  # ---- What a task belongs to --------------------------------------------------

  # The task's request version, request change and alert as the import
  # writes them: the file's when it names one that is found here, else
  # what the task here has (`stored`, nil for a new task).
  defp relations(doc, intake_id, stored, targets) do
    %{
      request_version:
        if(is_integer(doc["request_version"]),
          do: doc["request_version"],
          else: stored && stored.request_version
        ),
      request_change_id:
        request_change(doc["request_change"], intake_id, targets) ||
          (stored && stored.request_change_id),
      alert_id: alert(doc["alert"], targets) || (stored && stored.alert_id)
    }
  end

  # The revision of the task's request the file means: the one of that id,
  # else the one made at that instant (an import keeps a revision's
  # creation time), else the one of that number.
  defp request_change(%{} = change, intake_id, targets) when is_binary(intake_id) do
    versions = Map.get(targets.versions, intake_id, [])
    at = instant(change["created_at"])

    by = fn match ->
      case Enum.filter(versions, match) do
        [version] -> version.id
        _none_or_many -> nil
      end
    end

    by.(&(&1.id == change["id"])) ||
      (at && by.(&(instant(&1.inserted_at) == at))) ||
      (is_integer(change["number"]) && by.(&(&1.number == change["number"]))) || nil
  end

  defp request_change(_change, _intake_id, _targets), do: nil

  # The alert the file means: the one of that id, else the one alert of
  # that key opened at that instant.
  defp alert(%{} = alert, targets) do
    key = {alert["key"] || alert["title"], instant(alert["opened_at"])}

    if MapSet.member?(targets.alert_ids, alert["id"]) do
      alert["id"]
    else
      case Map.get(targets.alerts, key) do
        [id] -> id
        _none_or_many -> nil
      end
    end
  end

  defp alert(_alert, _targets), do: nil

  # Who added the task: the member of the target tenant with that email.
  defp creator(%{"created_by" => email}, targets) when is_binary(email),
    do: Map.get(targets.members, email |> String.trim() |> String.downcase())

  defp creator(_doc, _targets), do: nil

  # ---- Apply -------------------------------------------------------------------

  @doc """
  Writes the file's tasks into `tenant_id`, counting into `results` under
  `:work_tasks`. `opts` as `preview/4`.
  """
  @spec apply(map(), [map()], String.t(), keyword()) :: map()
  def apply(results, tasks, tenant_id, opts \\ [])
  def apply(results, [], _tenant_id, _opts), do: results

  def apply(results, tasks, tenant_id, opts) do
    results = Map.merge(Map.new(@groups, &{&1, @empty_group}), results)
    mode = Keyword.get(opts, :mode, :create_only)

    case targets(tenant_id, mode, opts) do
      {:ok, targets} ->
        # `ids` maps a task's id in the file to its id here; `written` keeps
        # the new and the updated tasks with what they wait on, set once all
        # are written.
        {results, ids, written} =
          tasks
          |> plan_all(targets, targets.members, mode)
          |> Enum.reduce({results, %{}, []}, &write(&1, &2, targets, tenant_id))

        Enum.reduce(written, results, &wait_on(&1, &2, ids, tenant_id))

      {:error, message} ->
        results
        |> update_in([:work_tasks, :failed], &(&1 + length(tasks)))
        |> update_in([:work_tasks, :errors], &(&1 ++ [message]))
    end
  end

  # One planned task written: the results, the ids and the written tasks after it.
  defp write({doc, {:create, from}}, {acc, ids, written}, targets, tenant_id) do
    case create(doc, from, targets, targets.members, tenant_id) do
      {:ok, task} ->
        {count(acc, :created), Map.put(ids, doc["id"], task.id), [{task, doc} | written]}

      {:error, error} ->
        Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
        {refuse(acc, name(doc), ErrorMessage.human(error)), ids, written}
    end
  end

  defp write({doc, {:update, stored}}, {acc, ids, written}, targets, tenant_id) do
    ids = Map.put(ids, doc["id"], stored.id)

    write = if ImportedBy.restores?(targets.by), do: &update/5, else: &edit/5

    case write.(stored, doc, targets, targets.members, tenant_id) do
      {:ok, task} ->
        {count(acc, :updated), ids, [{task, doc} | written]}

      {:error, error} ->
        Logger.error("Import: could not update #{name(doc)}: #{inspect(error)}")
        {refuse(acc, name(doc), ErrorMessage.human(error)), ids, written}
    end
  end

  defp write({doc, {:unchanged, id}}, {acc, ids, written}, _targets, _tenant_id),
    do: {count(acc, :unchanged), Map.put(ids, doc["id"], id), written}

  defp write({doc, {:skipped, id}}, {acc, ids, written}, _targets, _tenant_id) do
    Logger.warning("Import: #{name(doc)} left as it is: the importer may not change what differs")
    {count(acc, :skipped), Map.put(ids, doc["id"], id), written}
  end

  defp write({doc, {:refused, reason}}, {acc, ids, written}, _targets, _tenant_id),
    do: {refuse(acc, name(doc), reason), ids, written}

  defp count(results, key), do: update_in(results, [:work_tasks, key], &(&1 + 1))

  # A task of the file gets the ids here of the tasks it waits on; one
  # the import did not write (refused) is left out.
  defp wait_on({task, doc}, results, ids, tenant_id) do
    waits_on = waits_on(doc, ids)

    if Enum.sort(waits_on) == Enum.sort(task.waits_on_ids || []) do
      results
    else
      task
      |> Ash.Changeset.for_update(:edit, %{waits_on_ids: waits_on},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.update()
      |> case do
        {:ok, _task} ->
          results

        {:error, error} ->
          Logger.error("Import: could not set what #{name(doc)} waits on: #{inspect(error)}")

          update_in(
            results,
            [:work_tasks, :errors],
            &(&1 ++ ["#{name(doc)}: what it waits on was not set: #{ErrorMessage.human(error)}"])
          )
      end
    end
  end

  defp waits_on(doc, ids),
    do: doc["waits_on"] |> List.wrap() |> Enum.map(&Map.get(ids, &1)) |> Enum.filter(& &1)

  defp refuse(results, name, reason) do
    results
    |> update_in([:work_tasks, :failed], &(&1 + 1))
    |> update_in([:work_tasks, :errors], &(&1 ++ ["#{name}: #{reason}"]))
  end

  # A person a task names is a member of the tenant, or nobody: an address
  # of someone elsewhere in the installation finds no one.
  defp user(users, email) when is_binary(email), do: Map.get(users, String.downcase(email))
  defp user(_users, _email), do: nil

  defp create(doc, from, targets, users, tenant_id) do
    opts = [action: :import, actor: Alternera.SystemActor.new(), tenant: tenant_id]
    doc = ImportedBy.task(doc, targets.by)
    assignee = doc["assignee"] || %{}

    attrs =
      from
      |> Map.merge(%{
        title: doc["title"],
        notes: doc["notes"],
        priority: doc["priority"],
        estimate_minutes: doc["estimate_minutes"],
        steps: doc["steps"],
        for_assistant: assignee["assistant"] == true,
        assignee_user_id: user(users, assignee["user"]),
        assignee_person_id: Map.get(targets.people, assignee["person"]),
        state: doc["state"],
        due_on: parse_date(doc["due_on"]),
        result: doc["result"],
        started_at: parse_time(doc["started_at"]),
        done_at: parse_time(doc["done_at"]),
        inserted_at: parse_time(doc["added"]),
        created_by_id: creator(doc, targets)
      })
      |> Map.merge(relations(doc, from[:intake_id], nil, targets))
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    Transaction.run([Task, Message], fn ->
      with {:ok, task} <- Ash.create(Task, attrs, opts),
           :ok <- time_entries(task, doc["time"], users, opts, MapSet.new()),
           :ok <- activity(task, doc["activity"], users, opts, %{}),
           :ok <- comments(task, doc["comments"], targets, tenant_id, %{}),
           :ok <- imported(task, targets.by, opts),
           do: task
    end)
  end

  # A task the tenant has, brought up to the file: its fields, then each
  # recorded time, activity entry and comment of the file it lacks.
  defp update(stored, doc, targets, users, tenant_id) do
    opts = [actor: Alternera.SystemActor.new(), tenant: tenant_id]
    import_opts = Keyword.put(opts, :action, :import)

    Transaction.run([Task, Message], fn ->
      with {:ok, task} <-
             Ash.update(
               stored,
               update_attrs(stored, doc, targets, users),
               Keyword.put(opts, :action, :import_update)
             ),
           :ok <- time_entries(task, doc["time"], users, import_opts, time_keys(stored)),
           :ok <- activity(task, doc["activity"], users, import_opts, entry_keys(stored)),
           :ok <-
             comments(task, doc["comments"], targets, tenant_id, comment_keys(stored, targets)),
           :ok <- imported(task, targets.by, import_opts),
           do: task
    end)
  end

  # A task the tenant has, changed as the importer would by hand: what it
  # says and its state, through the task's own actions. Its recorded time,
  # activity and comments are the people's here.
  defp edit(stored, doc, targets, users, tenant_id) do
    {fields, state} = by_hand(stored, doc, targets, users)
    actor = targets.by.actor

    Transaction.run([Task, Message], fn ->
      with {:ok, task} <-
             if(fields == %{}, do: {:ok, stored}, else: Tasks.edit(stored, actor, fields)),
           {:ok, task} <- set_state(task, state, actor),
           :ok <-
             imported(task, targets.by,
               action: :import,
               actor: Alternera.SystemActor.new(),
               tenant: tenant_id
             ),
           do: task
    end)
  end

  defp set_state(task, nil, _actor), do: {:ok, task}
  defp set_state(task, {state, result}, actor), do: Tasks.set_state(task, actor, state, result)

  @by_hand [
    :title,
    :notes,
    :priority,
    :estimate_minutes,
    :steps,
    :for_assistant,
    :assignee_user_id,
    :assignee_person_id,
    :due_on
  ]

  # `{fields, state}`: what the file changes of what a person edits on a
  # task, and `{state, result}` or nil.
  defp by_hand(stored, doc, targets, users) do
    attrs = update_attrs(stored, doc, targets, users)
    differs? = fn key -> norm(Map.get(stored, key)) != norm(attrs[key]) end
    fields = for key <- @by_hand, differs?.(key), into: %{}, do: {key, attrs[key]}

    # One given to someone else is no longer given to who had it.
    fields =
      if Enum.any?(
           [:for_assistant, :assignee_user_id, :assignee_person_id],
           &is_map_key(fields, &1)
         ),
         do:
           Map.merge(
             fields,
             Map.take(attrs, [:for_assistant, :assignee_user_id, :assignee_person_id])
           ),
         else: fields

    state =
      if differs?.(:state) or (attrs.result not in [nil, ""] and differs?.(:result)),
        do: {attrs.state, attrs.result}

    {fields, state}
  end

  # The line of the task's activity that says who imported it.
  defp imported(_task, nil, _opts), do: :ok

  defp imported(task, by, opts) do
    attrs = %{
      task_id: task.id,
      kind: :added,
      text: "imported it from a file",
      author_name: by.name,
      user_id: by.id
    }

    with {:ok, _entry} <- Ash.create(TaskEntry, attrs, opts), do: :ok
  end

  # What an update writes on a task: a field the file leaves out is
  # cleared or back at its default, as on the task it was exported from;
  # what it belongs to as `relations/4` says, and who added it only when
  # the task names nobody.
  defp update_attrs(stored, doc, targets, users) do
    assignee = doc["assignee"] || %{}

    Map.merge(relations(doc, stored.intake_id, stored, targets), %{
      created_by_id: stored.created_by_id || creator(doc, targets),
      title: doc["title"],
      notes: doc["notes"],
      priority: doc["priority"] || "normal",
      estimate_minutes: doc["estimate_minutes"],
      steps: List.wrap(doc["steps"]),
      for_assistant: assignee["assistant"] == true,
      assignee_user_id: user(users, assignee["user"]),
      assignee_person_id: Map.get(targets.people, assignee["person"]),
      state: doc["state"] || "not_started",
      due_on: parse_date(doc["due_on"]),
      result: doc["result"],
      started_at: parse_time(doc["started_at"]),
      done_at: parse_time(doc["done_at"])
    })
  end

  # Whether the task holds what the file says: its fields, and every
  # recorded time, activity entry and comment of the file.
  defp same?(stored, doc, targets, users) do
    have_time = time_keys(stored)
    have_entries = entry_keys(stored)
    have_comments = comment_keys(stored, targets)

    Enum.all?(update_attrs(stored, doc, targets, users), fn {key, value} ->
      norm(Map.get(stored, key)) == norm(value)
    end) and
      Enum.all?(List.wrap(doc["time"]), &MapSet.member?(have_time, time_key(&1))) and
      doc["activity"]
      |> List.wrap()
      |> Enum.filter(&(&1["kind"] in @entry_kinds))
      |> Enum.all?(&Map.has_key?(have_entries, entry_key(&1))) and
      (Tasks.home(stored) == nil or
         Enum.all?(List.wrap(doc["comments"]), &Map.has_key?(have_comments, comment_key(&1))))
  end

  defp norm(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp norm(%Date{} = date), do: Date.to_iso8601(date)
  defp norm(value) when is_boolean(value), do: value
  defp norm(nil), do: nil
  defp norm(""), do: nil
  defp norm([]), do: nil
  defp norm(value) when is_atom(value), do: Atom.to_string(value)
  defp norm(value), do: value

  # A time of the file, or one read from the database, as an instant.
  defp instant(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp instant(text) when is_binary(text) do
    case parse_time(text) do
      nil -> text
      at -> instant(at)
    end
  end

  defp instant(_other), do: nil

  # What tells a recorded time, an activity entry and a comment of the
  # file from one the task has: none carries an id that holds here.
  defp time_key(entry), do: {instant(entry["added"]), entry["minutes"], entry["note"]}

  defp time_keys(task),
    do: MapSet.new(task.time_entries, &{instant(&1.inserted_at), &1.minutes, &1.note})

  defp entry_key(entry), do: {entry["kind"], entry["text"], instant(entry["added"])}

  defp entry_keys(task),
    do: Map.new(task.entries, &{{to_string(&1.kind), &1.text, instant(&1.inserted_at)}, &1.id})

  defp comment_key(comment), do: {comment["text"], instant(comment["added"])}

  defp comment_keys(task, targets) do
    targets.comments
    |> Map.get(task.id, [])
    |> Map.new(&{{&1.body, instant(&1.inserted_at)}, &1.id})
  end

  defp time_entries(task, entries, users, opts, have) do
    entries
    |> List.wrap()
    |> Enum.reject(&MapSet.member?(have, time_key(&1)))
    |> Enum.reduce_while(:ok, fn entry, :ok ->
      attrs =
        %{
          task_id: task.id,
          minutes: entry["minutes"],
          note: entry["note"],
          user_id: user(users, entry["user"]),
          inserted_at: parse_time(entry["added"])
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      case Ash.create(TimeEntry, attrs, opts) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The comments on the tasks, in their conversations, oldest first.
  defp comments(tenant_id) do
    Message
    |> Ash.Query.filter(not is_nil(task_id))
    |> Ash.Query.sort(said_at: :asc)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, comments} ->
        {:ok, comments}

      {:error, error} ->
        Logger.error(
          "Export: could not read the task comments of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "The comments on the tasks could not be read."}
    end
  end

  # A task's comments go into the conversation it belongs to, in the
  # file's order: a reply finds its comment through the id it was given
  # here. A task with no request or system has no conversation for them.
  # `have`: the comments the task already has, by `comment_key/1`.
  defp comments(task, docs, targets, tenant_id, have) do
    case {Tasks.home(task), List.wrap(docs)} do
      {_home, []} ->
        :ok

      {nil, _docs} ->
        :ok

      {{kind, id}, docs} ->
        field = if kind == :intake, do: :intake_id, else: :system_id

        docs
        |> Enum.reduce_while({:ok, %{}}, fn doc, {:ok, ids} ->
          attrs =
            %{
              field => id,
              task_id: task.id,
              kind: :note,
              body: doc["text"],
              author_name: doc["by"] || "Someone",
              author_user_id: user(targets.members, doc["user"]),
              reply_to_id: Map.get(ids, doc["reply_to"]),
              said_at: parse_time(doc["said_at"]),
              inserted_at: parse_time(doc["added"])
            }
            |> ImportedBy.message(targets.by)
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          with nil <- Map.get(have, comment_key(doc)),
               {:ok, created} <-
                 Ash.create(Message, attrs,
                   action: :import,
                   actor: Alternera.SystemActor.new(),
                   tenant: tenant_id
                 ) do
            {:cont, {:ok, Map.put(ids, doc["id"], created.id)}}
          else
            here when is_binary(here) -> {:cont, {:ok, Map.put(ids, doc["id"], here)}}
            error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, _ids} -> :ok
          error -> error
        end
    end
  end

  # Entries are written in the file's order, a comment before its
  # replies; a reply finds its comment through the id it was given here.
  # `have`: the entries the task already has, by `entry_key/1`.
  defp activity(task, entries, users, opts, have) do
    entries
    |> List.wrap()
    |> Enum.filter(&(&1["kind"] in @entry_kinds))
    |> Enum.reduce_while({:ok, %{}}, fn entry, {:ok, ids} ->
      attrs =
        %{
          task_id: task.id,
          kind: entry["kind"],
          text: entry["text"],
          author_name: entry["by"],
          parent_id: Map.get(ids, entry["reply_to"]),
          user_id: user(users, entry["user"]),
          inserted_at: parse_time(entry["added"])
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      with nil <- Map.get(have, entry_key(entry)),
           {:ok, created} <- Ash.create(TaskEntry, attrs, opts) do
        {:cont, {:ok, Map.put(ids, entry["id"], created.id)}}
      else
        here when is_binary(here) -> {:cont, {:ok, Map.put(ids, entry["id"], here)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _ids} -> :ok
      error -> error
    end
  end

  # ---- Plans -------------------------------------------------------------------

  # `opts[:requests]`: the tenant's request for each request of the file.
  # The tasks' comments are read only when a mode compares them.
  defp targets(tenant_id, mode, opts) do
    with {:ok, requests} <-
           read(Ash.Query.load(Intake, intake_type: [:key]), tenant_id, "requests"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, people} <- read(Person, tenant_id, "people"),
         {:ok, tasks} <- read(Ash.Query.load(Task, [:time_entries, :entries]), tenant_id, "tasks"),
         {:ok, versions} <- read(IntakeVersion, tenant_id, "request changes"),
         {:ok, alerts} <- read(Alert, tenant_id, "alerts"),
         {:ok, members} <- members(tenant_id),
         {:ok, comments} <- if(mode == :create_only, do: {:ok, []}, else: comments(tenant_id)) do
      {:ok,
       %{
         versions: Enum.group_by(versions, & &1.intake_id),
         alert_ids: MapSet.new(alerts, & &1.id),
         alerts: Enum.group_by(alerts, &{&1.key, instant(&1.opened_at)}, & &1.id),
         members: members,
         by: ImportedBy.of(Keyword.get(opts, :actor), tenant_id),
         file_requests: Keyword.get(opts, :requests, %{}),
         request_ids: MapSet.new(requests, & &1.id),
         request_keys:
           Map.new(requests, &{{&1.intake_type.key, &1.title, time(&1.submitted_at)}, &1.id}),
         systems: Map.new(systems, &{&1.key, &1.id}),
         people: Map.new(people, &{&1.name, &1.id}),
         comments: Enum.group_by(comments, & &1.task_id),
         existing:
           Enum.reduce(tasks, %{}, fn task, acc ->
             acc
             |> Map.put(task.id, task)
             |> Map.put(
               {task.title, task.intake_id || task.system_id, time(task.inserted_at)},
               task
             )
           end),
         # By origin and creation time alone: a task retitled since.
         existing_at:
           Enum.group_by(tasks, &{&1.intake_id || &1.system_id, instant(&1.inserted_at)})
       }}
    end
  end

  # The tenant's members by lower-cased email.
  defp members(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        members =
          for %{user: %{id: id, email: email}} <- memberships,
              into: %{},
              do: {email |> to_string() |> String.downcase(), id}

        {:ok, members}

      {:error, error} ->
        Logger.error("Import: failed to read the members of #{tenant_id}: #{inspect(error)}")
        {:error, "the tenant's members could not be read"}
    end
  end

  # Each task of the file with what the import does with it: `{:create,
  # origin}`, `{:update, the stored task}`, `{:skipped, id}` (it differs,
  # and the importer may not change it), `{:unchanged, id}` or
  # `{:refused, reason}`. What a task waits on is compared once every
  # task of the file is matched.
  defp plan_all(tasks, targets, users, mode) do
    plan = Enum.map(tasks, &{&1, plan(&1, targets, users, mode)})

    ids =
      for {doc, plan} <- plan, id = planned_id(plan), into: %{}, do: {doc["id"], id}

    Enum.map(plan, fn
      {doc, {:unchanged, id}} when mode != :create_only ->
        stored = Map.fetch!(targets.existing, id)

        if same_waits?(stored, doc, ids),
          do: {doc, {:unchanged, id}},
          else: {doc, {:update, stored}}

      other ->
        other
    end)
    |> Enum.map(fn
      {doc, {:update, stored}} = planned ->
        if ImportedBy.restores?(targets.by) or
             ((by_hand(stored, doc, targets, users) != {%{}, nil} or
                 not same_waits?(stored, doc, ids)) and
                ImportedBy.may?(targets.by, stored, :edit)),
           do: planned,
           else: {doc, {:skipped, stored.id}}

      other ->
        other
    end)
  end

  defp same_waits?(stored, doc, ids) do
    Enum.sort(waits_on(doc, ids)) == Enum.sort(stored.waits_on_ids || []) and
      length(List.wrap(doc["waits_on"])) == length(stored.waits_on_ids || [])
  end

  defp planned_id({:unchanged, id}), do: id
  defp planned_id({:update, task}), do: task.id
  defp planned_id(_plan), do: nil

  defp plan(doc, targets, users, mode) do
    with {:ok, from} <- resolve(doc, targets) do
      origin = from[:intake_id] || from[:system_id]

      case find(doc, origin, targets) do
        nil ->
          {:create, from}

        task when mode == :create_only ->
          {:unchanged, task.id}

        task ->
          if same?(task, doc, targets, users), do: {:unchanged, task.id}, else: {:update, task}
      end
    end
  end

  defp find(doc, origin, targets) do
    Map.get(targets.existing, doc["id"]) ||
      Map.get(targets.existing, {doc["title"], origin, doc["added"]}) ||
      case Map.get(targets.existing_at, {origin, instant(doc["added"])}) do
        [task] when is_binary(origin) -> task
        _none_or_many -> nil
      end
  end

  defp resolve(%{"request" => %{"id" => id}}, %{file_requests: here})
       when is_map_key(here, id),
       do: {:ok, %{intake_id: Map.fetch!(here, id)}}

  defp resolve(%{"request" => %{} = request}, targets) do
    cond do
      MapSet.member?(targets.request_ids, request["id"]) ->
        {:ok, %{intake_id: request["id"]}}

      id =
          Map.get(
            targets.request_keys,
            {request["type"], request["title"], request["submitted_at"]}
          ) ->
        {:ok, %{intake_id: id}}

      true ->
        {:refused, "its request #{inspect(request["title"])} is neither here nor in the file"}
    end
  end

  defp resolve(%{"system" => key}, targets) when is_binary(key) do
    case Map.get(targets.systems, key) do
      nil -> {:refused, "its system #{key} is neither here nor in the file"}
      id -> {:ok, %{system_id: id}}
    end
  end

  defp resolve(_doc, _targets), do: {:ok, %{}}

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_time(_other), do: nil

  defp parse_date(text) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_date(_other), do: nil
end
