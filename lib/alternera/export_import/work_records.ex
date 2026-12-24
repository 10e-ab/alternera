defmodule Alternera.ExportImport.WorkRecords do
  @moduledoc """
  The task list (plan 072 phase 5) in an export, format version 24: each
  task under `work_tasks/<id>.yaml` with the time people recorded on it,
  written only when the export carries the requests (`requests: true`),
  since tasks are the record of the work that followed them. The
  builder's plan of a request (review, estimate, decisions, owners' yeses)
  travels on the request itself (`IntakeRecords`).

  What a task comes from travels by name: a request by its id with its type
  key, title and submission time, a system by its key; who does it as a
  user's email, a person's name or `assistant`. The assistant's time is not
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

  The import runs after the requests, systems and people. A task the tenant
  already has (the same id, or the same title, origin and creation time) is
  left as it is; one whose request or system is in neither the tenant nor
  the file is refused with that reason. Writes run as the system actor
  through the resources' `:import` actions.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Conversations.Message
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.Work.Task
  alias Alternera.Work.TaskEntry
  alias Alternera.Work.Tasks
  alias Alternera.Work.TimeEntry

  @groups [:work_tasks]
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
  systems themselves (on no request); a task on neither is left out.
  """
  @spec export(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export(tenant_id, opts \\ []) do
    query = Task |> Ash.Query.load([:time_entries, :entries]) |> only(Keyword.get(opts, :only))

    with {:ok, tasks} <- read(query, tenant_id, "tasks"),
         {:ok, comments} <- comments(tenant_id),
         {:ok, names} <- names(tenant_id) do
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

    Ash.Query.filter(
      query,
      intake_id in ^requests or (is_nil(intake_id) and system_id in ^systems)
    )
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
  What importing `tasks` would do: `{summary, changes, errors}`. A request
  or system the import is about to create counts as found.
  """
  @spec preview([map()], String.t(), map()) :: {map(), [map()], [String.t()]}
  def preview([], _tenant_id, _file), do: {%{}, [], []}

  def preview(tasks, tenant_id, file) do
    case targets(tenant_id) do
      {:ok, targets} ->
        targets = add_file_subjects(targets, file)
        plan = Enum.map(tasks, &{&1, plan(&1, targets)})

        changes =
          for {doc, {:create, _}} <- plan,
              do: %{
                resource_type: "task",
                name: name(doc),
                action: :create,
                diff: %{},
                errors: []
              }

        errors = for {doc, {:refused, reason}} <- plan, do: "#{name(doc)}: #{reason}"

        summary = %{
          work_tasks: %{
            create: Enum.count(plan, &match?({_, {:create, _}}, &1)),
            update: 0,
            skip:
              Enum.count(
                plan,
                &match?({_, {action, _}} when action in [:unchanged, :refused], &1)
              )
          }
        }

        {summary, changes, errors}

      {:error, message} ->
        {%{}, [], [message]}
    end
  end

  defp name(doc), do: "task #{inspect(doc["title"])}"

  defp add_file_subjects(targets, file) do
    %{
      targets
      | request_keys:
          Enum.reduce(Map.get(file, :requests, []), targets.request_keys, fn doc, acc ->
            Map.put(acc, {doc["type"], doc["title"], doc["submitted_at"]}, :in_file)
          end),
        systems:
          Enum.reduce(
            Map.get(file, :systems, []),
            targets.systems,
            &Map.put(&2, &1["key"], :in_file)
          )
    }
  end

  # ---- Apply -------------------------------------------------------------------

  @doc "Writes the file's tasks into `tenant_id`, counting into `results` under `:work_tasks`."
  @spec apply(map(), [map()], String.t()) :: map()
  def apply(results, [], _tenant_id), do: results

  def apply(results, tasks, tenant_id) do
    results = Map.merge(Map.new(@groups, &{&1, @empty_group}), results)

    with {:ok, targets} <- targets(tenant_id),
         {:ok, users} <- users(tasks) do
      # `ids` maps a task's id in the file to its id here; `created` keeps
      # the new tasks with what they wait on, set once all are written.
      {results, ids, created} =
        Enum.reduce(tasks, {results, %{}, []}, fn doc, {acc, ids, created} ->
          case plan(doc, targets) do
            {:create, from} ->
              case create(doc, from, targets, users, tenant_id) do
                {:ok, task} ->
                  {update_in(acc, [:work_tasks, :created], &(&1 + 1)),
                   Map.put(ids, doc["id"], task.id), [{task, doc} | created]}

                {:error, error} ->
                  Logger.error("Import: could not write #{name(doc)}: #{inspect(error)}")
                  {refuse(acc, name(doc), ErrorMessage.human(error)), ids, created}
              end

            {:unchanged, id} ->
              {update_in(acc, [:work_tasks, :unchanged], &(&1 + 1)), Map.put(ids, doc["id"], id),
               created}

            {:refused, reason} ->
              {refuse(acc, name(doc), reason), ids, created}
          end
        end)

      Enum.reduce(created, results, &wait_on(&1, &2, ids, tenant_id))
    else
      {:error, message} ->
        results
        |> update_in([:work_tasks, :failed], &(&1 + length(tasks)))
        |> update_in([:work_tasks, :errors], &(&1 ++ [message]))
    end
  end

  # A task of the file that waits on others gets their ids here; one the
  # import did not write (refused) is left out.
  defp wait_on({task, doc}, results, ids, tenant_id) do
    case doc["waits_on"] |> List.wrap() |> Enum.map(&Map.get(ids, &1)) |> Enum.filter(& &1) do
      [] ->
        results

      waits_on ->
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

  defp refuse(results, name, reason) do
    results
    |> update_in([:work_tasks, :failed], &(&1 + 1))
    |> update_in([:work_tasks, :errors], &(&1 ++ ["#{name}: #{reason}"]))
  end

  defp users(tasks) do
    wanted =
      tasks
      |> Enum.flat_map(fn doc ->
        [
          get_in(doc, ["assignee", "user"]),
          doc["created_by"]
          | Enum.map(
              List.wrap(doc["time"]) ++ List.wrap(doc["activity"]) ++ List.wrap(doc["comments"]),
              & &1["user"]
            )
        ]
      end)
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    if wanted == [] do
      {:ok, %{}}
    else
      User
      |> Ash.Query.filter(fragment("lower(?::text)", email) in ^wanted)
      |> Ash.Query.select([:id, :email])
      |> Ash.read(authorize?: false)
      |> case do
        {:ok, users} ->
          {:ok, Map.new(users, &{String.downcase(to_string(&1.email)), &1.id})}

        {:error, error} ->
          Logger.error("Import: failed to read the users of tasks: #{inspect(error)}")
          {:error, "the users the tasks name could not be read"}
      end
    end
  end

  defp user(users, email) when is_binary(email), do: Map.get(users, String.downcase(email))
  defp user(_users, _email), do: nil

  defp create(doc, from, targets, users, tenant_id) do
    opts = [action: :import, actor: Alternera.SystemActor.new(), tenant: tenant_id]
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
        inserted_at: parse_time(doc["added"])
      })
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    Alternera.Repo.transaction(fn ->
      with {:ok, task} <- Ash.create(Task, attrs, opts),
           :ok <- time_entries(task, doc["time"], users, opts),
           :ok <- activity(task, doc["activity"], users, opts),
           :ok <- comments(task, doc["comments"], users, tenant_id) do
        task
      else
        {:error, error} -> Alternera.Repo.rollback(error)
      end
    end)
  end

  defp time_entries(task, entries, users, opts) do
    entries
    |> List.wrap()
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

  @entry_kinds Enum.map(TaskEntry.kinds(), &to_string/1)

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
  defp comments(task, docs, users, tenant_id) do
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
              author_user_id: user(users, doc["user"]),
              reply_to_id: Map.get(ids, doc["reply_to"]),
              said_at: parse_time(doc["said_at"]),
              inserted_at: parse_time(doc["added"])
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(Message, attrs,
                 action: :import,
                 actor: Alternera.SystemActor.new(),
                 tenant: tenant_id
               ) do
            {:ok, created} -> {:cont, {:ok, Map.put(ids, doc["id"], created.id)}}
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
  defp activity(task, entries, users, opts) do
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

      case Ash.create(TaskEntry, attrs, opts) do
        {:ok, created} -> {:cont, {:ok, Map.put(ids, entry["id"], created.id)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _ids} -> :ok
      error -> error
    end
  end

  # ---- Plans -------------------------------------------------------------------

  defp targets(tenant_id) do
    with {:ok, requests} <-
           read(Ash.Query.load(Intake, intake_type: [:key]), tenant_id, "requests"),
         {:ok, systems} <- read(ExternalSystem, tenant_id, "systems"),
         {:ok, people} <- read(Person, tenant_id, "people"),
         {:ok, tasks} <- read(Task, tenant_id, "tasks") do
      {:ok,
       %{
         request_ids: MapSet.new(requests, & &1.id),
         request_keys:
           Map.new(requests, &{{&1.intake_type.key, &1.title, time(&1.submitted_at)}, &1.id}),
         systems: Map.new(systems, &{&1.key, &1.id}),
         people: Map.new(people, &{&1.name, &1.id}),
         existing:
           Enum.reduce(tasks, %{}, fn task, acc ->
             acc
             |> Map.put(task.id, task.id)
             |> Map.put(
               {task.title, task.intake_id || task.system_id, time(task.inserted_at)},
               task.id
             )
           end)
       }}
    end
  end

  defp plan(doc, targets) do
    with {:ok, from} <- resolve(doc, targets) do
      origin = from[:intake_id] || from[:system_id]

      case Map.get(targets.existing, doc["id"]) ||
             Map.get(targets.existing, {doc["title"], origin, doc["added"]}) do
        nil -> {:create, from}
        id -> {:unchanged, id}
      end
    end
  end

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
