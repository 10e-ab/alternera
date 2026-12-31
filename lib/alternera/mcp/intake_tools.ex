defmodule Alternera.Mcp.IntakeTools do
  @moduledoc """
  MCP tools for intake (spec 071, FR-020): the forms a tenant files
  requests for integration work against (intake types and their versions),
  and the intakes themselves, from draft to result.

  Each tool runs as the key's user through `Intakes.Types` and
  `Intakes.Submissions`, as the Intake screen does, so the resources'
  policies decide and the two cannot differ: every role reads, starts an
  intake and edits and submits its own; a tenant admin or a developer
  writes the forms, moves intakes along the flow, assigns and links. The
  policies here only keep a key below developer off the tools that are
  theirs alone.

  Answers that name a record (system, environment, pipeline, API
  definition fields) take an id or a name (a system's key too) and are
  stored as `%{"id", "name"}`; a name the tenant has none of is refused.
  `update_request` merges the given answers into the draft's and returns
  the required fields still unanswered (`missing_required`); it never
  submits. After the first submit the answers are never locked:
  `update_request` writes the change at once and keeps it in the request's
  history (`Intakes.Versions.write/4`), whoever calls it, the assistant
  included; with `starts_on` after today it is a coming change, written on
  its day. `list_request_changes` lists the history and the coming
  changes.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Conversations.Requests
  alias Alternera.ErrorMessage
  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.SpecChange
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.RequestDrafts
  alias Alternera.Mcp.SpecRefs
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Work.RequestFlow

  @list_limit 100

  json_api do
    type "request-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/request-types/search", :list_request_types
      route :get, "/request-types/:type/details", :get_request_type
      route :post, "/request-types", :save_request_type
      route :post, "/request-types/:type/archive", :archive_request_type
      route :post, "/request-types/:type/copy", :copy_request_type
      route :get, "/requests/search", :list_requests
      route :get, "/requests/:request/details", :get_request
      route :post, "/requests", :create_request
      route :patch, "/requests/:request", :update_request
      route :delete, "/requests/:request", :delete_request
      route :post, "/requests/:request/submit", :submit_request
      route :get, "/requests/:request/changes", :list_request_changes
      route :post, "/requests/:request/status", :change_request_status
      route :post, "/requests/:request/drafts", :create_pipeline_draft
      route :delete, "/requests/:request/drafts/:pipeline_id", :discard_pipeline_draft
      route :post, "/requests/:request/assign", :assign_request
      route :post, "/requests/:request/links", :link_request
      route :delete, "/requests/:request/links", :unlink_request, query_params: [:kind, :target]
    end
  end

  actions do
    action :list_request_types, :map do
      description "List the request types (forms)."

      argument :include_archived, :boolean, default: false, description: "Also archived ones"

      run fn input, context ->
        with_context(context, "list_request_types", fn tenant_id, actor ->
          case Types.list(tenant_id, actor, include_archived: input.arguments.include_archived) do
            {:ok, types} -> {:ok, %{request_types: Enum.map(types, &format_type/1)}}
            {:error, error} -> failed("list the request types", error)
          end
        end)
      end
    end

    action :get_request_type, :map do
      description "A request type with the fields of its current or a given version."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :version, :integer, description: "Version number (default: current)"

      run fn input, context ->
        with_context(context, "get_request_type", fn tenant_id, actor ->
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
            {:error, error} -> failed("read the request type", error)
          end
        end)
      end
    end

    action :save_request_type, :map do
      description """
      Create a request type, or change one: name, key, description, and fields (a new version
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
        with_context(context, "save_request_type", fn tenant_id, actor ->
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
                {:error, error} -> failed("create the request type", error)
              end

            {:ok, type} ->
              case Types.save(type, actor, attrs, args[:fields], args[:note]) do
                {:ok, type, version} ->
                  {:ok, Map.put(format_type(type), :new_version, version && version.number)}

                {:error, error} ->
                  failed("save the request type", error)
              end

            {:error, error} ->
              failed("read the request type", error)
          end
        end)
      end
    end

    action :archive_request_type, :map do
      description "Archive a request type (no new requests), or restore it."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :restore, :boolean, default: false

      run fn input, context ->
        with_context(context, "archive_request_type", fn tenant_id, actor ->
          change = if input.arguments.restore, do: &Types.restore/2, else: &Types.archive/2

          with {:ok, type} <- fetch_type(tenant_id, actor, input.arguments.type),
               {:ok, type} <- change.(type, actor) do
            {:ok, format_type(type)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("archive the request type", error)
          end
        end)
      end
    end

    action :copy_request_type, :map do
      description "Copy a request type with its current fields."

      argument :type, :string, allow_nil?: false, description: "Id or key"
      argument :name, :string
      argument :key, :string

      run fn input, context ->
        with_context(context, "copy_request_type", fn tenant_id, actor ->
          attrs = input.arguments |> Map.take([:name, :key]) |> Map.reject(&is_nil(elem(&1, 1)))

          with {:ok, type} <- fetch_type(tenant_id, actor, input.arguments.type),
               {:ok, copy} <- Types.copy(type, actor, attrs) do
            {:ok, format_type(copy)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("copy the request type", error)
          end
        end)
      end
    end

    action :list_requests, :map do
      description "List requests, newest first."

      argument :status, :string, description: Enum.join(Flow.statuses(), ", ")
      argument :type, :string, description: "Type id or key"
      argument :requester, :string, description: "User id, email or me"

      argument :assignee, :string, description: "User id, name, me or none (admins: email)"

      argument :system, :string, description: "System id or key"
      argument :search, :string, description: "Text in the title or answers"

      argument :limit, :integer, default: 50, constraints: [min: 1, max: @list_limit]

      run fn input, context ->
        with_context(context, "list_requests", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, filters} <- list_filters(tenant_id, actor, args),
               {:ok, intakes} <- Submissions.list(tenant_id, actor, filters) do
            {:ok, %{requests: Enum.map(intakes, &format_row/1), count: length(intakes)}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the requests", error)
          end
        end)
      end
    end

    action :get_request, :map do
      description "A request: answers in form order, missing required fields, the spec it changes, history, links."

      argument :request, :string, allow_nil?: false, description: "Request id"

      argument :format, :string,
        default: "json",
        description: "json, or brief: the Markdown brief, with an unanswered list to ask about"

      run fn input, context ->
        with_context(context, "get_request", fn tenant_id, actor ->
          case fetch_intake(tenant_id, actor, input.arguments.request) do
            {:ok, intake} ->
              if input.arguments.format in ["brief", "markdown"],
                do: {:ok, %{markdown: markdown(intake, tenant_id)}},
                else: {:ok, format_intake(intake, tenant_id, actor)}

            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              failed("read the request", error)
          end
        end)
      end
    end

    action :create_request, :map do
      description "Create a new request, as a draft, of a type, with any answers known. To start building one that exists: change_request_status."

      argument :type, :string,
        allow_nil?: false,
        description: "Type id or key, fixed once created. No pipeline yet: a new integration"

      argument :title, :string, allow_nil?: false
      argument :answers, :map, default: %{}, description: "Field key to answer"

      argument :spec, :string,
        description: "Spec id or name the request changes: it starts from that spec's landscape"

      run fn input, context ->
        with_context(context, "create_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, type} <- fetch_type(tenant_id, actor, args.type),
               {:ok, version} <- Types.current_version(type, actor),
               :ok <- has_version(version, type),
               {:ok, answers, unknown} <- resolve_answers(tenant_id, version.fields, args.answers),
               {:ok, spec_id} <- find_spec(tenant_id, actor, Map.get(args, :spec)),
               {:ok, intake} <-
                 Submissions.start(tenant_id, actor, type.id, args.title, answers,
                   spec_id: spec_id
                 ) do
            {:ok, saved(intake, version.fields, unknown)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("create the request", error)
          end
        end)
      end
    end

    action :update_request, :map do
      description """
      Change the title or answers of a request; the answers merge into the existing ones
      (null clears one). Written at once; never submits.
      """

      argument :request, :string, allow_nil?: false, description: "Request id"
      argument :title, :string
      argument :description, :string, description: "One sentence under the title"
      argument :answers, :map, default: %{}, description: "Field key to answer"

      argument :systems, {:array, :map},
        description:
          "Replaces: [{id, role: sends|receives|sends_receives|looked_up|between|other}]"

      argument :flows, {:array, :map},
        description:
          "Replaces: [{id, starts_when, name, does, from, no_caller, comes_through, goes_through, to, pipeline_id}]; from/to: ids, []: Alternera"

      argument :data_rows, {:array, :map},
        description: "Replaces: [{id, what, from, to, sensitivity, note}]; keep a row's id"

      argument :starts_on, :date, description: "A later day: written then"
      argument :why, :string

      run fn input, context ->
        with_context(context, "update_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.request),
               fields = intake.intake_type_version.fields,
               {:ok, given, unknown} <- resolve_answers(tenant_id, fields, args.answers),
               answers = merge_answers(intake.answers, given, args.answers),
               attrs =
                 args
                 |> Map.take([:description, :systems, :flows, :data_rows])
                 |> Map.reject(fn {_key, value} -> is_nil(value) end)
                 |> Map.merge(%{answers: answers, title: args[:title] || intake.title}),
               {:ok, result} <- write(intake, actor, attrs, args) do
            {:ok, result_of(result, intake, fields, unknown)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("save the request", error)
          end
        end)
      end
    end

    action :list_request_changes, :map do
      description "A request's changes since its first submit (newest first: who, when, what), its builds and its coming changes."

      argument :request, :string, allow_nil?: false, description: "Request id"

      run fn input, context ->
        with_context(context, "list_request_changes", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.request),
               {:ok, %{saved: saved, coming: coming}} <- Versions.list(intake, actor) do
            {:ok,
             %{
               id: intake.id,
               built_version: if(intake.build_number > 0, do: intake.build_number),
               changed_since_built: changed_since_built?(intake),
               changes: Enum.map(saved, &format_version(&1, intake)),
               coming: Enum.map(coming, &format_version(&1, intake))
             }}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("list the changes", error)
          end
        end)
      end
    end

    action :delete_request, :map do
      description "Delete a request with its conversation, documents and tasks: your own draft, or any as an admin or a developer."

      argument :request, :string, allow_nil?: false, description: "Request id"

      run fn input, context ->
        with_context(context, "delete_request", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.request),
               :ok <- Submissions.delete(intake, actor) do
            {:ok, %{deleted: true, id: intake.id, title: intake.title}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("delete the request", error)
          end
        end)
      end
    end

    action :submit_request, :map do
      description "Submit a draft request for approval, once no required field is missing."

      argument :request, :string, allow_nil?: false, description: "Request id"
      argument :note, :string, description: "A note with the submit"

      run fn input, context ->
        with_context(context, "submit_request", fn tenant_id, actor ->
          with {:ok, intake} <- fetch_intake(tenant_id, actor, input.arguments.request),
               {:ok, submitted} <-
                 Submissions.submit(
                   intake,
                   actor,
                   %{},
                   nil,
                   input.arguments[:note],
                   allowed(intake, context)
                 ) do
            {:ok,
             %{
               id: submitted.id,
               status: submitted.status,
               next: RequestFlow.next(tenant_id, submitted.id, actor)
             }}
          else
            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              case Submissions.field_errors(error) do
                errors when errors == %{} ->
                  failed("submit the request", error)

                errors ->
                  Logger.warning("Failed to submit the request: #{inspect(errors)}")
                  {:error, "The request was not submitted: " <> field_messages(errors)}
              end
          end
        end)
      end
    end

    action :change_request_status, :map do
      description "Move a request to another status, with a note: in_progress starts building it. Built is refused until every scenario it adds or rewords is proven (get_request's scenario_tests)."

      argument :request, :string, allow_nil?: false, description: "Request id"

      argument :to, :atom do
        allow_nil? false
        constraints one_of: Flow.statuses()
      end

      argument :note, :string

      argument :without_yes, :string,
        description: "To approved: why without an owner's yes; each is told"

      run fn input, context ->
        with_context(context, "change_request_status", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.request),
               {:ok, moved} <- move(intake, actor, args, context) do
            {:ok, moved_result(moved, actor)}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("change the request's status", error)
          end
        end)
      end
    end

    action :create_pipeline_draft, :map do
      description "Create a request's own draft of a pipeline (linking the pipeline when it is not), or without a pipeline of every one the request names. One it has already is given back as it is."

      argument :request, :uuid, allow_nil?: false, description: "Request id"

      argument :pipeline_id, :string,
        description: "The pipeline (id or name); omit for every pipeline the request names"

      argument :without_plan, :boolean,
        description: "true only when the user said to go on without a reviewed plan"

      run fn input, context ->
        with_context(context, "create_pipeline_draft", fn _tenant_id, _actor ->
          case input.arguments do
            %{pipeline_id: id} = arguments when id not in [nil, ""] ->
              RequestDrafts.start(arguments, context)

            arguments ->
              RequestDrafts.start_all(arguments, context)
          end
        end)
      end
    end

    action :discard_pipeline_draft, :map do
      description "Discard a request's draft of a pipeline with the request's tests of it; the pipeline stays."

      argument :request, :uuid, allow_nil?: false, description: "Request id"

      argument :pipeline_id, :string,
        allow_nil?: false,
        description: "The pipeline (id or name)"

      run fn input, context ->
        with_context(context, "discard_pipeline_draft", fn _tenant_id, _actor ->
          RequestDrafts.discard(input.arguments, context)
        end)
      end
    end

    action :assign_request, :map do
      description "Assign a request's builder, or unassign."

      argument :request, :string, allow_nil?: false, description: "Request id"

      argument :assignee, :string, description: "User id, name, me or none (admins: email)"

      run fn input, context ->
        with_context(context, "assign_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.request),
               {:ok, user_id} <- assignee(tenant_id, actor, args[:assignee]),
               {:ok, assigned} <- Submissions.assign(intake, actor, user_id) do
            {:ok, %{id: assigned.id, assignee_id: assigned.assignee_id}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("assign the request", error)
          end
        end)
      end
    end

    action :link_request, :map do
      description "Link a pipeline or another object to a request. The pipelines a plan changes: plan_request."

      argument :request, :string, allow_nil?: false, description: "Request id"

      argument :kind, :atom do
        allow_nil? false
        constraints one_of: IntakeLink.kinds()
      end

      argument :target, :string, allow_nil?: false, description: "Its id or name"

      run fn input, context ->
        with_context(context, "link_request", fn tenant_id, actor ->
          args = input.arguments
          via = if assistant?(actor), do: :assistant, else: :manual

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.request),
               {:ok, id, _name} <- find_record(tenant_id, args.kind, args.target),
               {:ok, link} <- Submissions.link(intake, actor, args.kind, id, via: via) do
            {:ok,
             %{id: link.id, kind: link.kind, target_id: link.target_id, name: link.target_name}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("link to the request", error)
          end
        end)
      end
    end

    action :unlink_request, :map do
      description "Remove a link from a request; the object stays."

      argument :request, :string, allow_nil?: false, description: "Request id"

      argument :kind, :atom do
        allow_nil? false
        constraints one_of: IntakeLink.kinds()
      end

      argument :target, :string, allow_nil?: false, description: "Its id or name"

      run fn input, context ->
        with_context(context, "unlink_request", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, intake} <- fetch_intake(tenant_id, actor, args.request),
               {:ok, link} <- find_link(intake, args.kind, args.target),
               :ok <- Submissions.unlink(link, actor) do
            {:ok, %{unlinked: true, kind: link.kind, target_id: link.target_id}}
          else
            {:error, message} when is_binary(message) -> {:error, message}
            {:error, error} -> failed("unlink from the request", error)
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
             :list_request_types,
             :get_request_type,
             :list_requests,
             :get_request,
             :create_request,
             :update_request,
             :submit_request,
             :delete_request
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :save_request_type,
             :archive_request_type,
             :copy_request_type,
             :change_request_status,
             :create_pipeline_draft,
             :discard_pipeline_draft,
             :assign_request,
             :link_request,
             :unlink_request
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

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

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))

  # `without_yes` is the page's Approve without the yes. The move refuses
  # the assistant too, but only after the reason would be kept.
  defp move(intake, actor, %{without_yes: reason} = args, _context) when is_binary(reason) do
    cond do
      args.to != :approved ->
        {:error, "without_yes goes with a move to approved"}

      args[:note] not in [nil, ""] ->
        {:error, "give the reason in without_yes, not a note beside it"}

      assistant?(actor) ->
        Logger.warning("[Assistant] refused: may not approve without an owner's yes")
        {:error, "the assistant may not approve a request: ask a person to"}

      true ->
        Requests.approve_without_yes(intake, actor, reason)
    end
  end

  defp move(intake, actor, args, context),
    do: Submissions.transition(intake, actor, args.to, args[:note], allowed(intake, context))

  # The person's word on this very call, which `Plugs.McpNormalizeInput` put
  # in the server's own context, for `Validations.NotByAssistant`.
  defp allowed(intake, %{source_context: %{person_allowed: true}}),
    do: %{person_allowed: to_string(intake.id)}

  defp allowed(_intake, _context), do: %{}

  # What comes next once a request is being built.
  defp moved_result(%{status: :in_progress} = moved, actor),
    do: %{
      id: moved.id,
      status: moved.status,
      next:
        if(match?({:reviewed, _}, RequestFlow.plan_state(moved, actor)),
          do:
            ~s(Call create_pipeline_draft {"request": "#{moved.id}"}: it starts the request's ) <>
              "draft of every pipeline it names. Then write the tests in them, before any change.",
          else:
            "Go on now, in this turn, with the steps before the drafts: the analysis, the plan " <>
              "and the tasks, as flow in get_request says. Read what stands there first " <>
              "(get_request, plan). Then stop for the user to review them on the page."
        )
    }

  defp moved_result(moved, _actor), do: %{id: moved.id, status: moved.status}

  defp find_type(_tenant_id, _actor, nil), do: {:ok, nil}
  defp find_type(_tenant_id, _actor, ""), do: {:ok, nil}
  defp find_type(tenant_id, actor, id_or_key), do: Types.get(tenant_id, actor, id_or_key)

  # The spec a request names, by id or name; none named is none.
  defp find_spec(_tenant_id, _actor, blank) when blank in [nil, ""], do: {:ok, nil}
  defp find_spec(tenant_id, actor, spec), do: SpecRefs.spec(tenant_id, actor, spec)

  defp fetch_type(tenant_id, actor, id_or_key) do
    case Types.get(tenant_id, actor, id_or_key) do
      {:ok, nil} -> {:error, "Request type not found: #{id_or_key}"}
      other -> other
    end
  end

  # A new type's key: the one named when it is not an id, else from the name.
  defp new_key(type, name) do
    # Only a 36-character text is an id (see `Types.get/3`).
    id? = is_binary(type) and byte_size(type) == 36 and Ecto.UUID.cast(type) != :error

    if type in [nil, ""] or id?, do: Types.suggest_key(name), else: type
  end

  defp pick_version(_versions, 0), do: {:ok, nil}

  defp pick_version(versions, number) do
    case Enum.find(versions, &(&1.number == number)) do
      nil -> {:error, "The type has no version #{number}"}
      version -> {:ok, version}
    end
  end

  defp has_version(nil, type), do: {:error, "Request type #{type.key} has no fields yet"}
  defp has_version(_version, _type), do: :ok

  defp fetch_intake(tenant_id, actor, id) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, "Request not found: #{id}"}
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

  # By address only for whoever may see the addresses (`MemberName`).
  defp find_user(tenant_id, actor, value) do
    addresses? = MemberName.may_see_addresses?(actor, tenant_id)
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
            Enum.find(users, &(addresses? and String.downcase(to_string(&1.email)) == wanted)) ||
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
        Logger.error("Request tools: failed to read system #{value}: #{inspect(error)}")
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

  # A draft is written directly; after the first submit the change is
  # written at once and kept in the history, a coming one on its day.
  defp write(intake, actor, attrs, args) do
    if Flow.direct?(intake.status) do
      Submissions.save(intake, actor, attrs)
    else
      values =
        attrs
        |> Map.take([:title, :description, :systems, :flows, :data_rows])
        |> Map.new(fn {key, value} -> {"_" <> Atom.to_string(key), value} end)
        |> Map.merge(attrs.answers)

      with {:ok, result} <-
             Versions.write(intake, actor, values, starts_on: args[:starts_on], why: args[:why]) do
        {:ok, {:written, result}}
      end
    end
  end

  defp result_of({:written, %{coming: coming}}, intake, fields, unknown) do
    intake
    |> saved(fields, unknown)
    |> Map.put(:coming, format_version(coming, intake))
  end

  defp result_of({:written, %{intake: written}}, _before, fields, unknown),
    do: saved(written, fields, unknown)

  defp result_of(intake, _before, fields, unknown), do: saved(intake, fields, unknown)

  defp changed_since_built?(intake),
    do: intake.build_number > 0 and (intake.version || 0) > (intake.built_version || 0)

  defp format_version(version, intake) do
    %{
      id: version.id,
      state: version.state,
      built_as:
        if(version.number == intake.built_version and intake.build_number > 0,
          do: intake.build_number
        ),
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
    |> put_next()
    |> then(fn result ->
      case SpecChange.spec(intake) do
        nil -> result
        spec -> Map.put(result, :spec, spec)
      end
    end)
    |> then(fn result ->
      if unknown == [], do: result, else: Map.put(result, :unknown_fields, unknown)
    end)
  end

  # A draft is filled in, then submitted on the person's word.
  defp put_next(%{status: :draft, missing_required: []} = result),
    do: Map.put(result, :next, "Nothing required is missing: ask whether to submit_request it.")

  defp put_next(%{status: :draft} = result),
    do: Map.put(result, :next, "Ask for what is missing and write it with update_request.")

  defp put_next(result), do: result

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
      nil -> {:error, "The request has no #{kind} link to #{inspect(target)}"}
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

  # The request's own drafts of pipelines (`Pipelines.RequestDraft`).
  defp request_drafts(intake, actor) do
    case Drafts.for_request(intake, actor) do
      {:ok, entries} ->
        for entry <- entries,
            do: %{
              pipeline_id: entry.pipeline.id,
              pipeline: entry.pipeline.name,
              behind: entry.behind,
              updated_at: entry.draft.updated_at
            }

      # Logged by `for_request/2`.
      {:error, _error} ->
        nil
    end
  end

  # The plan is the builder's, as on the page: nil for anybody else.
  defp plan(intake, actor) do
    if RequestFlow.builder?(intake, actor) do
      %{
        analysis: intake.analysis,
        decisions: intake.decisions,
        review:
          case RequestFlow.plan_state(intake, actor) do
            :none -> "nothing written"
            :written -> "not reviewed"
            {:changed, _check} -> "changed after its review: to review again"
            {:reviewed, %{"by" => by, "at" => at}} -> "reviewed by #{by}, #{at}"
            {:reviewed, _check} -> "reviewed"
          end
      }
    end
  end

  defp format_intake(intake, tenant_id, actor) do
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
      built_version: if(intake.build_number > 0, do: intake.build_number),
      changed_since_built: changed_since_built?(intake),
      status: intake.status,
      spec: SpecChange.spec(intake),
      next_statuses: Flow.next(intake.status),
      coming_changes:
        case Versions.list(intake, Alternera.SystemActor.new()) do
          {:ok, %{coming: coming}} ->
            Enum.map(
              coming,
              &Map.take(format_version(&1, intake), [:id, :starts_on, :why, :changes])
            )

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
      scenario_changes: intake.scenario_changes || [],
      scenario_tests: scenario_tests(intake),
      request_drafts: request_drafts(intake, actor),
      flow: RequestFlow.told(intake, actor),
      updated_at: intake.updated_at,
      plan: plan(intake, actor),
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

  # Where each scenario a build looks at stands by the rule on tests
  # (`TestAgreements`), and who agreed on its tests; nil for a request the
  # rule does not hold for.
  defp scenario_tests(intake) do
    with true <- TestAgreements.applies?(intake),
         {:ok, entries, _tests} <- ScenarioChanges.judged(intake) do
      for %{id: id, standing: standing, agreement: agreement} <- entries do
        %{
          id: id,
          standing: standing,
          agreed_by: agreement && agreement["name"],
          agreed_at: agreement && agreement["at"]
        }
      end
    else
      # Logged by `judged/1`.
      _none -> nil
    end
  end

  defp user(nil), do: nil
  defp user(user), do: %{id: user.id, name: Submissions.user_name(user)}
end
