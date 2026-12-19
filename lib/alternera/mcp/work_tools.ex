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
    * `plan_request`: the builder's review of each section, the flows, the
      estimate and what was decided (a tenant admin or the request's
      builder).

  Each tool runs as the key's user under the records' policies.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Work.Tasks

  @members [:tenant_admin, :test_admin, :log_viewer]
  @sections ~w(request systems technical files)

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

      run fn input, context ->
        with_context(context, "add_task", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, from} <- from(tenant_id, actor, args),
               {:ok, who} <- assignee(tenant_id, actor, args[:assignee]),
               attrs =
                 %{title: args.title, notes: args[:notes], due_on: args[:due_on]}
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
      description "Change a task: its title, notes, due date, who does it, or its state (not_started, working, waiting, done; done may record the minutes it took you)."

      argument :task, :string, allow_nil?: false, description: "The task's id"
      argument :title, :string
      argument :notes, :string
      argument :due_on, :date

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
               {:ok, task} <- Tasks.get(tenant_id, actor, task.id) do
            {:ok, format(task, Tasks.agent_minutes(tenant_id, [task]))}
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

    action :plan_request, :map do
      description "The builder's plan of a request: check a section or ask about it, add flows, set the estimate, write what was decided. A tenant admin or the request's builder."

      argument :request, :string, allow_nil?: false, description: "The request's id"

      argument :checked, {:array, :string},
        description: "Sections that look right: request, systems, technical, files"

      argument :flows, {:array, :map}, description: "Flows to add, each {starts_when, name, does}"

      argument :estimate, :map,
        description: "{agent, people} in minutes, until as words (\"5 working days\")"

      argument :decisions, :string,
        description: "What was decided while scoping, as prose; replaces what is there"

      argument :yeses, {:array, :map},
        description:
          "Owners' yeses given elsewhere: [{system, note}]; a person's, not the assistant's"

      run fn input, context ->
        with_context(context, "plan_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, request} <- fetch_request(tenant_id, actor, args.request),
               {:ok, attrs} <- plan_attrs(request, actor, args),
               {:ok, yeses} <- yeses(tenant_id, actor, args[:yeses]),
               {:ok, request} <- Owners.record_yeses(request, actor, yeses),
               {:ok, request} <- Submissions.plan(request, actor, attrs) do
            {:ok,
             %{
               id: request.id,
               review: request.review,
               flows: request.flows,
               estimate: request.estimate,
               decisions: request.decisions,
               yeses: request.yeses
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
      {:error, "Error processing request: #{Exception.message(error)}"}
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

    case Enum.find(Submissions.members(tenant_id), &(String.downcase(&1.name) == wanted)) ||
           member_by_email(tenant_id, wanted) do
      %{id: user_id} ->
        {:ok, %{assignee_user_id: user_id}}

      nil ->
        case People.get(tenant_id, actor, name) do
          {:ok, %{user_id: user_id}} when is_binary(user_id) ->
            {:ok, %{assignee_user_id: user_id}}

          {:ok, %{id: id}} ->
            {:ok, %{assignee_person_id: id}}

          {:ok, nil} ->
            {:error,
             "Nobody called #{name}: give a member's email or name, a person in People, or \"assistant\""}

          error ->
            error
        end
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
        |> Map.merge(who)

      if attrs == %{}, do: {:ok, task}, else: Tasks.edit(task, actor, attrs)
    end
  end

  defp state(task, _actor, %{state: nil}), do: {:ok, task}
  defp state(task, actor, %{state: :done} = args), do: Tasks.finish(task, actor, args[:minutes])

  defp state(task, actor, %{state: state}) when is_atom(state),
    do: Tasks.set_state(task, actor, state)

  defp state(task, _actor, _args), do: {:ok, task}

  # `%{system id => note}` from `[{system, note}]`. A person records a yes: the
  # assistant may not say someone agreed.
  defp yeses(_tenant_id, _actor, blank) when blank in [nil, []], do: {:ok, %{}}

  defp yeses(tenant_id, actor, given) do
    if assistant?(actor) do
      Logger.warning("[Assistant] refused: may not record an owner's yes")
      {:error, "the assistant may not record an owner's yes: ask a person to"}
    else
      Enum.reduce_while(given, {:ok, %{}}, fn yes, {:ok, kept} ->
        yes = stringify(yes)

        case maybe_system(tenant_id, actor, yes["system"]) do
          {:ok, %{id: id}} -> {:cont, {:ok, Map.put(kept, id, blank_to_nil(yes["note"]))}}
          {:ok, nil} -> {:halt, {:error, "Each yes names its system"}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  defp blank_to_nil(text) when is_binary(text),
    do: if(String.trim(text) == "", do: nil, else: String.trim(text))

  defp blank_to_nil(_text), do: nil

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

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

    review = Enum.reduce(checked, request.review || %{}, &Map.put(&2, &1, stamp))

    flows =
      for flow <- args[:flows] || [],
          do: Map.take(stringify(flow), ["starts_when", "name", "does"])

    %{}
    |> put(:review, if(checked == [], do: nil, else: review))
    |> put(:flows, if(flows == [], do: nil, else: request.flows ++ flows))
    |> put(
      :estimate,
      args[:estimate] && Map.merge(request.estimate || %{}, stringify(args[:estimate]))
    )
    |> put(:decisions, args[:decisions])
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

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
