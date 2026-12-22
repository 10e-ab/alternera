defmodule Alternera.Mcp.IntakeTools do
  @moduledoc """
  MCP tools for intake (spec 071, FR-020): the forms a tenant files
  requests for integration work against (intake types and their versions),
  and the intakes themselves, from draft to result.

  Each tool runs as the key's user through `Intakes.Types` and
  `Intakes.Submissions`, as the Intake screen does, so the resources'
  policies decide and the two cannot differ: every role reads, starts an
  intake and edits and submits its own; a tenant admin writes the forms,
  moves intakes along the flow, assigns and links. The policies here only
  keep a key below tenant admin off the tools that are a tenant admin's
  alone.

  Answers that name a record (system, environment, pipeline, API
  definition fields) take an id or a name (a system's key too) and are
  stored as `%{"id", "name"}`; a name the tenant has none of is refused.
  `update_intake` merges the given answers into the draft's and returns
  the required fields still unanswered (`missing_required`); it never
  submits. After the first submit the answers are never locked:
  `update_intake` puts the change into the request's draft change
  (`Intakes.Versions`), `save_request_change` saves it as the next version
  (with why, and a start day for a coming change) and
  `discard_request_change` throws it away. An assistant conversation's key
  reads the saved version only and suggests changes on a message
  (`suggest_answers`) instead. `list_request_versions` lists the versions
  and the coming changes.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog

  @list_limit 100

  actions do
    action :list_intake_types, :map do
      description "List the intake types (forms)."

      argument :include_archived, :boolean, default: false, description: "Also archived ones"

      run fn input, context ->
        with_context(context, "list_intake_types", fn tenant_id, actor ->
          case Types.list(tenant_id, actor, include_archived: input.arguments.include_archived) do
            {:ok, types} -> {:ok, %{intake_types: Enum.map(types, &format_type/1)}}
            {:error, error} -> failed("list the intake types", error)
          end
        end)
      end
    end

    action :get_intake_type, :map do
      description "An intake type with the fields of its current or a given version."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :version, :integer, description: "Version number (default: current)"

      run fn input, context ->
        with_context(context, "get_intake_type", fn tenant_id, actor ->
          with {:ok, type} <- fetch_type(tenant_id, actor, input.arguments.type),
               {:ok, versions} <- Types.versions(type, actor),
               {:ok, version} <-
                 pick_version(versions, input.arguments[:version] || type.current_version) do
            {:ok,
             type
             |> format_type()
             |> Map.merge(%{
               versions: versions |> Enum.map(& &1.number) |> Enum.sort(),
               version: version && version.number,
               fields: if(version, do: version.fields, else: [])
             })}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("read the intake type", error)
          end
        end)
      end
    end

    action :save_intake_type, :map do
      description """
      Create an intake type, or change one: name, key, description, and fields (a new version
      when they differ). Fields: [{key, label, type, required, help, section, options,
      max_length, min, max, show_when: {field, values}}]; types: #{Enum.join(Form.types(), ", ")};
      section: the request page's tab, #{Enum.map_join(Form.sections(), ", ", &elem(&1, 1))}.
      """

      argument :type, :string, description: "Id or key of the type to change; none creates"
      argument :name, :string
      argument :key, :string
      argument :description, :string
      argument :fields, {:array, :map}, description: "All fields, in order (omit to keep)"
      argument :note, :string, description: "What changed"

      argument :decision_keys, {:array, :string},
        description:
          "The keys whose change asks the deciders for a fresh yes: question keys, _systems, _data_rows (omit to keep; default _systems and _data_rows)"

      run fn input, context ->
        with_context(context, "save_intake_type", fn tenant_id, actor ->
          args = input.arguments

          attrs =
            args
            |> Map.take([:name, :key, :description, :decision_keys])
            |> Map.reject(&is_nil(elem(&1, 1)))

          case find_type(tenant_id, actor, args[:type]) do
            {:ok, nil} ->
              attrs =
                attrs
                |> Map.put_new_lazy(:key, fn -> new_key(args[:type], args[:name]) end)
                |> Map.put_new(:name, args[:type])

              case Types.create(tenant_id, actor, attrs, args[:fields] || [],
                     note: args[:note],
                     decision_keys: args[:decision_keys]
                   ) do
                {:ok, type} -> {:ok, Map.put(format_type(type), :created, true)}
                {:error, error} -> failed("create the intake type", error)
              end

            {:ok, type} ->
              case Types.save(type, actor, attrs, args[:fields], args[:note]) do
                {:ok, type, version} ->
                  {:ok, Map.put(format_type(type), :new_version, version && version.number)}

                {:error, error} ->
                  failed("save the intake type", error)
              end

            {:error, error} ->
              failed("read the intake type", error)
          end
        end)
      end
    end

    action :archive_intake_type, :map do
      description "Archive an intake type (no new intakes), or restore it."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :restore, :boolean, default: false

      run fn input, context ->
        with_context(context, "archive_intake_type", fn tenant_id, actor ->
          change = if input.arguments.restore, do: &Types.restore/2, else: &Types.archive/2

          with {:ok, type} <- fetch_type(tenant_id, actor, input.arguments.type),
               {:ok, type} <- change.(type, actor) do
            {:ok, format_type(type)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("archive the intake type", error)
          end
        end)
      end
    end

    action :copy_intake_type, :map do
      description "Copy an intake type with its current fields."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :name, :string
      argument :key, :string

      run fn input, context ->
        with_context(context, "copy_intake_type", fn tenant_id, actor ->
          attrs = input.arguments |> Map.take([:name, :key]) |> Map.reject(&is_nil(elem(&1, 1)))

          with {:ok, type} <- fetch_type(tenant_id, actor, input.arguments.type),
               {:ok, copy} <- Types.copy(type, actor, attrs) do
            {:ok, format_type(copy)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("copy the intake type", error)
          end
        end)
      end
    end

    action :list_intakes, :map do
      description "List intakes, newest first."

      argument :status, :string, description: Enum.join(Flow.statuses(), ", ")
      argument :type, :string, description: "Type id or key"
      argument :requester, :string, description: "User id, email or me"
      argument :assignee, :string, description: "User id, email, me or none"
      argument :system, :string, description: "System id or key"
      argument :search, :string, description: "Text in the title or answers"

      argument :limit, :integer, default: 50, constraints: [min: 1, max: @list_limit]

      run fn input, context ->
        with_context(context, "list_intakes", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, filters} <- list_filters(tenant_id, actor, args),
               {:ok, intakes} <- Submissions.list(tenant_id, actor, filters) do
            {:ok, %{intakes: Enum.map(intakes, &format_row/1), count: length(intakes)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the intakes", error)
          end
        end)
      end
    end

    action :get_intake, :map do
      description "An intake: answers in form order, missing required fields, history, links."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      argument :format, :string,
        default: "json",
        description: "json, or brief: the Markdown brief, with an unanswered list to ask about"

      run fn input, context ->
        with_context(context, "get_intake", fn tenant_id, actor ->
          case fetch_intake(tenant_id, actor, input.arguments.intake) do
            {:ok, intake} ->
              if input.arguments.format in ["brief", "markdown"],
                do: {:ok, %{markdown: markdown(intake, tenant_id)}},
                else: {:ok, format_intake(intake, tenant_id)}

            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              failed("read the intake", error)
          end
        end)
      end
    end

    action :start_intake, :map do
      description "Start an intake (a draft) of a type, with any answers known."

      argument :type, :string, allow_nil?: false, description: "Type id or key"
      argument :title, :string, allow_nil?: false
      argument :answers, :map, default: %{}, description: "Field key to answer"

      run fn input, context ->
        with_context(context, "start_intake", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, type} <- fetch_type(tenant_id, actor, args.type),
               {:ok, version} <- Types.current_version(type, actor),
               :ok <- has_version(version, type),
               {:ok, answers, unknown} <- resolve_answers(tenant_id, version.fields, args.answers),
               {:ok, intake} <- Submissions.start(tenant_id, actor, type.id, args.title, answers) do
            {:ok, saved(intake, version.fields, unknown)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("start the intake", error)
          end
        end)
      end
    end

    action :update_intake, :map do
      description """
      Change the title or answers of a request; the answers merge into the existing ones
      (null clears one). After the first submit the change goes into the request's draft
      change. Never submits.
      """

      argument :intake, :string, allow_nil?: false, description: "Intake id"
      argument :title, :string
      argument :description, :string, description: "One sentence under the title"
      argument :answers, :map, default: %{}, description: "Field key to answer"

      argument :systems, {:array, :map},
        description:
          "Replaces the list: [{id: system id, role: sends|receives|looked_up|between|other}]; between: a queue"

      argument :flows, {:array, :map},
        description:
          "Replaces: [{starts_when, name, does, from, comes_through, goes_through, to, pipeline_id}]; from/to: id lists, []: Alternera"

      argument :data_rows, {:array, :map},
        description: "Replaces the list: [{what, from, to, sensitivity, note}]"

      run fn input, context ->
        with_context(context, "update_intake", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               fields = intake.intake_type_version.fields,
               {:ok, given, unknown} <- resolve_answers(tenant_id, fields, args.answers),
               answers = merge_answers(intake.answers, given, args.answers),
               attrs =
                 args
                 |> Map.take([:description, :systems, :flows, :data_rows])
                 |> Map.reject(fn {_key, value} -> is_nil(value) end)
                 |> Map.merge(%{answers: answers, title: args[:title] || intake.title}),
               {:ok, result} <- write(intake, actor, attrs) do
            {:ok, result_of(result, intake, fields, unknown)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("save the intake", error)
          end
        end)
      end
    end

    action :list_request_versions, :map do
      description "A request's versions (newest first: why, who, what changed), coming changes and, for its editors, the unsaved draft change."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      run fn input, context ->
        with_context(context, "list_request_versions", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.intake),
               {:ok, %{saved: saved, coming: coming}} <- Versions.list(intake, actor),
               {:ok, draft} <- Versions.draft(intake, actor) do
            {:ok,
             %{
               id: intake.id,
               version: intake.version,
               built_version: intake.built_version,
               yes_needed_from_version: intake.decision_version,
               versions: Enum.map(saved, &format_version/1),
               coming: Enum.map(coming, &format_version/1),
               draft_change:
                 draft &&
                   %{
                     values: draft.values,
                     changed_by: draft.marks,
                     started_at: draft.inserted_at
                   }
             }}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the versions", error)
          end
        end)
      end
    end

    action :save_request_change, :map do
      description "Save a request's draft change as its next version, saying why; with starts_on (YYYY-MM-DD) after today it is a coming change instead, made current on that day."

      argument :intake, :string, allow_nil?: false, description: "Intake id"
      argument :why, :string, allow_nil?: false
      argument :starts_on, :date, description: "The day a coming change starts"

      run fn input, context ->
        with_context(context, "save_request_change", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               {:ok, result} <-
                 Versions.save(intake, actor,
                   why: args.why,
                   starts_on: args[:starts_on],
                   source: %{"kind" => "person", "label" => "over MCP"}
                 ) do
            case result do
              %{version: version} ->
                {:ok, %{id: intake.id, version: version.number, needs_yes: version.decision_keys}}

              %{coming: coming} ->
                {:ok, %{id: intake.id, coming: format_version(coming)}}
            end
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("save the change", error)
          end
        end)
      end
    end

    action :discard_request_change, :map do
      description "Throw away a request's unsaved draft change."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      run fn input, context ->
        with_context(context, "discard_request_change", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.intake),
               :ok <- Versions.discard(intake, actor) do
            {:ok, %{id: intake.id, discarded: true}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("discard the change", error)
          end
        end)
      end
    end

    action :submit_intake, :map do
      description "Submit a draft: it becomes version 1."

      argument :intake, :string, allow_nil?: false, description: "Intake id"
      argument :note, :string, description: "A note with the submit"

      run fn input, context ->
        with_context(context, "submit_intake", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.intake),
               {:ok, submitted} <-
                 Submissions.submit(intake, actor, %{}, nil, input.arguments[:note]) do
            {:ok, %{id: submitted.id, status: submitted.status}}
          else
            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              case Submissions.field_errors(error) do
                errors when errors == %{} ->
                  failed("submit the intake", error)

                errors ->
                  Logger.warning("Failed to submit the intake: #{inspect(errors)}")
                  {:error, "The intake was not submitted: " <> field_messages(errors)}
              end
          end
        end)
      end
    end

    action :change_intake_status, :map do
      description "Move an intake along the flow, with a note."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      argument :to, :atom do
        allow_nil? false
        constraints one_of: Flow.statuses()
      end

      argument :note, :string

      run fn input, context ->
        with_context(context, "change_intake_status", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               {:ok, moved} <- Submissions.transition(intake, actor, args.to, args[:note]) do
            {:ok, %{id: moved.id, status: moved.status}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("change the intake's status", error)
          end
        end)
      end
    end

    action :assign_intake, :map do
      description "Assign an intake's builder, or unassign."

      argument :intake, :string, allow_nil?: false, description: "Intake id"
      argument :assignee, :string, description: "User id, email, name, me or none"

      run fn input, context ->
        with_context(context, "assign_intake", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               {:ok, user_id} <- assignee(tenant_id, actor, args[:assignee]),
               {:ok, assigned} <- Submissions.assign(intake, actor, user_id) do
            {:ok, %{id: assigned.id, assignee_id: assigned.assignee_id}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("assign the intake", error)
          end
        end)
      end
    end

    action :link_intake, :map do
      description "Link what came of an intake to it."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      argument :kind, :atom do
        allow_nil? false
        constraints one_of: IntakeLink.kinds()
      end

      argument :target, :string, allow_nil?: false, description: "Its id or name"

      run fn input, context ->
        with_context(context, "link_intake", fn tenant_id, actor ->
          args = input.arguments
          via = if assistant?(actor), do: :assistant, else: :manual

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               {:ok, id, _name} <- find_record(tenant_id, args.kind, args.target),
               {:ok, link} <- Submissions.link(intake, actor, args.kind, id, via: via) do
            {:ok,
             %{id: link.id, kind: link.kind, target_id: link.target_id, name: link.target_name}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("link to the intake", error)
          end
        end)
      end
    end

    action :unlink_intake, :map do
      description "Remove a link from an intake; the object stays."

      argument :intake, :string, allow_nil?: false, description: "Intake id"

      argument :kind, :atom do
        allow_nil? false
        constraints one_of: IntakeLink.kinds()
      end

      argument :target, :string, allow_nil?: false, description: "Its id or name"

      run fn input, context ->
        with_context(context, "unlink_intake", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.intake),
               {:ok, link} <- find_link(intake, args.kind, args.target),
               :ok <- Submissions.unlink(link, actor) do
            {:ok, %{unlinked: true, kind: link.kind, target_id: link.target_id}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("unlink from the intake", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Every member reads, starts and edits their own; the resources'
    # policies refuse another's.
    policy action([
             :list_intake_types,
             :get_intake_type,
             :list_intakes,
             :get_intake,
             :start_intake,
             :update_intake,
             :submit_intake
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([
             :save_intake_type,
             :archive_intake_type,
             :copy_intake_type,
             :change_intake_status,
             :assign_intake,
             :link_intake,
             :unlink_intake
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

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

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

  defp find_type(_tenant_id, _actor, nil), do: {:ok, nil}
  defp find_type(_tenant_id, _actor, ""), do: {:ok, nil}
  defp find_type(tenant_id, actor, id_or_key), do: Types.get(tenant_id, actor, id_or_key)

  defp fetch_type(tenant_id, actor, id_or_key) do
    case Types.get(tenant_id, actor, id_or_key) do
      {:ok, nil} -> {:error, "Intake type not found: #{id_or_key}"}
      other -> other
    end
  end

  # A new type's key: the one named when it is not an id, else from the name.
  defp new_key(type, name) do
    if is_binary(type) and type != "" and Ecto.UUID.cast(type) == :error,
      do: type,
      else: Types.suggest_key(name)
  end

  defp pick_version(_versions, 0), do: {:ok, nil}

  defp pick_version(versions, number) do
    case Enum.find(versions, &(&1.number == number)) do
      nil -> {:error, "The type has no version #{number}"}
      version -> {:ok, version}
    end
  end

  defp has_version(nil, type), do: {:error, "Intake type #{type.key} has no fields yet"}
  defp has_version(_version, _type), do: :ok

  defp fetch_intake(tenant_id, actor, id) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Intake not found: #{id}"}
      other -> other
    end
  end

  defp list_filters(tenant_id, actor, args) do
    with {:ok, type_id} <- type_filter(tenant_id, actor, args[:type]),
         {:ok, requester} <- user_filter(tenant_id, actor, args[:requester]),
         {:ok, assignee} <- user_filter(tenant_id, actor, args[:assignee]),
         {:ok, system_id} <- system_filter(tenant_id, actor, args[:system]) do
      {:ok,
       %{
         status: args[:status],
         intake_type_id: type_id,
         requester_id: requester,
         assignee_id: assignee,
         system_id: system_id,
         search: args[:search],
         limit: args.limit
       }}
    end
  end

  defp type_filter(_tenant_id, _actor, blank) when blank in [nil, ""], do: {:ok, nil}

  defp type_filter(tenant_id, actor, type) do
    with {:ok, type} <- fetch_type(tenant_id, actor, type), do: {:ok, type.id}
  end

  defp user_filter(_tenant_id, _actor, blank) when blank in [nil, ""], do: {:ok, nil}
  defp user_filter(_tenant_id, _actor, "none"), do: {:ok, "none"}
  defp user_filter(tenant_id, actor, value), do: find_user(tenant_id, actor, value)

  defp system_filter(_tenant_id, _actor, blank) when blank in [nil, ""], do: {:ok, nil}

  defp system_filter(tenant_id, _actor, value) do
    with {:ok, id, _name} <- find_record(tenant_id, :system, value), do: {:ok, id}
  end

  defp assignee(_tenant_id, _actor, blank) when blank in [nil, "", "none"], do: {:ok, nil}
  defp assignee(tenant_id, actor, value), do: find_user(tenant_id, actor, value)

  # A member of the tenant by id, email or name; `me` is the key's user.
  defp find_user(_tenant_id, actor, "me") do
    case actor do
      %{id: id} when is_binary(id) -> {:ok, id}
      _ -> {:error, "me names no user here"}
    end
  end

  defp find_user(tenant_id, _actor, value) do
    wanted = value |> String.trim() |> String.downcase()

    Alternera.Accounts.UserTenantMembership
    |> Ash.Query.filter(tenant_id == ^tenant_id and disabled == false)
    |> Ash.Query.load(:user)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, memberships} ->
        users = memberships |> Enum.map(& &1.user) |> Enum.reject(&is_nil/1)

        found =
          Enum.find(users, &(&1.id == value)) ||
            Enum.find(users, &(String.downcase(to_string(&1.email)) == wanted)) ||
            Enum.find(users, &(String.downcase(Submissions.user_name(&1)) == wanted))

        if found, do: {:ok, found.id}, else: {:error, "No member of the tenant is #{value}"}

      {:error, error} ->
        Logger.error(
          "Intake tools: failed to read the members of #{tenant_id}: #{inspect(error)}"
        )

        {:error, "The tenant's members could not be read"}
    end
  end

  # The answers in their stored shape, a reference field's answer looked up
  # by id or name; the keys the version has no field for are returned apart.
  defp resolve_answers(tenant_id, fields, answers) do
    answers = Map.new(answers || %{}, fn {key, value} -> {to_string(key), value} end)
    by_key = Map.new(fields, &{&1["key"], &1})
    unknown = answers |> Map.keys() |> Enum.reject(&Map.has_key?(by_key, &1)) |> Enum.sort()

    answers
    |> Enum.filter(fn {key, _value} -> Map.has_key?(by_key, key) end)
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case resolve_answer(tenant_id, by_key[key], value) do
        {:ok, resolved} -> {:cont, {:ok, Map.put(acc, key, resolved)}}
        {:error, message} -> {:halt, {:error, "#{by_key[key]["label"]}: #{message}"}}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, resolved, unknown}
      error -> error
    end
  end

  @reference_kinds %{
    "system" => :system,
    "environment" => :environment,
    "pipeline" => :pipeline,
    "api_definition" => :api_definition
  }

  defp resolve_answer(tenant_id, %{"type" => type}, value)
       when is_map_key(@reference_kinds, type) do
    reference =
      case value do
        %{} = map -> map["id"] || map[:id] || map["name"] || map[:name]
        other -> other
      end

    case reference do
      blank when blank in [nil, ""] ->
        {:ok, nil}

      text when is_binary(text) ->
        with {:ok, id, name} <- find_record(tenant_id, @reference_kinds[type], text),
             do: {:ok, %{"id" => id, "name" => name}}

      other ->
        {:error, "#{inspect(other)} is not an id or a name"}
    end
  end

  defp resolve_answer(_tenant_id, _field, value), do: {:ok, value}

  # A record of `kind` by id or name (a system by its key too).
  defp find_record(tenant_id, kind, value) do
    value = String.trim(value)

    with {:ok, nil} <- by_id(tenant_id, kind, value),
         {:ok, nil} <- by_system_key(tenant_id, kind, value),
         {:ok, nil} <- by_name(tenant_id, kind, value) do
      {:error,
       "no #{kind |> Links.kind_label() |> label_text()} of the tenant is #{inspect(value)}"}
    end
  end

  defp by_id(tenant_id, kind, value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} ->
        case Links.name(tenant_id, kind, id) do
          {:ok, nil} -> {:ok, nil}
          {:ok, name} -> {:ok, id, name}
          {:error, _logged} -> {:error, "the #{kind} could not be read"}
        end

      :error ->
        {:ok, nil}
    end
  end

  defp by_system_key(tenant_id, :system, value) do
    case Systems.get(tenant_id, Alternera.SystemActor.new(), value) do
      {:ok, %{id: id, name: name}} ->
        {:ok, id, name}

      {:ok, nil} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error("Intake tools: failed to read system #{value}: #{inspect(error)}")
        {:error, "the system could not be read"}
    end
  end

  defp by_system_key(_tenant_id, _kind, _value), do: {:ok, nil}

  defp by_name(tenant_id, kind, value) do
    {resource, field} = Links.source(kind)

    resource
    |> Ash.Query.do_filter(%{field => value})
    |> Ash.Query.select([:id, field])
    |> Ash.Query.limit(2)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        {:ok, nil}

      {:ok, [record]} ->
        {:ok, record.id, to_string(Map.get(record, field))}

      {:ok, _many} ->
        {:error,
         "more than one #{kind |> Links.kind_label() |> label_text()} is called #{inspect(value)}; give its id"}

      {:error, error} ->
        Logger.error(
          "Intake tools: failed to look up #{kind} #{inspect(value)}: #{inspect(error)}"
        )

        {:error, "the #{kind} could not be read"}
    end
  end

  defp label_text(label), do: String.downcase(label)

  # A key the caller set to null is cleared; the rest merge.
  defp merge_answers(existing, given, raw) do
    cleared = for {key, nil} <- raw || %{}, do: to_string(key)
    existing |> Map.drop(cleared) |> Map.merge(given)
  end

  # A draft is written directly; after the first submit the change goes
  # into the draft change, which only a person (not the assistant) holds.
  defp write(intake, actor, attrs) do
    cond do
      Flow.direct?(intake.status) ->
        Submissions.save(intake, actor, attrs)

      assistant?(actor) ->
        {:error,
         "The request was submitted: its answers change in a version a person saves. " <>
           "Suggest the change on a message with suggest_answers instead."}

      true ->
        values =
          attrs
          |> Map.take([:title, :description, :systems, :flows, :data_rows])
          |> Map.new(fn {key, value} -> {"_" <> Atom.to_string(key), value} end)
          |> Map.merge(attrs.answers)

        with {:ok, draft} <- Versions.put(intake, actor, values) do
          {:ok, {:draft, draft}}
        end
    end
  end

  defp result_of({:draft, draft}, intake, fields, unknown) do
    intake
    |> Versions.view(draft)
    |> saved(fields, unknown)
    |> Map.merge(%{
      draft_change: draft != nil,
      changed: if(draft, do: Map.keys(draft.values), else: []),
      next: "save_request_change with why, or discard_request_change"
    })
  end

  defp result_of(intake, _before, fields, unknown), do: saved(intake, fields, unknown)

  defp format_version(version) do
    %{
      id: version.id,
      number: version.number,
      state: version.state,
      why: version.why,
      starts_on: version.starts_on,
      by: version.author_name,
      at: version.applied_at || version.inserted_at,
      source: version.source,
      needs_yes_for: version.decision_keys,
      changes: version.changes
    }
  end

  defp saved(intake, fields, unknown) do
    %{
      id: intake.id,
      title: intake.title,
      status: intake.status,
      answers: intake.answers,
      missing_required: missing(fields, intake.answers)
    }
    |> then(fn result ->
      if unknown == [], do: result, else: Map.put(result, :unknown_fields, unknown)
    end)
  end

  defp missing(fields, answers) do
    labels = Map.new(fields, &{&1["key"], &1["label"]})
    fields |> Answers.missing_required(answers) |> Enum.map(&%{key: &1, label: labels[&1]})
  end

  defp field_messages(errors),
    do: errors |> Enum.sort() |> Enum.map_join("; ", fn {key, message} -> "#{key} #{message}" end)

  defp find_link(intake, kind, target) do
    target = String.trim(target)

    case Enum.find(
           intake.links,
           &(&1.kind == kind and (&1.target_id == target or &1.target_name == target))
         ) do
      nil -> {:error, "The intake has no #{kind} link to #{inspect(target)}"}
      link -> {:ok, link}
    end
  end

  defp markdown(intake, tenant_id) do
    fields = intake.intake_type_version.fields

    Markdown.render(intake,
      removed: Submissions.removed_references(fields, intake.answers, tenant_id),
      members: member_names(tenant_id)
    )
  end

  defp member_names(tenant_id), do: Map.new(Submissions.members(tenant_id), &{&1.id, &1.name})

  defp format_type(type) do
    %{
      id: type.id,
      key: type.key,
      name: type.name,
      description: type.description,
      current_version: type.current_version,
      archived: not is_nil(type.archived_at),
      shipped: type.default_key
    }
  end

  defp format_row(intake) do
    %{
      id: intake.id,
      title: intake.title,
      type: intake.intake_type && intake.intake_type.key,
      status: intake.status,
      requester: user(intake.requester),
      assignee: user(intake.assignee),
      submitted_at: intake.submitted_at,
      updated_at: intake.updated_at
    }
  end

  defp format_intake(intake, tenant_id) do
    fields = intake.intake_type_version.fields
    answers = intake.answers
    members = member_names(tenant_id)
    labels = Map.new(fields, &{&1["key"], &1["label"]})
    removed = Submissions.removed_references(fields, answers, tenant_id)

    %{
      id: intake.id,
      title: intake.title,
      type: %{key: intake.intake_type.key, name: intake.intake_type.name},
      type_version: intake.intake_type_version.number,
      version: intake.version,
      built_version: intake.built_version,
      status: intake.status,
      next_statuses: Flow.next(intake.status),
      direct_edit: Flow.direct?(intake.status),
      coming_changes:
        case Versions.list(intake, Alternera.SystemActor.new()) do
          {:ok, %{coming: coming}} ->
            Enum.map(coming, &Map.take(format_version(&1), [:id, :starts_on, :why, :changes]))

          {:error, error} ->
            Logger.error("Failed to list the coming changes of #{intake.id}: #{inspect(error)}")
            []
        end,
      requester: user(intake.requester),
      assignee: user(intake.assignee),
      submitted_at: intake.submitted_at,
      description: intake.description,
      systems: intake.systems,
      flows: intake.flows,
      checks: intake.checks || [],
      data_rows: intake.data_rows,
      drafted_by_assistant: intake.drafted_fields,
      answers:
        for field <- fields, Form.visible?(field, answers) do
          value = Map.get(answers, field["key"])

          %{
            key: field["key"],
            label: field["label"],
            type: field["type"],
            section: Form.tab_name(Form.tab(field)),
            value: value
          }
          |> then(&if(removed[field["key"]], do: Map.put(&1, :removed, true), else: &1))
        end,
      missing_required: missing(fields, answers),
      history:
        Enum.map(intake.events || [], fn event ->
          %{
            at: event.inserted_at,
            by: if(event.actor, do: Submissions.user_name(event.actor), else: "The system"),
            what: Markdown.describe(event, labels, members)
          }
        end),
      links:
        intake
        |> Submissions.resolve_links()
        |> Enum.map(fn %{link: link, exists?: exists?, name: name} ->
          %{
            kind: link.kind,
            target_id: link.target_id,
            name: name,
            exists: exists?,
            via: link.via
          }
        end)
    }
  end

  defp user(nil), do: nil
  defp user(user), do: %{id: user.id, name: Submissions.user_name(user)}
end
