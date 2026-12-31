defmodule Alternera.Mcp.WorkTools do
  @moduledoc """
  MCP tools for the work that follows a request (plan 072 phase 5): the one
  task list for people and the assistant, and the builder's plan of a
  request.

    * `list_tasks`, `add_task`, `update_task`: read and keep the task list.
    * `start_task`, `finish_task`: the assistant's side of a task given to
      it. `start_task` keeps the calling assistant conversation on the task
      (so its time is counted) and marks it working; `finish_task` records
      what it did, done or waiting for an answer.
    * `list_pipeline_changes`, `link_pipeline_change`,
      `unlink_pipeline_change`: the pipeline revisions made for a task
      (`Work.PipelineChanges`). A save links itself to the task it was
      made for; these fix one that was missed or wrong (a tenant admin or
      a developer).
    * `plan_request`: the builder's check of each section, the flows, the
      estimate and what was decided (a tenant admin, a developer or the
      request's builder), and the scenarios the request adds to, rewords
      in or removes from its spec with the tests that prove them
      (`Intakes.ScenarioChanges`; what a scenario says may also be
      changed by the request's requester, its proof by the builder).

  Each tool runs as the key's user under the records' policies.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Changes.InTenant
  alias Alternera.Changes.Transaction
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.RequestFlow
  alias Alternera.Work.Tasks

  @members [:tenant_admin, :developer, :log_viewer]
  @sections ~w(request systems features technical files)

  json_api do
    type "task-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/tasks/search", :list_tasks
      route :post, "/tasks", :add_task
      route :patch, "/tasks/:task", :update_task
      route :post, "/tasks/:task/start", :start_task
      route :post, "/tasks/:task/finish", :finish_task
      route :get, "/pipeline-changes", :list_pipeline_changes
      route :post, "/tasks/:task/pipeline-changes", :link_pipeline_change

      route :delete, "/tasks/:task/pipeline-changes", :unlink_pipeline_change,
        query_params: [:pipeline, :from, :to]

      route :post, "/requests/:request/plan", :plan_request
    end
  end

  actions do
    action :list_tasks, :map do
      description "The tasks of the tenant, a request, a system or a person: open first, with who does each, its state, and the time it took."

      argument :request, :string, description: "Only this request's tasks (its id)"
      argument :system, :string, description: "Only the tasks on this system (id or key)"
      argument :person, :string, description: "Only the tasks given to this person (id or name)"
      argument :open, :boolean, description: "Leave out the done ones"

      run fn input, context ->
        with_context(context, "list_tasks", fn tenant_id, actor ->
          with {:ok, filters} <- filters(tenant_id, actor, input.arguments),
               {:ok, tasks} <- Tasks.list(tenant_id, actor, filters) do
            agent = Tasks.agent_minutes(tenant_id, tasks)
            {:ok, %{tasks: Enum.map(tasks, &format(&1, agent)), count: length(tasks)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the tasks", error)
          end
        end)
      end
    end

    action :add_task, :map do
      description "Add a task: on a request or a system, or on nothing; given to someone (a login's email or name, or a person in People), to the assistant, or to nobody yet."

      argument :title, :string, allow_nil?: false, description: "What to do, in a line"
      argument :notes, :string, description: "More about it"
      argument :request, :string, description: "The request it comes from (its id)"
      argument :system, :string, description: "The system it concerns (id or key)"

      argument :assignee, :string,
        description:
          "Who does it: \"assistant\", a member's email or name, or a person in People by name"

      argument :due_on, :date, description: "When it is due"

      argument :priority, :atom, constraints: [one_of: [:low, :normal, :high]]
      argument :estimate_minutes, :integer

      argument :steps, {:array, :map}, description: "In full: {text, done}"

      argument :waits_on, {:array, :string}, description: "Task ids, in full"

      run fn input, context ->
        with_context(context, "add_task", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, from} <- from(tenant_id, actor, args),
               {:ok, who} <- assignee(tenant_id, actor, args[:assignee]),
               attrs =
                 %{title: args.title, notes: args[:notes], due_on: args[:due_on]}
                 |> Map.merge(details(args))
                 |> Map.merge(from)
                 |> Map.merge(who),
               {:ok, task} <- Tasks.add(tenant_id, actor, attrs),
               {:ok, task} <- Tasks.get(tenant_id, actor, task.id) do
            {:ok, format(task, %{})}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("add the task", error)
          end
        end)
      end
    end

    action :update_task, :map do
      description "Change a task, or its state (not_started, working, waiting, done; done may record the minutes it took you), or comment on it. Returns it with its activity."

      argument :task, :string, allow_nil?: false, description: "The task's id"
      argument :title, :string
      argument :notes, :string
      argument :due_on, :date

      argument :priority, :atom, constraints: [one_of: [:low, :normal, :high]]
      argument :estimate_minutes, :integer

      argument :steps, {:array, :map}, description: "In full: {text, done}"

      argument :waits_on, {:array, :string}, description: "Task ids, in full"

      argument :comment, :string

      argument :assignee, :string,
        description: "\"assistant\", a member's email or name, a person in People, or \"nobody\""

      argument :state, :atom do
        constraints one_of: [:not_started, :working, :waiting, :done]
      end

      argument :minutes, :integer,
        description: "With state done: the minutes it took you, recorded as people's time"

      run fn input, context ->
        with_context(context, "update_task", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, task} <- fetch(tenant_id, actor, args.task),
               {:ok, task} <- edit(tenant_id, actor, task, args),
               {:ok, task} <- state(task, actor, args),
               :ok <- comment(task, actor, args[:comment]),
               {:ok, %{task: task} = details} <- Tasks.details(tenant_id, actor, task.id) do
            {:ok,
             task
             |> format(Tasks.agent_minutes(tenant_id, [task]))
             |> Map.merge(%{
               blocks: Enum.map(details.blocks, &%{id: &1.id, title: &1.title}),
               activity:
                 Enum.map(
                   details.thread,
                   &%{kind: &1.kind, by: &1.author_name, text: &1.text, at: &1.at}
                 )
             })}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("change the task", error)
          end
        end)
      end
    end

    action :start_task, :map do
      description "Start a task given to the assistant: this conversation is kept on the task, so its time is counted, and the task becomes working."

      argument :task, :string, allow_nil?: false, description: "The task's id"

      run fn input, context ->
        with_context(context, "start_task", fn tenant_id, actor ->
          with {:ok, task} <- fetch(tenant_id, actor, input.arguments.task),
               {:ok, task} <- Tasks.start_by_assistant(task, actor),
               {:ok, task} <- Tasks.get(tenant_id, actor, task.id) do
            {:ok, format(task, %{})}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("start the task", error)
          end
        end)
      end
    end

    action :finish_task, :map do
      description "Finish a task given to the assistant with a short account of what was done; waiting: true when it needs someone's answer first (ask it in a message on the request)."

      argument :task, :string, allow_nil?: false, description: "The task's id"

      argument :result, :string,
        allow_nil?: false,
        description: "What was done, in a few sentences"

      argument :waiting, :boolean, description: "Waiting for someone's answer rather than done"

      run fn input, context ->
        with_context(context, "finish_task", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, task} <- fetch(tenant_id, actor, args.task),
               {:ok, task} <-
                 Tasks.finish_by_assistant(task, actor, args.result, args[:waiting] == true),
               {:ok, task} <- Tasks.get(tenant_id, actor, task.id) do
            {:ok, format(task, Tasks.agent_minutes(tenant_id, [task]))}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("finish the task", error)
          end
        end)
      end
    end

    action :list_pipeline_changes, :map do
      description "The pipeline revisions made for a task, or the tasks each revision of a pipeline was made for. Give task or pipeline."

      argument :task, :string, description: "The task's id"
      argument :pipeline, :string, description: "The pipeline's id or name"

      run fn input, context ->
        with_context(context, "list_pipeline_changes", fn tenant_id, actor ->
          args = input.arguments

          cond do
            args[:task] ->
              with {:ok, task} <- fetch(tenant_id, actor, args.task) do
                {:ok,
                 %{
                   task: task.id,
                   pipelines: Enum.map(PipelineChanges.for_task(task, actor), &range/1)
                 }}
              end

            args[:pipeline] ->
              with {:ok, pipeline} <- fetch_pipeline(tenant_id, actor, args.pipeline) do
                revisions =
                  tenant_id
                  |> PipelineChanges.for_pipeline(to_string(pipeline.id), actor)
                  |> Enum.sort_by(&elem(&1, 0), :desc)
                  |> Enum.map(fn {revision, links} ->
                    %{revision: revision, tasks: Enum.map(links, &link_format/1)}
                  end)

                {:ok, %{pipeline: pipeline.name, revisions: revisions}}
              end

            true ->
              {:error, "Give task or pipeline."}
          end
        end)
      end
    end

    action :link_pipeline_change, :map do
      description "Link pipeline revisions to the task they were made for, when a save was not linked or was linked to the wrong one. Tenant admin or developer."

      argument :task, :string, allow_nil?: false, description: "The task's id"
      argument :pipeline, :string, allow_nil?: false, description: "The pipeline's id or name"

      argument :from, :integer,
        allow_nil?: false,
        description: "The first revision made for the task"

      argument :to, :integer, description: "The last one; the first when left out"

      run fn input, context ->
        with_context(context, "link_pipeline_change", fn tenant_id, actor ->
          args = input.arguments
          to = args[:to] || args.from

          with {:ok, task} <- fetch(tenant_id, actor, args.task),
               {:ok, pipeline} <- fetch_pipeline(tenant_id, actor, args.pipeline),
               :ok <- revisions(args.from, to),
               :ok <- saved_revisions(pipeline, to),
               :ok <- link_all(tenant_id, actor, task, pipeline, args.from..to) do
            {:ok,
             %{
               task: task.id,
               pipelines: Enum.map(PipelineChanges.for_task(task, actor), &range/1)
             }}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("link the pipeline change", error)
          end
        end)
      end
    end

    action :unlink_pipeline_change, :map do
      description "Take pipeline revisions away from a task they were not made for. Tenant admin or developer."

      argument :task, :string, allow_nil?: false, description: "The task's id"
      argument :pipeline, :string, allow_nil?: false, description: "The pipeline's id or name"
      argument :from, :integer, allow_nil?: false, description: "The first revision"
      argument :to, :integer, description: "The last one; the first when left out"

      run fn input, context ->
        with_context(context, "unlink_pipeline_change", fn tenant_id, actor ->
          args = input.arguments
          to = args[:to] || args.from

          with {:ok, task} <- fetch(tenant_id, actor, args.task),
               {:ok, pipeline} <- fetch_pipeline(tenant_id, actor, args.pipeline),
               :ok <- revisions(args.from, to) do
            links =
              for range <- PipelineChanges.for_task(task, actor),
                  range.pipeline_id == pipeline.id,
                  link <- range.links,
                  link.revision in args.from..to,
                  do: link

            case Enum.find(
                   Enum.map(links, &PipelineChanges.unlink(tenant_id, &1.id, actor)),
                   &(&1 != :ok)
                 ) do
              nil ->
                {:ok,
                 %{
                   task: task.id,
                   unlinked: length(links),
                   pipelines: Enum.map(PipelineChanges.for_task(task, actor), &range/1)
                 }}

              {:error, error} ->
                failed("unlink the pipeline change", error)
            end
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("unlink the pipeline change", error)
          end
        end)
      end
    end

    action :plan_request, :map do
      description "The builder's plan of a request: check sections, add flows, set the estimate and decisions, and the scenarios it changes in its spec with their proof. Tenant admin, developer or builder; the requester may change scenarios."

      argument :request, :string, allow_nil?: false, description: "The request's id"

      argument :checked, {:array, :string},
        description: "Sections checked: request, systems, features, technical, files"

      argument :flows, {:array, :map}, description: "As update_request's flows"

      argument :estimate, :map, description: "{agent, people} in minutes, until in words"

      argument :analysis, :string,
        description:
          "What was found before the plan, in Markdown: how it works today, what is unclear"

      argument :no_tasks, :boolean, description: "true: the request is small and needs no tasks"

      argument :decisions, :string,
        description:
          "The plan, in Markdown: what changes where, what stays, what was agreed. Replaces the " <>
            "text: keep what stands there and add to it"

      argument :pipelines, {:array, :string},
        description: "With decisions: every pipeline the plan changes (id or name); links them"

      argument :expected_updated_at, :string,
        description: "With decisions or analysis over a text: get_request's updated_at"

      argument :yeses, {:array, :map},
        description: "Owners' yeses given elsewhere, {system, note}; not by the assistant"

      argument :handover, :string,
        description:
          "The hand-over message to the requester, in Markdown, for the builder to send from the " <>
            "Build dialog. Replaces what it held"

      argument :scenarios, {:array, :map},
        description:
          "What the request changes in its spec's scenarios, written there when built. " <>
            "Each: {kind: added | reworded | removed, scenario (the spec scenario's id, for reworded " <>
            "and removed), feature (the spec's or a new one; an added one without it stops the " <>
            "build), text (one sentence), given, then (lists), when, question, why, tests (ids of " <>
            "tests of the request's linked pipelines that prove it), note (what else shows it)}. " <>
            "With id (a row of get_request's scenario_changes) only the keys given change; " <>
            "{id, drop: true} removes the row."

      run fn input, context ->
        with_context(context, "plan_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, request} <- fetch_request(tenant_id, actor, args.request),
               :ok <- plan_read(request, args),
               {:ok, attrs} <- plan_attrs(request, actor, args),
               {:ok, attrs} <- put_yeses(attrs, request, actor, args[:yeses]),
               {:ok, pipelines} <- pipelines(tenant_id, actor, args[:pipelines]),
               {:ok, request} <- planned(request, actor, attrs, pipelines, args[:scenarios]) do
            # As the page and get_request: the plan is the builder's to read.
            builds? = RequestFlow.builder?(request, actor)

            {:ok,
             %{
               id: request.id,
               section_checks: request.section_checks,
               flows: request.flows,
               estimate: request.estimate,
               analysis: if(builds?, do: request.analysis),
               decisions: if(builds?, do: request.decisions),
               updated_at: request.updated_at,
               pipelines: drafts_of(request, actor, args),
               next: plan_next(request, actor, args),
               yeses: request.yeses,
               scenario_changes: request.scenario_changes,
               handover: request.handover_draft
             }}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("plan the request", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
    end
  end

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp failed(what, error) do
    ErrorLog.log(what, error)
    {:error, "Failed to #{what}: #{ErrorMessage.detailed(error)}"}
  end

  defp filters(tenant_id, actor, args) do
    with {:ok, system} <- maybe_system(tenant_id, actor, args[:system]),
         {:ok, person} <- maybe_person(tenant_id, actor, args[:person]) do
      {:ok,
       %{}
       |> put(:intake_id, args[:request])
       |> put(:system_id, system && system.id)
       |> put(:person, person && {person.id, person.user_id})
       |> put(:open, args[:open])}
    end
  end

  defp put(map, _key, nil), do: map
  defp put(map, _key, false), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp from(tenant_id, actor, args) do
    with {:ok, system} <- maybe_system(tenant_id, actor, args[:system]) do
      {:ok, %{} |> put(:intake_id, args[:request]) |> put(:system_id, system && system.id)}
    end
  end

  defp maybe_system(_tenant_id, _actor, nil), do: {:ok, nil}

  defp maybe_system(tenant_id, actor, id) do
    case Systems.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "System not found: #{id}"}
      other -> other
    end
  end

  defp maybe_person(_tenant_id, _actor, nil), do: {:ok, nil}

  defp maybe_person(tenant_id, actor, id) do
    case People.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Person not found: #{id}"}
      other -> other
    end
  end

  # "assistant", "nobody", a member by email or name, or a person in People.
  defp assignee(_tenant_id, _actor, nil), do: {:ok, %{}}
  defp assignee(_tenant_id, _actor, "assistant"), do: {:ok, %{for_assistant: true}}

  defp assignee(_tenant_id, _actor, "nobody"),
    do: {:ok, %{for_assistant: false, assignee_user_id: nil, assignee_person_id: nil}}

  defp assignee(tenant_id, actor, name) do
    wanted = String.downcase(String.trim(name))

    addresses? = MemberName.may_see_addresses?(actor, tenant_id)

    # By address only for whoever may see the addresses: for anyone else the
    # answer would tell whether an address is a member's.
    case Enum.find(Submissions.members(tenant_id, actor), &(String.downcase(&1.name) == wanted)) ||
           (addresses? && member_by_email(tenant_id, wanted)) || nil do
      %{id: user_id} ->
        {:ok, %{assignee_user_id: user_id}}

      nil ->
        assigned_person(tenant_id, actor, name, addresses?)
    end
  end

  defp assigned_person(tenant_id, actor, name, addresses?) do
    case People.get(tenant_id, actor, name) do
      # Their user, unless their login here was taken away.
      {:ok, %{id: id, user_id: user_id}} ->
        if InTenant.user?(user_id, tenant_id),
          do: {:ok, %{assignee_user_id: user_id}},
          else: {:ok, %{assignee_person_id: id}}

      {:ok, nil} ->
        {:error,
         "Nobody called #{name}: give a member's #{if addresses?, do: "email or "}name, " <>
           "a person in People, or \"assistant\""}

      error ->
        error
    end
  end

  defp member_by_email(tenant_id, email) do
    require Ash.Query

    Alternera.Accounts.User
    |> Ash.Query.filter(email == ^email)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{id: id}} -> Enum.find(Submissions.members(tenant_id), &(&1.id == id))
      _ -> nil
    end
  end

  defp fetch_pipeline(tenant_id, actor, id_or_name) do
    # A 16-character name casts as a raw id: only 36 characters are one.
    filter =
      case byte_size(id_or_name) == 36 && Ecto.UUID.cast(id_or_name) do
        {:ok, id} -> [id: id]
        _name -> [name: id_or_name]
      end

    case Ash.read(Ash.Query.filter_input(Alternera.Pipelines.Pipeline, filter),
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, [pipeline]} -> {:ok, pipeline}
      {:ok, []} -> {:error, "No pipeline #{id_or_name}."}
      {:ok, _several} -> {:error, "Several pipelines are called #{id_or_name}: give its id."}
      {:error, error} -> {:error, error}
    end
  end

  defp revisions(from, to) when from >= 1 and to >= from and to - from < 200, do: :ok

  defp revisions(_from, _to),
    do: {:error, "Give the revisions as numbers from 1, the first not after the last."}

  # A link names a revision the pipeline has had: none past its current one.
  defp saved_revisions(pipeline, to) when to <= pipeline.revision, do: :ok

  defp saved_revisions(pipeline, _to),
    do:
      {:error, "#{pipeline.name} is at revision #{pipeline.revision}: link no revision after it."}

  defp link_all(tenant_id, actor, task, pipeline, revisions) do
    Enum.reduce_while(revisions, :ok, fn revision, :ok ->
      attrs = %{task_id: task.id, pipeline_id: to_string(pipeline.id), revision: revision}

      case PipelineChanges.link(tenant_id, attrs, actor) do
        {:ok, _link} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp range(range) do
    %{
      pipeline: range.pipeline && range.pipeline.name,
      pipeline_id: range.pipeline_id,
      revisions: range.revisions,
      compare: %{from: range.from, to: range.to}
    }
  end

  defp link_format(link) do
    %{
      task: link.task_id,
      title: link.task && link.task.title,
      request: link.task && link.task.intake && link.task.intake.title,
      how: link.how
    }
  end

  defp fetch(tenant_id, actor, id) do
    case Tasks.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Task not found: #{id}"}
      other -> other
    end
  end

  defp fetch_request(tenant_id, actor, id) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Request not found: #{id}"}
      other -> other
    end
  end

  defp edit(tenant_id, actor, task, args) do
    with {:ok, who} <- assignee(tenant_id, actor, args[:assignee]) do
      attrs =
        %{}
        |> put(:title, args[:title])
        |> put(:notes, args[:notes])
        |> put(:due_on, args[:due_on])
        |> Map.merge(details(args))
        |> Map.merge(who)

      if attrs == %{}, do: {:ok, task}, else: Tasks.edit(task, actor, attrs)
    end
  end

  # The task's details from the arguments given; a list replaces the one before.
  defp details(args) do
    %{}
    |> put(:priority, args[:priority])
    |> put(:estimate_minutes, args[:estimate_minutes])
    |> put(:steps, args[:steps])
    |> put(:waits_on_ids, args[:waits_on])
  end

  defp comment(_task, _actor, nil), do: :ok

  defp comment(task, actor, text) do
    case Tasks.comment(task, actor, text) do
      {:ok, _entry} -> :ok
      error -> error
    end
  end

  defp state(task, _actor, %{state: nil}), do: {:ok, task}
  defp state(task, actor, %{state: :done} = args), do: Tasks.finish(task, actor, args[:minutes])

  defp state(task, actor, %{state: state}) when is_atom(state),
    do: Tasks.set_state(task, actor, state)

  defp state(task, _actor, _args), do: {:ok, task}

  # A plan over a text somebody wrote: the caller must have read that text.
  defp plan_read(request, args) do
    current = DateTime.to_iso8601(request.updated_at)

    cond do
      (args[:decisions] == nil or Plan.text(request) == nil) and
          (args[:analysis] == nil or Plan.analysis(request) == nil) ->
        :ok

      same_time?(args[:expected_updated_at], request.updated_at) ->
        :ok

      true ->
        Logger.warning("plan_request: the plan of #{request.id} would be replaced unread")

        {:error,
         "Nothing was saved: the request already has a text there (plan or analysis), which " <>
           "yours would replace. Read it with get_request, keep what it says, add yours, and send it with " <>
           "expected_updated_at (now #{current})."}
    end
  end

  defp same_time?(given, updated_at) when is_binary(given) do
    case DateTime.from_iso8601(given) do
      {:ok, given, _offset} -> DateTime.compare(given, updated_at) == :eq
      {:error, _unread} -> false
    end
  end

  defp same_time?(_none, _updated_at), do: false

  defp pipelines(tenant_id, actor, wanted) do
    wanted
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn id_or_name, {:ok, found} ->
      case fetch_pipeline(tenant_id, actor, id_or_name) do
        {:ok, pipeline} -> {:cont, {:ok, [pipeline | found]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # Linked, not only named on a flow or in an answer: once one is linked,
  # those are what the drafts are made of (`Drafts.wanted/2`).
  defp link_pipelines(request, actor, pipelines) do
    links = Submissions.resolve_links(request)
    held = for %{link: %{kind: :pipeline, target_id: id}} <- links, do: to_string(id)
    via = if conversation?(actor), do: :assistant, else: :manual

    pipelines
    |> Enum.uniq_by(& &1.id)
    |> Enum.reject(&(to_string(&1.id) in held))
    |> Enum.reduce_while(:ok, fn pipeline, :ok ->
      case Submissions.link(request, actor, :pipeline, to_string(pipeline.id), via: via) do
        {:ok, _link} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # The pipelines drafts would be made of, as the request's page names them.
  # Read again, with what this call linked.
  defp drafts_of(request, actor, args) do
    with true <- args[:decisions] != nil or args[:pipelines] != nil,
         {:ok, request} <- fetch_request(request.tenant_id, actor, request.id) do
      for {id, name} <- Drafts.wanted(request, Submissions.resolve_links(request)),
          do: %{id: id, name: name}
    else
      # Not asked for, or unread (logged where it was).
      _none -> nil
    end
  end

  # What the request's steps say comes next, once the analysis, the plan, its
  # tasks or its scenarios (and their tests) were written.
  defp plan_next(request, actor, args) do
    if Enum.any?(
         [:analysis, :decisions, :no_tasks, :scenarios],
         &(args[&1] not in [nil, false])
       ),
       do: RequestFlow.next(request.tenant_id, request.id, actor)
  end

  defp plan_attrs(request, actor, args) do
    checked = args[:checked] || []

    case checked -- @sections do
      [] ->
        {:ok, plan_changes(request, actor, checked, args)}

      unknown ->
        {:error,
         "Unknown sections #{Enum.join(unknown, ", ")}: use #{Enum.join(@sections, ", ")}"}
    end
  end

  defp plan_changes(request, actor, checked, args) do
    stamp = %{
      "state" => "checked",
      "by" => Submissions.user_name(actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    checks = Enum.reduce(checked, request.section_checks || %{}, &Map.put(&2, &1, stamp))

    checks =
      if args[:no_tasks],
        do: Plan.no_tasks_attrs(%{request | section_checks: checks}, stamp).section_checks,
        else: checks

    flows =
      for flow <- args[:flows] || [],
          do:
            Map.take(
              stringify(flow),
              ~w(starts_when name does from no_caller comes_through goes_through to pipeline_id)
            )

    %{}
    |> put(:section_checks, if(checked == [] and !args[:no_tasks], do: nil, else: checks))
    |> put(:flows, if(flows == [], do: nil, else: request.flows ++ flows))
    |> put(
      :estimate,
      args[:estimate] && estimate(request.estimate || %{}, stringify(args[:estimate]))
    )
    |> put(:decisions, args[:decisions])
    |> put(:analysis, args[:analysis])
    |> put(:handover_draft, args[:handover])
  end

  # The yeses go into the plan's one update. A person records them: the
  # assistant may not say someone agreed.
  defp put_yeses(attrs, _request, _actor, given) when given in [nil, []], do: {:ok, attrs}

  defp put_yeses(attrs, request, actor, given) do
    with :ok <- by_a_person(actor),
         {:ok, notes} <- yes_notes(request.tenant_id, actor, given),
         {:ok, yeses} <- Owners.with_yeses(request, actor, notes) do
      {:ok, Map.put(attrs, :yeses, yeses)}
    end
  end

  defp by_a_person(actor) do
    if conversation?(actor) do
      Logger.warning("[Assistant] refused: may not record an owner's yes")
      {:error, "the assistant may not record an owner's yes: ask a person to"}
    else
      :ok
    end
  end

  defp conversation?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

  # `%{system id => note}` from `[{system, note}]`.
  defp yes_notes(tenant_id, actor, given) do
    Enum.reduce_while(given, {:ok, %{}}, fn yes, {:ok, notes} ->
      yes = stringify(yes)

      case yes_system(tenant_id, actor, yes["system"]) do
        # Two for one system: the later would silently replace the earlier.
        {:ok, %{id: id, name: name}} when is_map_key(notes, id) ->
          {:halt, {:error, "#{name} is named twice in yeses: give one yes per system"}}

        {:ok, system} ->
          {:cont, {:ok, Map.put(notes, system.id, yes["note"])}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp yes_system(tenant_id, actor, system) when is_binary(system) and system != "",
    do: maybe_system(tenant_id, actor, system)

  defp yes_system(_tenant_id, _actor, _system),
    do: {:error, "each yes names its system, by key or id"}

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # The estimate with the tool's values over the stored ones. A field the
  # tool sets loses the text it was written as on the page
  # (`<field>_text`): that text would go on saying the old amount.
  defp estimate(stored, given) do
    stale = for {field, _value} <- given, do: field <> "_text"
    stored |> Map.drop(stale) |> Map.merge(given)
  end

  # The links, the plan and the scenarios in one transaction: a scenario that
  # is refused leaves the plan and its pipelines as they were.
  defp planned(request, actor, attrs, pipelines, scenarios) do
    Transaction.run([Intake, IntakeLink], fn ->
      with :ok <- link_pipelines(request, actor, pipelines),
           {:ok, request} <- plan(request, actor, attrs),
           {:ok, request} <- scenarios(request, actor, scenarios),
           do: request
    end)
  end

  # The plan is the builder's; a call that only changes scenarios writes
  # none, so the requester may make it.
  defp plan(request, _actor, attrs) when attrs == %{}, do: {:ok, request}
  defp plan(request, actor, attrs), do: Submissions.plan(request, actor, attrs)

  defp scenarios(request, _actor, given) when given in [nil, []], do: {:ok, request}

  defp scenarios(request, actor, given) do
    case ScenarioChanges.put_all(request, actor, given) do
      {:ok, request} -> {:ok, request}
      {:error, message} when is_binary(message) -> {:error, message}
      # Logged by `ScenarioChanges`.
      {:error, error} -> {:error, ScenarioChanges.error_message(error)}
    end
  end

  defp format(task, agent) do
    %{
      id: task.id,
      title: task.title,
      notes: task.notes,
      state: task.state,
      who: who(task),
      request: task.intake && %{id: task.intake.id, title: task.intake.title},
      system: task.system && %{id: task.system.id, key: task.system.key, name: task.system.name},
      due_on: task.due_on,
      priority: task.priority,
      estimate_minutes: task.estimate_minutes,
      steps: task.steps,
      waits_on: task.waits_on_ids,
      result: task.result,
      agent_minutes: Map.get(agent, task.id, 0),
      people_minutes: Tasks.person_minutes(task),
      done_at: task.done_at
    }
  end

  defp who(%{for_assistant: true}), do: "assistant"
  defp who(%{assignee_user: %{} = user}), do: Submissions.user_name(user)
  defp who(%{assignee_person: %{name: name}}), do: name
  defp who(_task), do: "nobody yet"
end
