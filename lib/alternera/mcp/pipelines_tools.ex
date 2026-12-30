defmodule Alternera.Mcp.PipelinesTools do
  @moduledoc """
  MCP tools for managing pipelines via the MCP protocol.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.Calculations.NeedsRecompile
  alias Alternera.Pipelines.CompilationStatus
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.ContextRefs
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Plugins.Configuration.StepDefaults
  require Ash.Query
  require Logger

  alias Alternera.Assistant.Folders
  alias Alternera.Assistant.IntakeLinks
  alias Alternera.Assistant.RequestWork
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.DraftGuard
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineGuide
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.Mcp.RecipeTools
  alias Alternera.Mcp.RequestDrafts
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Responses
  alias Alternera.Pipelines.StepVars
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Testing.PipelineTestApi

  @tests_argument """
  Pipeline tests as YAML, a list:
  - name: sends X-Env
    request: {method: GET, url: http://api.example/orders/1}
    answers: [{kind: upstream, status_code: 200, response_body: '{"id":1}'}]
    expectations:
      assertions:
        - {type: request_header, header_name: X-Env, operator: equals, value: staging}
  request is what the client sends; answers what the upstream returns (default 200 {}). Or exchange: <id> in place of both, a recorded exchange's. Assertion types: request_header, request_url, request_body, response_header, status_code, response_body; operators equals, contains, exists, not_exists (response_body: not_contains). A value masked:… stands for that masked value.
  """

  @pipeline_name_argument "The pipeline's name (or id), in place of pipeline_id"

  # The request's own draft of the pipeline (`Mcp.RequestDrafts`).
  @request_argument "A request's id: its request draft of the pipeline, not the pipeline itself"

  @itself_argument RequestWork.itself_argument()

  @private_argument "true for a pipeline that runs only when another pipeline calls it (a Call step or Lua pipeline.call): it matches no request, whatever its host and conditions. Give it labels host (the host of its callers) and path [private]; do not imitate this with a fake or .invalid host or a condition that can never match"

  json_api do
    type "pipeline-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/pipelines/plugins", :list_pipeline_plugins
      route :get, "/pipelines/text", :get_pipeline_text
      route :post, "/pipelines/text", :save_pipeline_text
      route :post, "/pipelines/text/check", :check_pipeline_text
      route :post, "/pipelines/compile", :compile_pipelines
      route :post, "/pipelines/compiled/activate", :activate_compiled_pipelines
      route :post, "/pipelines/compiled/deactivate", :deactivate_compiled_pipelines
      route :get, "/pipelines/:pipeline_id/responses", :get_pipeline_responses
      route :get, "/recipes/catalogue", :list_recipes
      route :post, "/recipes", :save_recipe
      route :delete, "/recipes/:recipe_id", :delete_recipe
    end
  end

  actions do
    action :list_pipelines, :map do
      description """
      List pipelines, one short row each: name, id, host, flags, the plugins
      its steps use and their count. total says how many there are; with
      detail: true each row also names its steps with their settings.
      """

      argument :enabled, :boolean do
        description "Filter by enabled status"
      end

      argument :private, :boolean do
        description "Only private (true) or public (false) pipelines"
      end

      argument :detail, :boolean do
        description "true: each row also lists its steps per section, with settings"
        default false
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 500
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_pipelines_query(input.arguments)
          detail? = input.arguments[:detail] == true

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, rules} ->
              limit = Map.get(input.arguments, :limit) || 500
              shown = Enum.take(rules, limit)
              format = if detail?, do: &format_pipeline/1, else: &list_row/1

              {:ok,
               %{
                 pipelines: Enum.map(shown, format),
                 count: length(shown),
                 # A cut list says so: an agent reading `count` alone takes
                 # the rows for all of the tenant's pipelines.
                 total: length(rules),
                 truncated: length(rules) > limit
               }}

            {:error, error} ->
              ErrorLog.log("list pipelines", error)
              {:error, "Failed to list pipelines: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_pipelines: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :get_pipeline, :map do
      description """
      Get a specific pipeline by ID.

      Returns the full pipeline details including conditions, steps and
      declared parameters and context; inner (for a wrapper: the endpoints
      that can run inside its Continue, each id, name, class matches or
      may_match, fills, the inner parameters it writes, and reads_context,
      the context names it reads); wrappers (the pipelines with a Continue
      around it, each id, name, class, parameters, its inner parameters,
      and context, the names it declares); and callers: the tenant's other pipelines that
      call it (id, name, and calls: each calling step's step_id and the
      input names it passes, passes null for a Script's pipeline.call),
      which keep it from being deleted; null when they could not be read.
      """

      argument :pipeline_id, :string do
        description "UUID of the pipeline to retrieve"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.get(Pipeline, input.arguments[:pipeline_id], read_opts) do
            {:ok, nil} ->
              {:error, "Pipeline not found"}

            {:ok, rule} ->
              # Who calls it, from which steps and with what: a pipeline
              # with callers cannot be deleted.
              callers =
                case Callers.call_sites(rule) do
                  {:ok, callers} -> callers
                  {:error, _logged} -> nil
                end

              {:ok,
               rule
               |> format_pipeline_full()
               |> Map.delete(:warnings)
               |> Map.put(:callers, callers)
               |> Map.merge(nesting(rule))}

            {:error, error} ->
              ErrorLog.log("get pipeline", error)
              {:error, "Failed to get pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_pipeline: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :get_pipeline_responses, :map do
      description """
      What a pipeline may answer the client with, from its settings, nothing
      run: answers (each status its steps answer with, from: step id, path,
      plugin, section), pivot (upstream: the upstream's own status;
      continue: what the pipelines inside answer; null: its own steps),
      run_time (steps whose status is set when they run), errors (the
      status the client gets for an error nothing answers, with its types;
      on_error_answers says On error may answer them instead), outer (each
      pipeline that can wrap it, outermost first, with class matches or
      may_match and the same fields) and proxy (what the proxy answers
      itself before any step: sign-in, usage plans, the access block, an
      answer-only site, the database outage policy; status and reason).
      """

      argument :pipeline_id, :string do
        description "UUID of the pipeline"
        allow_nil? false
      end

      run fn input, context ->
        try do
          read_opts = [actor: Map.get(context, :actor), tenant: context.tenant]

          case Ash.get(Pipeline, input.arguments.pipeline_id, read_opts) do
            {:ok, nil} ->
              {:error, "Pipeline not found"}

            {:ok, rule} ->
              {:ok, responses(rule, read_opts)}

            {:error, error} ->
              ErrorLog.log("get pipeline responses", error)
              {:error, "Failed to get pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_pipeline_responses: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :create_pipeline, :map do
      description """
      Create a new pipeline. Read the format with get_pipeline_guide first
      (once per conversation): the sections, steps, conditions, locations,
      errors and limits a save enforces. describe_pipelines lists the plugins
      and the vocabulary as data, and validate_pipeline checks a pipeline
      before saving it.
      """

      argument :name, :string do
        description "Name for the pipeline (required)"
        allow_nil? false
      end

      argument :host_pattern, :string do
        description "The host: an exact host (api.example.com), *.example.com for every host below example.com, or * for any host; no port (use a port condition) (required)"
        allow_nil? false
      end

      argument :description, :string do
        description "Optional description of what this pipeline does"
      end

      argument :priority, :integer do
        description "Priority for pipeline ordering, lower = higher priority (default: 100)"
        default 100
      end

      argument :enabled, :boolean do
        description "Whether this pipeline is active (default: true)"
        default true
      end

      argument :private, :boolean do
        description @private_argument <> " (default: false)"
      end

      argument :conditions, {:array, :map} do
        description "Array of condition objects for matching requests"
        default []
      end

      argument :before, {:array, :map} do
        description ~s|Before: nodes (steps, choice, try) run on the request; see The sections above. No Continue or Upstream here|
      end

      argument :implementation, {:array, :map} do
        description ~s|Implementation: one pivot step, {"type": "continue"} or {"type": "upstream"} (optionally alone in a try), or the pipeline's own nodes that make the response; see The sections above. Omitted: [Upstream] when no reverse site's hostname matches the host (the forward proxy), [Continue] on a reverse site with an upstream, [] on a site with no upstream|
      end

      argument :after, {:array, :map} do
        description ~s|After: nodes run on the response, whichever made it. No Continue or Upstream here|
      end

      argument :on_error, {:array, :map} do
        description ~s(On error nodes, usually ending in a respond step; see Errors above)
        default []
      end

      argument :parameters, {:array, :map} do
        description ~s|The pipeline's parameters, in order: [{"name", "required": true or false, "type": "text", "number", "boolean" or "json", "kind": "input" or "inner", "default", "description"}]; what each kind means and what a save checks: get_pipeline_guide topic "parameters". Omit or [] to declare nothing|
      end

      argument :context, {:array, :map} do
        description ~s|The context this pipeline owns, in order: [{"name", "type": "text", "number", "boolean" or "json", "description"}], written once from Before and read by the pipelines after it; the rules: get_pipeline_guide topic "context". Omit or [] to declare none|
      end

      argument :deadline_ms, :integer do
        description "The pipeline's budget of step time per exchange, 1..600000 ms (default 10000)"
      end

      argument :body_max_bytes, :integer do
        description "The largest request or response body, in bytes, the pipeline's body steps take: 0 for the instance's ceiling on a held body (1 GiB by default), past which a body is always refused, else any number of bytes (one above the ceiling holds up to it) (past the tenant's spool threshold a held body is written to disk while the steps run); omit for the tenant's body inspection cap"
      end

      argument :over_limit, :string do
        description "What the body steps do with a body the proxy cannot hold (over body_max_bytes or the tenant's cap, body transformations off, an undecodable coding, an event stream, a 206). refuse (default): the first body step fails, body_too_large for a size (413 request, 502 response), body_unavailable otherwise (502); a catch or On error can answer. bypass: the body steps are skipped and the body goes on untouched. warn: every body is held whole (never streamed) and the body steps run on one over the limit as on any other, a larger body a step leaves goes on, each such step says so in its summary (over_limit) and the tenant gets a notification; a body the proxy cannot hold for another reason is refused as under refuse. A body past the instance's ceiling is refused whatever over_limit says"
      end

      argument :failure_log_level, :string do
        description "The level the proxy's log records a failure of this pipeline's steps at: off, debug (default), info, warning or error. Every failure is in the pipeline's execution either way; a step that crashed is logged as an error whatever this says"
      end

      argument :request_body_index, :string do
        description "When the request body's JSON index, shared by every JSON path read, is built: auto (default) at the first step that reads a JSON path of a large body or writes one of any body, always before the first request body step, off never kept (each read scans the body again, a write edits through one it drops). Across matched pipelines always wins over off, off over auto. Each execution records the value and whether an index was built"
      end

      argument :response_body_index, :string do
        description "As request_body_index, for the response body"
      end

      argument :access_groups, {:array, :string} do
        description "The access block, by group: once picked, the pipeline runs only for a client in one of these groups (or named in access_clients); anyone else is answered 403 forbidden, with no fall-through to another pipeline. Omit, with access_clients, for a pipeline anyone may run"
      end

      argument :access_clients, {:array, :uuid} do
        description "The access block, by client id: these clients may run the pipeline whatever their groups"
      end

      argument :access_scopes, {:array, :string} do
        description "The access block, by scope: a client must carry every one of these scopes, from the token it signed in with (a JWT's scope claim), as well as pass access_groups and access_clients when those are set"
      end

      argument :labels, :map do
        description ~s(Key-value labels for organizing and filtering pipelines, e.g. {"team": "payments"})
        default %{}
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          # Build create attributes - conditions and the sections pass through as
          # given; an omitted implementation gets its default on create
          # (`Changes.DefaultFlow`).

          attrs = %{
            tenant_id: tenant_id,
            name: input.arguments[:name],
            description: input.arguments[:description],
            host_pattern: input.arguments[:host_pattern],
            priority: input.arguments[:priority],
            enabled: input.arguments[:enabled],
            private: input.arguments[:private] || false,
            conditions: input.arguments[:conditions] || [],
            before: input.arguments[:before],
            implementation: input.arguments[:implementation],
            after: input.arguments[:after],
            on_error: input.arguments[:on_error] || [],
            parameters: input.arguments[:parameters],
            context: input.arguments[:context],
            deadline_ms: input.arguments[:deadline_ms],
            body_max_bytes: input.arguments[:body_max_bytes],
            over_limit: input.arguments[:over_limit],
            failure_log_level: input.arguments[:failure_log_level],
            request_body_index: input.arguments[:request_body_index],
            response_body_index: input.arguments[:response_body_index],
            access_groups: input.arguments[:access_groups],
            access_clients: input.arguments[:access_clients],
            access_scopes: input.arguments[:access_scopes],
            labels: input.arguments[:labels] || %{}
          }

          # Remove nil values; the new steps take the pipeline's step
          # defaults (`Plugins.Configuration.StepDefaults`).
          attrs =
            attrs
            |> Map.reject(fn {_k, v} -> is_nil(v) end)
            |> StepDefaults.stamp_new(nil)

          create_opts = [actor: actor, tenant: tenant_id]

          # The tenant's rule that a new pipeline comes with its tests
          # (`Pipelines.Conventions.needs_test/1`). save_pipeline_text with
          # tests saves them right after this create, and says so.
          # A private pipeline takes no request of its own to test.
          needs_test =
            if input.context[:tests_follow] == true or attrs[:private] == true,
              do: nil,
              else: PipelineTextTools.needs_test(tenant_id, :create_pipeline)

          case needs_test do
            {:refuse, message} ->
              {:error, message}

            needs_test ->
              case Ash.create(Pipeline, attrs, create_opts) do
                {:ok, rule} ->
                  IntakeLinks.link_created(actor, :pipeline, rule.id)

                  {:ok,
                   rule
                   |> format_pipeline_full()
                   |> Map.update(:warnings, [], &(&1 ++ PipelineTextTools.warning(needs_test)))}

                {:error, error} ->
                  ErrorLog.log("create pipeline", error)
                  {:error, "Failed to create pipeline: #{inspect(error)}"}
              end
          end
        rescue
          error ->
            Logger.error("Error in create_pipeline: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :create_pipeline_from_exchange, :map do
      description """
      Create a pipeline that matches requests like a recorded HTTP exchange:
      the exchange's host as the host pattern, a method and a path condition
      (no query), and no steps; add them with update_pipeline. The exchange
      needs no response. To write the pipeline with a test of the
      exchange, use get_pipeline_text with exchange_id instead.
      """

      argument :exchange_id, :string do
        description "UUID of the HTTP exchange to build the pipeline from"
        allow_nil? false
      end

      argument :name, :string do
        description "Name for the pipeline (default: the request's method and URL)"
      end

      argument :enabled, :boolean do
        description "Whether the pipeline is active (default: true)"
      end

      argument :priority, :integer do
        description "Evaluation order, lower first, 1..1000 (default: 100)"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          args =
            input.arguments
            |> Map.take([:exchange_id, :name, :enabled, :priority])
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          needs_test = PipelineTextTools.needs_test(tenant_id, :create_pipeline_from_exchange)

          with {:refuse, message} <- needs_test, do: throw({:refused, message})

          Pipeline
          |> Ash.Changeset.for_create(:create_from_exchange, args,
            actor: actor,
            tenant: tenant_id
          )
          |> Ash.create(actor: actor, tenant: tenant_id)
          |> case do
            {:ok, pipeline} ->
              IntakeLinks.link_created(actor, :pipeline, pipeline.id)

              {:ok,
               pipeline
               |> format_pipeline_full()
               |> Map.update(:warnings, [], &(&1 ++ PipelineTextTools.warning(needs_test)))}

            {:error, error} ->
              ErrorLog.log("create pipeline from exchange", error)
              {:error, "Failed to create pipeline from exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_pipeline_from_exchange: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        catch
          # The tenant's rule that a new pipeline comes with its tests.
          {:refused, message} -> {:error, message}
        end
      end
    end

    action :update_pipeline, :map do
      description """
      Update an existing pipeline.

      Only provided fields will be updated.
      """

      argument :pipeline_id, :string do
        description "UUID of the pipeline to update"
        allow_nil? false
      end

      argument :name, :string do
        description "Updated name for the pipeline"
      end

      argument :description, :string do
        description "Updated description"
      end

      argument :host_pattern, :string do
        description "Updated host: an exact host (api.example.com), *.example.com for every host below example.com, or * for any host; no port (use a port condition)"
      end

      argument :priority, :integer do
        description "Updated priority"
      end

      argument :enabled, :boolean do
        description "Updated enabled status"
      end

      argument :private, :boolean do
        description @private_argument
      end

      argument :conditions, {:array, :map} do
        description "Updated conditions array"
      end

      argument :before, {:array, :map} do
        description ~s|Replacement Before (see create_pipeline); omit to keep it. Send each node's "id" back to keep it; a step without an id identical to a stored one keeps that step's id, any other gets its default. "enabled": false disables a node (it is kept but does not run)|
      end

      argument :implementation, {:array, :map} do
        description "Replacement Implementation (see create_pipeline); omit to keep it"
      end

      argument :after, {:array, :map} do
        description "Replacement After (see create_pipeline); omit to keep it"
      end

      argument :on_error, {:array, :map} do
        description "Replacement On error nodes; omit to keep them"
      end

      argument :parameters, {:array, :map} do
        description "Replacement parameters, the whole list as create_pipeline takes it; omit to keep them, [] to declare none"
      end

      argument :context, {:array, :map} do
        description "Replacement context declarations, the whole list as create_pipeline takes it; omit to keep them, [] to declare none"
      end

      argument :deadline_ms, :integer do
        description "Replacement budget of step time per exchange, 1..600000 ms"
      end

      argument :body_max_bytes, :integer do
        description "Replacement body limit in bytes, 0 for the instance's ceiling on a held body; omit to keep it"
      end

      argument :over_limit, :string do
        description "Replacement policy for a body the proxy cannot hold (over a limit, body transformations off, …), refuse, bypass or warn; omit to keep it"
      end

      argument :failure_log_level, :string do
        description "Replacement level for logging this pipeline's step failures: off, debug, info, warning or error; omit to keep it"
      end

      argument :request_body_index, :string do
        description "Replacement for when the request body's JSON index is built: auto, always or off; omit to keep it"
      end

      argument :response_body_index, :string do
        description "As request_body_index, for the response body"
      end

      argument :access_groups, {:array, :string} do
        description "Replacement groups of the access block (the whole list; [] for none); omit to keep them"
      end

      argument :access_clients, {:array, :uuid} do
        description "Replacement client ids of the access block (the whole list; [] for none); omit to keep them"
      end

      argument :access_scopes, {:array, :string} do
        description "Replacement scopes of the access block (the whole list; [] for none); omit to keep them"
      end

      argument :labels, :map do
        description "Replacement labels (the whole map); omit to keep the current labels"
      end

      argument :expected_updated_at, :string do
        description "ISO 8601 timestamp: the pipeline's `updated_at` as you last read it, copied exactly (microseconds included; a rounded value never matches). The update is refused (the error starts with `stale`) if the pipeline changed since; the error gives the current updated_at and who changed it. Omit to update regardless"
      end

      argument :force, :boolean do
        description "true to save although others have unsaved edits of it open. Those go stale: each editor must take this version or overwrite it. Omit to be refused with `editing_session_open`, naming them, and work in those unsaved edits with join_editing_session instead"
      end

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        try do
          # A conversation on a request changes its request draft instead.
          with {:error, message} <-
                 RequestWork.check(:update_pipeline, input.arguments, context),
               do: throw({:refused, message})

          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          with {:ok, expected} <-
                 DraftGuard.parse_expected_updated_at(
                   input.arguments[:expected_updated_at],
                   "update_pipeline"
                 ) do
            case Ash.get(Pipeline, input.arguments[:pipeline_id], read_opts) do
              {:ok, nil} ->
                {:error, "Pipeline not found"}

              {:ok, rule} ->
                # Build update attributes from provided arguments - pass through as-is
                attrs =
                  input.arguments
                  |> Map.drop([:pipeline_id, :expected_updated_at, :force, :pipeline_itself])
                  |> Map.reject(fn {_k, v} -> is_nil(v) end)
                  |> then(&if expected, do: Map.put(&1, :expected_updated_at, expected), else: &1)
                  # A step the stored pipeline does not hold is added: it
                  # takes the pipeline's step defaults.
                  |> StepDefaults.stamp_new(rule)

                update_opts = [actor: actor, tenant: tenant_id]

                with :ok <-
                       DraftGuard.check(
                         rule.tenant_id,
                         :pipeline,
                         rule.id,
                         input.arguments[:force] == true,
                         actor
                       ) do
                  case Ash.update(rule, attrs, update_opts) do
                    {:ok, updated_pipeline} ->
                      {:ok, format_pipeline_full(updated_pipeline)}

                    {:error, error} ->
                      ErrorLog.log("update pipeline", error)
                      {:error, update_error_message(error)}
                  end
                end

              {:error, error} ->
                ErrorLog.log("get pipeline for update", error)
                {:error, "Failed to get pipeline: #{inspect(error)}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in update_pipeline: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        catch
          {:refused, message} -> {:error, message}
        end
      end
    end

    action :delete_pipeline, :map do
      description """
      Delete a pipeline by ID.

      Returns confirmation of deletion. Associated pipeline executions will also be deleted.
      """

      argument :pipeline_id, :string do
        description "UUID of the pipeline to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.get(Pipeline, input.arguments[:pipeline_id], read_opts) do
            {:ok, nil} ->
              {:error, "Pipeline not found"}

            {:ok, rule} ->
              delete_opts = [actor: actor, tenant: tenant_id]

              case Ash.destroy(rule, delete_opts) do
                :ok ->
                  {:ok, %{deleted: true, pipeline_id: input.arguments[:pipeline_id]}}

                {:error, error} ->
                  ErrorLog.log("delete pipeline", error)
                  {:error, "Failed to delete pipeline: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get pipeline for deletion", error)
              {:error, "Failed to get pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_pipeline: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :validate_pipeline, :map do
      description """
      Check a pipeline as create_pipeline would save it, without saving.
      With pipeline_id, check it as update_pipeline would change that
      pipeline: only the given fields change, and a stored step left as it
      was is exempt as on save. Returns valid, errors (each with field,
      section, node and message: section is before, implementation, after
      or on_error, node the node's id, or its path like before/2 when it
      has none), warnings (an implementation of own steps that cannot make
      a response; a Call that omits a parameter its pipeline requires; a
      declared parameter no step reads, or a caller that passes what this
      pipeline does not declare), before, implementation, after and on_error
      (as save would store them, every node with its id) and, when valid,
      streaming: per side
      (request, response) null when no step works on that body, true when
      every body step streams it as it passes, or {holds: reason} naming
      the first step that holds it whole. The same as the JSON:API route
      POST /tenants/:tenant_id/pipelines/validate.
      """

      argument :pipeline_id, :uuid do
        description "A stored pipeline to check the input against as an update"
      end

      argument :name, :string do
        description "The pipeline's name"
      end

      argument :description, :string do
        description "The pipeline's description"
      end

      argument :host_pattern, :string do
        description "The host: an exact host (api.example.com), *.example.com for every host below example.com, or * for any host; no port (use a port condition)"
      end

      argument :priority, :integer do
        description "Priority, 1..1000 (lower runs first)"
      end

      argument :enabled, :boolean do
        description "Whether the pipeline is enabled"
      end

      argument :private, :boolean do
        description @private_argument
      end

      argument :conditions, {:array, :map} do
        description "Match conditions (see create_pipeline)"
      end

      argument :before, {:array, :map} do
        description "Before nodes (see create_pipeline)"
      end

      argument :implementation, {:array, :map} do
        description "Implementation nodes (see create_pipeline)"
      end

      argument :after, {:array, :map} do
        description "After nodes (see create_pipeline)"
      end

      argument :on_error, {:array, :map} do
        description "On error nodes"
      end

      argument :parameters, {:array, :map} do
        description "Declared parameters (see create_pipeline)"
      end

      argument :context, {:array, :map} do
        description "Declared context (see create_pipeline)"
      end

      argument :deadline_ms, :integer do
        description "Budget of step time per exchange, 1..600000 ms"
      end

      argument :body_max_bytes, :integer do
        description "Body limit in bytes, 0 for the instance's ceiling on a held body"
      end

      argument :over_limit, :string do
        description "Policy for a body the proxy cannot hold (over a limit, body transformations off, …), refuse, bypass or warn"
      end

      argument :labels, :map do
        description "Labels (a map of strings)"
      end

      argument :source_exchange_id, :uuid do
        description "The linked exchange"
      end

      run fn input, context ->
        ApiActions.validate(input.arguments, context)
      end
    end

    action :preview_pipeline, :map do
      description """
      Run a pipeline against a recorded HTTP exchange without sending
      anything: what the pipeline editor's preview shows. A step that
      reaches outside (Request) sends nothing; one whose output was saved
      (run_pipeline_step) writes that output, and its outcome's summary
      carries saved_output (ran_at, source, status, stale?, the
      call's copy). Returns match
      (whether the host pattern and each condition hold), request and
      response (before and after the steps), request_outcomes and each
      phase's stop (an answer or a failure), bodies (before and after, or
      skipped with the reason; a binary body as base64) and exchange (the
      id run against, with copy_at when the pipeline's copy of a deleted
      exchange was used). Values are masked as the monitor masks them for
      you. Give pipeline_id to preview a stored pipeline, with any field
      given replacing its own; without it, the fields given are the
      pipeline. exchange_id defaults to the pipeline's linked exchange.
      A stored pipeline nested in a cascade runs with the pipelines placed
      before it on the exchange, as the editor's preview does: their On
      error takes a request-side error this one leaves unanswered
      (outer_on_error), and their response side runs on the way out
      (way_out). It starts from what the pipelines around it recorded on
      the exchange: their variables, the values written to its inner
      parameters and the context; outer_values and context_values
      replace a recorded value of the same name.
      final is what the client gets: {status, from, error}, from
      "way_out" when the pipelines around it answered on the way out
      (a wrapper's required inner parameter left unfilled fails its
      Continue there), else "pipeline". response.after is this
      pipeline's own result only: read final for the answer.
      The same as POST /tenants/:tenant_id/pipelines/preview.
      """

      argument :pipeline_id, :uuid do
        description "A stored pipeline to preview"
      end

      argument :exchange_id, :uuid do
        description "The recorded exchange to run against (default: the pipeline's linked exchange)"
      end

      argument :name, :string do
        description "The pipeline's name"
      end

      argument :host_pattern, :string do
        description "The host pattern"
      end

      argument :private, :boolean do
        description @private_argument
      end

      argument :conditions, {:array, :map} do
        description "Match conditions"
      end

      argument :before, {:array, :map} do
        description "Before nodes (see create_pipeline)"
      end

      argument :implementation, {:array, :map} do
        description "Implementation nodes (see create_pipeline)"
      end

      argument :after, {:array, :map} do
        description "After nodes (see create_pipeline)"
      end

      argument :on_error, {:array, :map} do
        description "On error nodes"
      end

      argument :deadline_ms, :integer do
        description "Budget of step time, 1..600000 ms"
      end

      argument :body_max_bytes, :integer do
        description "Body limit in bytes, 0 for the instance's ceiling on a held body"
      end

      argument :over_limit, :string do
        description "Policy for a body the proxy cannot hold (over a limit, body transformations off, …), refuse, bypass or warn"
      end

      argument :parameters, {:array, :map} do
        description "Declared parameters (see create_pipeline), replacing the stored pipeline's"
      end

      argument :context, {:array, :map} do
        description "Declared context (see create_pipeline), replacing the stored pipeline's"
      end

      argument :inputs, :map do
        description "For a pipeline another calls: the inputs a caller passes, name to value, bound as a call binds them (defaults filled, values converted); a missing required one, a value that does not convert or a name not declared fails the preview with input_error"
      end

      argument :outer_values, :map do
        description "For a wrapper: what the pipelines inside it write to its inner parameters, name to value, put in at its Continue before After as they would have left them"
      end

      argument :context_values, :map do
        description "The context the pipelines around this one wrote (spec 063), name to value: every step of the previewed pipeline reads it as context.<name>. Leave out the names the pipeline itself writes, or its write fails as a second write"
      end

      argument :text, :string do
        description "The pipeline as YAML text (the form get_pipeline_text returns), in place of the fields above: preview a text before save_pipeline_text. The MCP tool's own; the JSON:API route has no text"
      end

      argument :request, :uuid do
        description @request_argument
      end

      argument :pipeline_itself, :boolean do
        description @itself_argument
      end

      run fn input, context ->
        with {:ok, arguments} <- RequestDrafts.target(input.arguments, context),
             {:ok, arguments} <- PipelineTextTools.preview_arguments(arguments, context),
             do: RequestDrafts.preview(arguments, context)
      end
    end

    action :run_pipeline_step, :map do
      description """
      Run one step that reaches outside the proxy (a Request step) for
      real, against the pipeline's linked exchange (or exchange_id), with
      the inputs the preview has at that point, and save its output on the
      pipeline: later previews (preview_pipeline, the editor) feed it to the
      steps after it, and mark it stale once the call the step resolves
      changes. The call is sent as the step's client, through the
      forward side, and recorded with the previewed exchange as its parent.
      Needs the right to edit the pipeline. Returns the preview, masked,
      with played (step_id, exchange_id of the call, writes_kept); played
      is null when the step failed, and then nothing is saved. The same as
      POST /tenants/:tenant_id/pipelines/run-step.
      """

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline"
      end

      argument :step_id, :string do
        allow_nil? false

        description "The step to play; its plugin must reach outside. \"__upstream__\" plays the upstream call: the request as On receive leaves it, sent straight to the upstream of a forward-proxy exchange, not recorded"
      end

      argument :exchange_id, :uuid do
        description "The recorded exchange to run against (default: the pipeline's linked exchange)"
      end

      run fn input, context ->
        ApiActions.run_step(input.arguments, context)
      end
    end

    action :forget_pipeline_step_output, :map do
      description """
      Drop the saved output of a played step, so its preview goes back to
      sending nothing and writing nothing. Needs the right to edit the
      pipeline. The same as POST /tenants/:tenant_id/pipelines/forget-step-output.
      """

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline"
      end

      argument :step_id, :string do
        allow_nil? false

        description "The step whose saved output is dropped, or \"__upstream__\" for the played upstream response"
      end

      run fn input, context ->
        ApiActions.forget_step_output(input.arguments, context)
      end
    end

    action :use_recorded_pipeline_call, :map do
      description """
      Save, as a step's output, the call that step made when the pipeline's
      linked exchange (or exchange_id) went through it on live traffic:
      sends nothing. Fails when that exchange has no execution of the
      pipeline with a call by the step, or the call is no longer stored.
      Needs the right to edit the pipeline. Returns the preview as
      run_pipeline_step does. The same as POST
      /tenants/:tenant_id/pipelines/use-recorded-call.
      """

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline"
      end

      argument :step_id, :string do
        allow_nil? false
        description "The step whose recorded call is used"
      end

      argument :exchange_id, :uuid do
        description "The exchange that went through the pipeline (default: the linked exchange)"
      end

      run fn input, context ->
        ApiActions.use_recorded_call(input.arguments, context)
      end
    end

    action :get_pipeline_guide, :string do
      description """
      The pipeline format as text, built from the code that enforces it
      (`Mcp.PipelineGuide.guide/1`): what create_pipeline and
      update_pipeline take. Kept out of create_pipeline's description so a
      client does not carry it in every request. Without a topic, the core
      and an index of the topics; with one, that part. "all" (the whole
      format) is accepted but not named to the model: see `guide/1`.
      migrate:<slug> is a migration guide (`Assistant.MigrationGuides`).
      """

      argument :topic, :string do
        description ~s[A topic from the core's index, a plugin id ("script" adds a Lua brief), recipe:<slug> or migrate:<slug>]
      end

      argument :query, :string do
        description "Words of the change, or the platform migrated from: recipes and migration guides that fit (no topic)"
      end

      # A conversation whose agent holds the file and command tools on the
      # proxy's machine reads the shipped guide: the tenant's edits of it
      # are its admins' text (`Assistant.Folders.shipped_context_only?/1`).
      run fn input, context ->
        tenant =
          if Folders.shipped_context_only?(context.actor),
            do: nil,
            else: context.tenant

        PipelineGuide.guide(input.arguments[:topic], input.arguments[:query], tenant)
      end
    end

    action :get_pipeline_text, :map do
      description """
      A pipeline as YAML text (`Mcp.PipelineTextTools`), the text the
      flow's Text layout shows: much smaller than get_pipeline's JSON.
      Returns text, pipeline_id, updated_at and tests: its pipeline tests as
      text (name, request, expectations); with none, tests_template, one
      to fill in and pass as tests. With
      exchange_id (and no pipeline_id): a new pipeline that matches requests
      like that exchange, a test drawn from it in tests, and the exchange's
      request and recorded answers. Start there when the user starts from
      an exchange.
      """

      argument :pipeline_id, :uuid

      argument :pipeline, :string do
        description @pipeline_name_argument
      end

      argument :exchange_id, :uuid do
        description "A recorded exchange to start from: the test's request and answers"
      end

      argument :request, :uuid do
        description @request_argument
      end

      argument :pipeline_itself, :boolean do
        description @itself_argument
      end

      run fn input, context ->
        with {:ok, arguments} <- PipelineTextTools.named(input.arguments, context),
             {:ok, arguments} <- RequestDrafts.target(arguments, context),
             do: PipelineTextTools.get(arguments, context)
      end
    end

    action :check_pipeline_text, :map do
      description """
      Checks a pipeline's YAML text as save_pipeline_text would save it,
      without saving: each problem on the line it is about. Then runs the
      pipeline's tests on the text, the stored ones and those in tests, and
      returns tests_passed and each test's outcome and failures. Write a
      test of what the user asked for in tests and check until it passes.
      """

      argument :text, :string do
        allow_nil? false
      end

      argument :pipeline_id, :uuid

      argument :pipeline, :string do
        description @pipeline_name_argument
      end

      argument :tests, :string do
        description @tests_argument
      end

      argument :request, :uuid do
        description @request_argument
      end

      argument :pipeline_itself, :boolean do
        description @itself_argument
      end

      run fn input, context ->
        with {:ok, arguments} <- PipelineTextTools.named(input.arguments, context),
             {:ok, arguments} <- RequestDrafts.target(arguments, context),
             do: PipelineTextTools.check(arguments, context)
      end
    end

    action :save_pipeline_text, :map do
      description """
      Saves a pipeline's whole YAML text, as a new pipeline or over
      pipeline_id, through create_pipeline or update_pipeline after the
      same check check_pipeline_text runs. With tests, it runs them and the
      stored tests first, saves nothing unless all pass, then saves the
      tests written in tests (a test named like a stored one replaces the
      fields it gives). With request it saves the request draft instead
      (`Mcp.RequestDrafts.save/2`), text, tests or both, and starts it when
      there is none; the pipeline stays as it is.
      """

      argument :text, :string do
        description "The whole pipeline; with request it may be left out"
      end

      argument :pipeline_id, :uuid

      argument :pipeline, :string do
        description @pipeline_name_argument
      end

      argument :tests, :string do
        description "The tests as check_pipeline_text takes them, the ones it passed"
      end

      argument :expected_updated_at, :string

      argument :force, :boolean

      argument :request, :uuid do
        description @request_argument
      end

      argument :without_agreed_tests, :boolean do
        description "true only when the user said to change it before that"
      end

      argument :pipeline_itself, :boolean do
        description @itself_argument
      end

      run fn input, context ->
        with {:ok, arguments} <- PipelineTextTools.named(input.arguments, context),
             :ok <- RequestWork.check(:save_pipeline_text, arguments, context),
             {:ok, arguments} <- RequestDrafts.target(arguments, context),
             do: PipelineTextTools.save(arguments, context)
      end
    end

    action :list_recipes, :map do
      description """
      The tenant's own pipeline recipes (stale ones marked) and the shipped
      ones (`Mcp.RecipeTools.list/1`).
      """

      run fn _input, context -> RecipeTools.list(context) end
    end

    action :save_recipe, :map do
      description """
      Saves a tenant recipe, a whole pipeline and its tests, kept only when
      the tests pass on it (`Mcp.RecipeTools.save/2`).
      """

      argument :recipe_id, :uuid
      argument :pipeline_id, :uuid
      argument :title, :string
      argument :description, :string

      # One of `Pipelines.Recipe.categories/0`, which the save checks: an
      # enum here is read in every request's tool list.
      argument :category, :string

      argument :labels, :map
      argument :pipeline_text, :string
      argument :tests_text, :string

      run fn input, context -> RecipeTools.save(input.arguments, context) end
    end

    action :delete_recipe, :map do
      description "Deletes a tenant recipe (`Mcp.RecipeTools.delete/2`)."

      argument :recipe_id, :uuid do
        allow_nil? false
      end

      run fn input, context -> RecipeTools.delete(input.arguments, context) end
    end

    action :describe_pipelines, :map do
      description """
      What you need to build a pipeline, read from the code that enforces it:
      plugins (id, name, description, the sections it may sit in, whether a timeout
      stops it, whether some of its steps can stream a body unheld (streams),
      its phases and its settings with types, ranges and allowed
      values) and vocabulary (location kinds with the sections a step may
      read and write them in, the condition types and operators for
      matches, branches and catches, the error types, the limits). Call it
      before create_pipeline; validate_pipeline then checks the result.
      Without arguments the same as GET /tenants/:tenant_id/pipelines/describe;
      `plugin` narrows it to that plugin's entry and `vocabulary` to the
      vocabulary, so a client reads a few kilobytes instead of the whole
      catalogue.
      """

      argument :plugin, :string do
        description "One plugin's id: only its entry (settings, phases, sections)"
      end

      argument :vocabulary, :boolean do
        description "true: only the vocabulary (locations, conditions, error types, limits)"
      end

      run fn input, context -> describe(input.arguments, context.tenant) end
    end

    action :list_pipeline_plugins, {:array, :map} do
      description """
      The pipeline plugins installed on this proxy, one short row each
      (`Pipelines.Catalogue.installed/0`): id, name, description, source
      (built_in, configured from the :plugins application key, or
      experimental) and the OTP application and version it comes from.
      describe_pipelines has each plugin's settings, phases and outputs.
      """

      run fn _input, context -> {:ok, Catalogue.installed(context.tenant)} end
    end

    action :match_test_pipelines, :map do
      description """
      Run a request built from method, url and headers through the
      tenant's enabled, saved pipelines as live traffic runs them (request
      head only; nothing is sent, the request comes from 127.0.0.1 with no
      client). It runs as a dry run, as the preview does: a step that
      reaches outside (a Request step, in a called pipeline too) sends
      nothing and its outcome says what it would call (would_call, the
      client, a fingerprint); the steps after it run without its
      response. Returns original and transformed (method, url, headers),
      changes (in words), and pipelines: every pipeline that matched, in
      evaluation order, with its steps' outcomes, and allowed_methods: the
      methods of the pipelines that end the matched set (not a continue)
      and match the request but for their method condition, what
      ${allowed_methods} and req.allowed_methods read (a 404 pipeline
      answers 405 with Allow when it is not empty), and
      wrapper_parameters: for each matched wrapper's inner parameter, the
      wrapper, the parameter's name, required and type, the endpoint the
      request reaches (endpoint_id, endpoint_name; null when a Continue
      goes on to the upstream) and fills, whether that endpoint's To rows
      write it. With
      pipeline_id, matched says whether that pipeline matched. The same as
      POST /tenants/:tenant_id/pipelines/match-test.
      """

      argument :method, :string do
        description "The request method (default GET)"
        default "GET"
      end

      argument :url, :string do
        description "An absolute http or https URL"
        allow_nil? false
      end

      argument :headers, :map do
        description "Request headers by name; a Host header wins over the URL's host"
      end

      argument :pipeline_id, :uuid do
        description "A pipeline whose match the result reports as matched"
      end

      run fn input, context ->
        ApiActions.match_test(input.arguments, context)
      end
    end

    action :compile_pipelines, :map do
      description """
      Trigger compilation of pipelines for the current tenant.

      Compiles enabled pipelines into a runtime module for faster evaluation.
      Returns the compilation status. Use get_pipelines_compilation_status to check progress.
      """

      argument :force, :boolean do
        description "Force compilation even if already in progress"
        default false
      end

      run fn input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          case CompilationSupervisor.compile_tenant(tenant_id,
                 load_after_compile: false,
                 force: input.arguments[:force] || false
               ) do
            # `compile_tenant/2` starts the compile in the background and
            # returns `:ok`.
            :ok ->
              {:ok,
               %{
                 status: "compiling",
                 message:
                   "Compilation started; get_pipelines_compilation_status says when it is done"
               }}

            {:error, error} ->
              ErrorLog.log("compile pipelines", error)
              {:error, "Failed to compile pipelines: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in compile_pipelines: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :get_pipelines_compilation_status, :map do
      description """
      Get the current pipeline compilation status for the current tenant.

      Returns: status (idle/compiling/compiled/failed), compiled_at, compilation_time_us,
      active_version, available_versions, error_message, semantics_version (the matching
      semantics the last compile was built under) and needs_recompile (true when the active
      version was built under other semantics: it is evaluated interpreted until recompiled).
      """

      run fn _input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              {:ok, format_compilation_status(status)}

            {:ok, []} ->
              {:ok, %{status: "idle", message: "No compilation status found"}}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_pipelines_compilation_status: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :activate_compiled_pipelines, :map do
      description """
      Switch the active compiled pipeline version for the current tenant.

      Set to null to switch back to interpreted mode.
      Use get_pipelines_compilation_status to see available_versions.
      """

      argument :version, :integer do
        description "Version number to activate (null for interpreted mode)"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          # Activating a compiled version is licensed; setting nil reverts to
          # the free interpreted mode and must stay open after a license lapse.
          if not is_nil(input.arguments[:version]) do
            ensure_compiled_pipelines_enabled!(tenant_id)
          end

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              case Ash.update(status, %{active_version: input.arguments[:version]},
                     actor: Alternera.SystemActor.new(),
                     action: :set_active_version
                   ) do
                {:ok, updated} ->
                  {:ok, format_compilation_status(updated)}

                {:error, error} ->
                  ErrorLog.log("set active version", error)
                  {:error, "Failed to set active version: #{inspect(error)}"}
              end

            {:ok, []} ->
              {:error, "No compilation status found for tenant"}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in activate_compiled_pipelines: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :deactivate_compiled_pipelines, :map do
      description """
      Deactivate compiled pipelines, reverting to interpreted mode.

      This is equivalent to setting active_version to null.
      """

      run fn _input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          # Deliberately NOT license-gated: deactivating reverts to the free
          # interpreted mode, and that path must stay open after a license
          # lapse (otherwise a downgraded tenant is stuck running a stale
          # compiled version).

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              case Ash.update(status, %{active_version: nil},
                     actor: Alternera.SystemActor.new(),
                     action: :set_active_version
                   ) do
                {:ok, updated} ->
                  {:ok,
                   Map.merge(format_compilation_status(updated), %{
                     message: "Pipelines deactivated, using interpreted mode"
                   })}

                {:error, error} ->
                  ErrorLog.log("deactivate pipelines", error)
                  {:error, "Failed to deactivate pipelines: #{inspect(error)}"}
              end

            {:ok, []} ->
              {:ok, %{status: "idle", message: "No compiled pipelines to deactivate"}}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in deactivate_compiled_pipelines: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :list_pipeline_executions, :map do
      description """
      List pipeline execution history with optional filtering.

      Shows when pipelines matched requests and their results, and the runs
      of pipelines a step called, which carry `summary.called_by` (caller,
      step, calls, inputs).
      """

      argument :pipeline_id, :string do
        description "Filter by specific pipeline ID"
      end

      argument :success, :boolean do
        description "Filter by success status"
      end

      argument :hours, :integer do
        description """
        How far back to look, in hours. Defaults to one unit of the tenant's
        retention period (a day, a week or a month, per its partition
        interval).
        """

        constraints min: 1
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_executions_query(input.arguments, tenant_id)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              scope = MaskingAccess.scope(actor, tenant_id)
              results = Enum.map(executions, &format_execution(&1, scope))
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list pipeline executions", error)
              {:error, "Failed to list pipeline executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_pipeline_executions: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    # -- pipeline tests (spec 067 S11): one tool per JSON:API route ----------

    action :list_pipeline_releases, :map do
      description """
      The tenant's pipeline releases, newest first: number, version, name, state (ready, active or earlier) and the pipeline revisions each holds. The same as GET /tenants/:tenant_id/pipeline-releases.
      """

      run fn input, context -> ReleaseApi.list(input.arguments, context) end
    end

    action :create_pipeline_release, :map do
      description """
      A ready release: the chosen pipelines pinned at their current revisions, with their tests frozen. Nothing live changes until it is activated. Refused while a step names an API with no Active version, or links to a draft API definition or schema. The same as POST /tenants/:tenant_id/pipeline-releases.
      """

      argument :pipeline_ids, {:array, :uuid},
        description: "The pipelines it holds; every pipeline when omitted"

      argument :version, :string, description: "MAJOR.MINOR.PATCH; default the next minor"

      argument :name, :string, description: "The release's name"
      argument :note, :string, description: "What it is for"
      run fn input, context -> ReleaseApi.create(input.arguments, context) end
    end

    action :activate_pipeline_release, :map do
      description """
      Make a release live, over what is live now: traffic gets its revisions at once. Without environment_id, in the default environment (requests in no environment), which needs release control on the tenant; with it, in that environment, which must take releases. The same as POST /tenants/:tenant_id/pipeline-releases/:id/activate.
      """

      argument :id, :uuid, allow_nil?: false, description: "The release"

      argument :environment_id, :uuid, description: "An environment; the default one if omitted"

      run fn input, context -> ReleaseApi.activate(input.arguments, context) end
    end

    action :promote_pipeline_release, :map do
      description """
      Make a release live in the next environment, in the tenant's order, after the furthest one it is live in. Environments that follow saves are skipped; the default environment (Live) comes last and needs release control. Answers the release with environment, where it went. The same as POST /tenants/:tenant_id/pipeline-releases/:id/promote.
      """

      argument :id, :uuid, allow_nil?: false, description: "The release"
      run fn input, context -> ReleaseApi.promote(input.arguments, context) end
    end

    action :roll_back_pipeline_release, :map do
      description """
      Go back to a release. With environment_id: in that environment, the set it served there when it was last made live in it. Without: in the default environment, as a new release with its set, which needs release control. The same as POST /tenants/:tenant_id/pipeline-releases/:id/rollback.
      """

      argument :id, :uuid, allow_nil?: false, description: "The release"

      argument :environment_id, :uuid,
        description: "An environment that takes releases; the default environment when omitted"

      run fn input, context -> ReleaseApi.roll_back(input.arguments, context) end
    end

    action :list_environments, :map do
      description """
      The tenant's environments in order, the default one (id null, "Live") last, each with its source (saves, releases or default), the release it serves, whether it still follows the default one, and pipelines: pipeline id => the revision it runs there. The same as GET /tenants/:tenant_id/pipeline-releases/environments.
      """

      run fn input, context -> ReleaseApi.environments(input.arguments, context) end
    end

    action :discard_pipeline_release, :map do
      description """
      Delete a ready release. An activated release is the log and is refused. The same as DELETE /tenants/:tenant_id/pipeline-releases/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The release"
      run fn input, context -> ReleaseApi.discard(input.arguments, context) end
    end

    action :export_pipeline_release, :map do
      description """
      A release's file as YAML: its pipelines at the pinned revisions and the tests it froze, recorded values masked for you. An import lands it as a ready release. The same as GET /tenants/:tenant_id/pipeline-releases/:id/export, except that the uploaded files its steps pin (WebAssembly modules) are left out unless include_files is true: files_left_out names them by digest, and an import needs the tenant to store them.
      """

      argument :id, :uuid, allow_nil?: false, description: "The release"

      argument :include_files, :boolean,
        default: false,
        description: "Carry the modules' bytes (base64, up to megabytes each) in the YAML"

      argument :layout, :atom,
        default: :file,
        constraints: [one_of: [:file, :directory]],
        description:
          "file: one YAML document. directory: release.yaml and a file per pipeline, " <>
            "no database ids or export time, the form git carries (files: path, content, encoding)"

      run fn input, context -> ReleaseApi.export(input.arguments, context) end
    end

    action :set_pipeline_release_control, :map do
      description """
      Switch release control, as the Releases tab's switch does. Turning it on releases what is served now; off, what is stored goes live. The same as POST /tenants/:tenant_id/pipeline-releases/control.
      """

      argument :release_control, :boolean, description: "On (true) or off (false)"

      run fn input, context -> ReleaseApi.set_control(input.arguments, context) end
    end

    action :list_pipeline_tests, :map do
      description """
      List the tenant's pipeline tests: name, labels, enabled, owning pipeline, latest stored outcome and when, and pending staleness updates. No recorded value. The same as GET /tenants/:tenant_id/pipeline-tests.
      """

      argument :pipeline_id, :uuid, description: "Only this pipeline's tests"

      argument :label, :string,
        description: "Only tests with this label: \"key:value\" or \"key\""

      argument :request, :uuid,
        description: "With pipeline_id: the tests of that request's draft of it"

      run fn input, context -> RequestDrafts.list_tests(input.arguments, context) end
    end

    action :get_pipeline_test, :map do
      description """
      One pipeline test: its input (the request), stubs (the upstream's and each call's recorded answer), expectations, ignore rules and store seed, masked as the monitor masks them for you. The same as GET /tenants/:tenant_id/pipeline-tests/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      run fn input, context -> PipelineTestApi.get(input.arguments, context) end
    end

    action :create_pipeline_test, :map do
      description """
      Save a recorded exchange as a pipeline test. Its expectations come from a run on the saved pipelines; refused, saying why, for an exchange that did not complete, has no final status, was cut short, or that the saved pipelines no longer apply to. The same as POST /tenants/:tenant_id/pipeline-tests/from-exchange.
      """

      argument :exchange_id, :uuid, allow_nil?: false, description: "The recorded exchange"

      argument :pipeline_id, :uuid,
        description:
          "The owning pipeline (one a step called: a call test); default: the innermost that applied"

      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <- RequestWork.check(:create_pipeline_test, input.arguments, context),
             do: PipelineTestApi.create_from_exchange(input.arguments, context)
      end
    end

    action :update_pipeline_test, :map do
      description """
      Change the pipeline test fields you pass. Refused as stale if changed since expected_updated_at. The same as PATCH /tenants/:tenant_id/pipeline-tests/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      argument :name, :string
      argument :labels, :map
      argument :enabled, :boolean
      argument :input, :map, description: "{\"method\", \"url\", \"headers\", \"body\"}"
      argument :expectations, :map, description: "An assertion tree"
      argument :ignored_diff_patterns, :map, description: "Ignore rules"

      argument :store_seed, {:array, :map},
        description: "[{\"store\", \"key\", \"value\", \"age_ms\", \"ttl_ms\"}]"

      argument :staleness, :map,
        description: "{compare: structure|full, headers: {upstream|pipeline/step: [name]}}"

      argument :expected_updated_at, :utc_datetime_usec, description: "The updated_at you read"
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <- RequestDrafts.test_write(:update_pipeline_test, input.arguments, context),
             do: PipelineTestApi.update(input.arguments, context)
      end
    end

    action :delete_pipeline_test, :map do
      description """
      Delete a pipeline test with its stubs. The same as DELETE /tenants/:tenant_id/pipeline-tests/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <- RequestDrafts.test_write(:delete_pipeline_test, input.arguments, context),
             do: PipelineTestApi.delete(input.arguments, context)
      end
    end

    action :pipeline_test_history, :map do
      description """
      A pipeline test's last 20 stored results: when, the outcome, and the owner's version it ran against (version N, saved at); who saved that version where version history is licensed. The same as GET /tenants/:tenant_id/pipeline-tests/:id/history.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      run fn input, context -> PipelineTestApi.history(input.arguments, context) end
    end

    action :run_pipeline_tests, :map do
      description """
      Run pipeline tests on the saved pipelines, in the proxy, sending nothing, and store the run (trigger api). scope: {\"test_id\": id}, {\"pipeline_id\": id}, {\"labels\": [[key, value], ...]} or {\"all\": true}; {\"request\", \"pipeline_id\"}: a request draft. Returns the run id, the counts and each result with its failing expectations, masked, in the order the tests ran. The answer waits for the run, so a scope of more than 100 enabled tests is refused, naming the count: run a pipeline or a label at a time. The same as POST /tenants/:tenant_id/pipeline-tests/run.
      """

      argument :scope, :map, allow_nil?: false, description: "Which tests to run"
      run fn input, context -> RequestDrafts.run_tests(input.arguments, context) end
    end

    action :run_pipeline_tests_on_draft, :map do
      description """
      Run a pipeline's enabled tests against a change, given as preview_pipeline takes one (the fields given replace the stored ones). Nothing is stored. Returns each result with its failing expectations, masked. The same as POST /tenants/:tenant_id/pipeline-tests/run-draft.
      """

      argument :pipeline_id, :uuid, allow_nil?: false, description: "The pipeline whose tests run"
      argument :name, :string
      argument :host_pattern, :string
      argument :conditions, {:array, :map}
      argument :before, {:array, :map}
      argument :implementation, {:array, :map}
      argument :after, {:array, :map}
      argument :on_error, {:array, :map}
      argument :parameters, {:array, :map}
      argument :context, {:array, :map}
      argument :deadline_ms, :integer
      argument :body_max_bytes, :integer
      argument :over_limit, :string
      run fn input, context -> PipelineTestApi.run_draft(input.arguments, context) end
    end

    action :accept_pipeline_test_result, :map do
      description """
      Accept new result: the test runs on the saved pipelines and that run becomes its expectations. Refused as stale if changed since expected_updated_at. Refused (invalid id) when the pipeline was saved while the test ran; accept again. The same as POST /tenants/:tenant_id/pipeline-tests/:id/accept.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      argument :expected_updated_at, :utc_datetime_usec, description: "The updated_at you read"
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <-
               RequestDrafts.test_write(:accept_pipeline_test_result, input.arguments, context),
             do: PipelineTestApi.accept(input.arguments, context)
      end
    end

    action :pipeline_test_ignorable, :map do
      description """
      Run a pipeline test on the saved pipelines and list each failing expectation (masked) with the fields ignore_pipeline_test_field takes for it: a header, or JSON body paths. The same as GET /tenants/:tenant_id/pipeline-tests/:id/ignorable.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      run fn input, context -> PipelineTestApi.ignorable(input.arguments, context) end
    end

    action :ignore_pipeline_test_field, :map do
      description """
      Ignore this field: field is {\"header\": name} (this test only) or {\"body_path\": \"$.path\"}; scope \"test\" (default) or \"tenant\" (a body path, left out of every test of the tenant, mocks included; tenant admins only). The owner's tests then run again and are stored. The same as POST /tenants/:tenant_id/pipeline-tests/:id/ignore.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      argument :field, :map, allow_nil?: false, description: "The field"
      argument :scope, :string, description: "\"test\" or \"tenant\""
      argument :expected_updated_at, :utc_datetime_usec, description: "The updated_at you read"
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <-
               RequestDrafts.test_write(:ignore_pipeline_test_field, input.arguments, context),
             do: PipelineTestApi.ignore(input.arguments, context)
      end
    end

    action :pipeline_test_updates, :map do
      description """
      A pipeline test's pending staleness updates: which stub, when found, the status, header and body changes (masked), and what each may ignore. The same as GET /tenants/:tenant_id/pipeline-tests/:id/updates.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      run fn input, context -> PipelineTestApi.updates(input.arguments, context) end
    end

    action :check_pipeline_test_staleness, :map do
      description """
      Check a pipeline test's recorded answers against the traffic recorded since, as for mocks. Needs the test_staleness feature and the tenant's pipeline_test_staleness_enabled. Returns how many stubs were checked and the pending updates. The same as POST /tenants/:tenant_id/pipeline-tests/:id/check-staleness.
      """

      argument :id, :uuid, allow_nil?: false, description: "The pipeline test"
      run fn input, context -> PipelineTestApi.check_staleness(input.arguments, context) end
    end

    action :update_pipeline_test_answer, :map do
      description """
      Update the saved answer: the stub takes the answer of the update's exchange, and the owner's tests run again and are stored. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/update-answer.
      """

      argument :candidate_id, :uuid, allow_nil?: false, description: "The staleness update"
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <- RequestWork.check(:update_pipeline_test_answer, input.arguments, context),
             do: PipelineTestApi.update_answer(input.arguments, context)
      end
    end

    action :ignore_pipeline_test_update_field, :map do
      description """
      Ignore a field of a staleness update in the pipeline test's rules (field and scope as ignore_pipeline_test_field); the update goes when the rule covers all of it. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/ignore.
      """

      argument :candidate_id, :uuid, allow_nil?: false, description: "The staleness update"
      argument :field, :map, allow_nil?: false, description: "The field"
      argument :scope, :string, description: "\"test\" or \"tenant\""
      argument :pipeline_itself, :boolean, description: @itself_argument

      run fn input, context ->
        with :ok <-
               RequestWork.check(:ignore_pipeline_test_update_field, input.arguments, context),
             do: PipelineTestApi.ignore_update(input.arguments, context)
      end
    end

    action :dismiss_pipeline_test_update, :map do
      description """
      Dismiss a staleness update: the saved answer stays as it is. The same as POST /tenants/:tenant_id/pipeline-tests/updates/:candidate_id/dismiss.
      """

      argument :candidate_id, :uuid, allow_nil?: false, description: "The staleness update"
      run fn input, context -> PipelineTestApi.dismiss_update(input.arguments, context) end
    end

    action :list_pipeline_test_runs, :map do
      description """
      The tenant's stored pipeline test runs of the last hours (default 24), newest first: trigger, who or which schedule, scope, counts. The same as GET /tenants/:tenant_id/pipeline-test-runs.
      """

      argument :hours, :integer,
        description: "How far back, 1 to 2160 (90 days)",
        constraints: [min: 1, max: 24 * 90]

      argument :trigger, :string, description: "manual, schedule or api"
      argument :schedule_id, :uuid

      argument :limit, :integer,
        description: "Default 100, at most 1000",
        constraints: [min: 1, max: 1000]

      run fn input, context -> PipelineTestApi.list_runs(input.arguments, context) end
    end

    action :get_pipeline_test_run, :map do
      description """
      One stored pipeline test run with each result and its failing expectations, masked. The same as GET /tenants/:tenant_id/pipeline-test-runs/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The run"
      run fn input, context -> PipelineTestApi.get_run(input.arguments, context) end
    end

    action :list_pipeline_test_schedules, :map do
      description """
      The tenant's pipeline test schedules. The same as GET /tenants/:tenant_id/pipeline-test-schedules.
      """

      run fn input, context -> PipelineTestApi.list_schedules(input.arguments, context) end
    end

    action :set_pipeline_test_schedule, :map do
      description """
      Schedule the tests of a pipeline (pipeline_id) or of a Pipelines tree node (labels, [[key, value], ...]) with a cron expression. The same as POST /tenants/:tenant_id/pipeline-test-schedules.
      """

      argument :pipeline_id, :uuid
      argument :labels, {:array, {:array, :string}}
      argument :cron_schedule, :string, allow_nil?: false, description: "A cron expression"
      argument :enabled, :boolean
      run fn input, context -> PipelineTestApi.set_schedule(input.arguments, context) end
    end

    action :update_pipeline_test_schedule, :map do
      description """
      Change a pipeline test schedule's cron expression or enabled flag. The same as PATCH /tenants/:tenant_id/pipeline-test-schedules/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The schedule"
      argument :cron_schedule, :string
      argument :enabled, :boolean
      run fn input, context -> PipelineTestApi.update_schedule(input.arguments, context) end
    end

    action :delete_pipeline_test_schedule, :map do
      description """
      Remove a pipeline test schedule. The same as DELETE /tenants/:tenant_id/pipeline-test-schedules/:id.
      """

      argument :id, :uuid, allow_nil?: false, description: "The schedule"
      run fn input, context -> PipelineTestApi.delete_schedule(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Read operations: any authenticated role can view pipelines and executions
    policy action([
             :list_pipelines,
             :get_pipeline,
             :get_pipeline_responses,
             :list_pipeline_executions,
             :get_pipelines_compilation_status,
             :validate_pipeline,
             :preview_pipeline,
             :match_test_pipelines,
             :describe_pipelines,
             :list_pipeline_plugins,
             :get_pipeline_guide,
             :get_pipeline_text,
             :check_pipeline_text,
             :list_recipes,
             :list_pipeline_releases,
             :list_environments
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    # Write operations, and a release's export: tenant_admin or developer
    policy action([
             :export_pipeline_release,
             :create_pipeline_release,
             :activate_pipeline_release,
             :promote_pipeline_release,
             :roll_back_pipeline_release,
             :discard_pipeline_release,
             :create_pipeline,
             :create_pipeline_from_exchange,
             :update_pipeline,
             :save_pipeline_text,
             :save_recipe,
             :delete_recipe,
             :delete_pipeline,
             :compile_pipelines,
             :activate_compiled_pipelines,
             :deactivate_compiled_pipelines,
             :run_pipeline_step,
             :forget_pipeline_step_output,
             :use_recorded_pipeline_call
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end

    # Release control is a tenant setting (`Accounts.Tenant`), a tenant
    # admin's as the other settings are.
    policy action(:set_pipeline_release_control) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Pipeline tests (spec 067 S11): reading takes any role; writing, running
    # and the review's verdicts a test writer's, which `PipelineTestApi`
    # asks of the test policies again.
    policy action([
             :list_pipeline_tests,
             :get_pipeline_test,
             :pipeline_test_history,
             :pipeline_test_ignorable,
             :pipeline_test_updates,
             :list_pipeline_test_runs,
             :get_pipeline_test_run,
             :list_pipeline_test_schedules
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :create_pipeline_test,
             :update_pipeline_test,
             :delete_pipeline_test,
             :run_pipeline_tests,
             :run_pipeline_tests_on_draft,
             :accept_pipeline_test_result,
             :ignore_pipeline_test_field,
             :check_pipeline_test_staleness,
             :update_pipeline_test_answer,
             :ignore_pipeline_test_update_field,
             :dismiss_pipeline_test_update,
             :set_pipeline_test_schedule,
             :update_pipeline_test_schedule,
             :delete_pipeline_test_schedule
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # Private helper functions

  # describe_pipelines: the whole catalogue, one plugin's entry, or the
  # vocabulary alone.
  defp describe(%{plugin: id}, tenant_id) when is_binary(id) and id != "" do
    %{plugins: plugins} = Catalogue.describe(tenant_id)

    case Enum.find(plugins, &(&1.id == id)) do
      nil ->
        {:error,
         "There is no plugin #{inspect(id)}. Plugins: " <>
           Enum.map_join(plugins, ", ", & &1.id) <> "."}

      plugin ->
        {:ok, %{plugins: [plugin]}}
    end
  end

  defp describe(%{vocabulary: true}, _tenant_id),
    do: {:ok, %{vocabulary: Catalogue.vocabulary()}}

  defp describe(_arguments, tenant_id), do: {:ok, Catalogue.describe(tenant_id)}

  # Compiled-pipelines is a licensed feature. MCP actions that activate a compiled
  # version do so via a SystemActor (bypassing authorization), so gate them
  # explicitly here. Only *activation* is gated — deactivate_compiled_pipelines and
  # activate_compiled_pipelines(nil) revert to the free interpreted mode and stay
  # open. Raised message is surfaced by each action's rescue clause.
  defp ensure_compiled_pipelines_enabled!(tenant_id) do
    unless Alternera.Licensing.feature_enabled?(:compiled_pipelines) do
      Logger.warning(
        "Compiled-pipelines MCP action blocked: :compiled_pipelines not enabled (tenant #{tenant_id})"
      )

      raise FeatureNotLicensed,
        feature: :compiled_pipelines,
        sentence: "Pipeline compilation requires a license"
    end
  end

  defp build_pipelines_query(arguments) do
    import Ash.Query

    Pipeline
    |> apply_enabled_filter(arguments[:enabled])
    |> apply_private_filter(arguments[:private])
    |> sort(priority: :asc, name: :asc)
  end

  defp apply_private_filter(query, nil), do: query

  defp apply_private_filter(query, private) do
    import Ash.Query
    filter(query, private == ^private)
  end

  defp apply_enabled_filter(query, nil), do: query

  defp apply_enabled_filter(query, enabled) do
    import Ash.Query
    filter(query, enabled == ^enabled)
  end

  defp build_executions_query(arguments, tenant_id) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    PipelineExecution
    |> apply_pipeline_id_filter(arguments[:pipeline_id])
    |> apply_success_filter(arguments[:success])
    |> apply_id_floor(arguments[:hours], tenant_id)
    |> sort(id: :desc)
    |> limit(limit)
  end

  # pipeline_executions is a partitioned traffic table: `RequireTimeRange` refuses
  # a read that cannot prune partitions, and neither `pipeline_id` nor
  # `success` can — a pipeline outlives any one partition. Without a floor this
  # tool returned an error for every call, whatever the caller asked for.
  #
  # The floor is an id, not a timestamp, because the partitions are RANGE (id)
  # over a time-ordered UUIDv7. `search_pipeline_executions` is the tool for
  # picking a window deliberately; this one just needs a sane default.
  defp apply_id_floor(query, hours, tenant_id) do
    import Ash.Query

    from =
      if is_integer(hours) and hours > 0 do
        DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
      else
        TrafficQuery.default_lookback_start(tenant_id)
      end

    filter(query, id >= ^UUIDv7.from_datetime(from))
  end

  defp apply_pipeline_id_filter(query, nil), do: query
  defp apply_pipeline_id_filter(query, ""), do: query

  defp apply_pipeline_id_filter(query, pipeline_id) do
    import Ash.Query
    filter(query, pipeline_id == ^pipeline_id)
  end

  defp apply_success_filter(query, nil), do: query

  defp apply_success_filter(query, success) do
    import Ash.Query
    filter(query, success == ^success)
  end

  # Format pipeline for list view (summary)
  # "transform-1 (transform): Transform (response): 2 actions" — step id,
  # plugin id and description of the settings, what the list shows per
  # step; a step stored before steps had ids shows its plugin id alone in
  # front. A disabled step ends in " [disabled]".
  # Every node of a section, depth first, a container as "choice-1 (choice)".
  # A directional plugin's step is described for its section's side
  # (`Flow.direction/1`), which its stored settings do not carry.
  defp section_labels(nodes, section) do
    direction = section |> Flow.section_side() |> Flow.direction()

    (nodes || [])
    |> Alternera.Pipelines.Node.flatten("")
    |> Enum.map(fn {node, _path} ->
      case Alternera.Pipelines.Node.type(node) do
        :step -> step_label(node, direction)
        type -> "#{Alternera.Pipelines.Node.id(node)} (#{type})"
      end
    end)
  end

  defp step_label(step, direction) do
    cond do
      Node.step_kind(step) == nil -> "invalid step"
      Step.enabled?(step) -> enabled_step_label(step, direction)
      true -> enabled_step_label(step, direction) <> " [disabled]"
    end
  end

  defp sided(plugin, settings, direction) do
    if direction && Map.get(StepKinds.meta(plugin), :directional, false) == true,
      do: Map.put(settings || %{}, "direction", direction),
      else: settings
  end

  defp enabled_step_label(step, direction) do
    id = Node.step_kind(step)

    prefix =
      case Step.id(step) do
        nil -> id
        step_id -> "#{step_id} (#{id})"
      end

    case StepKinds.fetch(id) do
      {:ok, plugin} ->
        "#{prefix}: #{plugin.describe(sided(plugin, Node.settings(step), direction))}"

      :error ->
        "#{prefix}: not installed"
    end
  end

  # What a pipeline's Implementation is: `continue` (the next matched
  # pipeline), `upstream` (the site's upstream now; the matched set ends
  # there) or `none` (its own steps make the response and end the set).
  defp pivot_name(rule) do
    case Flow.pivot_kind(rule.implementation || []) do
      nil -> "none"
      kind -> Atom.to_string(kind)
    end
  end

  @description_cap 200

  # A pipeline in `list_pipelines`: what tells it from the others, not its
  # contents (`get_pipeline_text`, `grep_pipelines` and
  # `find_pipeline_references` give those). The steps' settings were most
  # of each row, and an agent reads the list only to choose pipelines.
  defp list_row(rule) do
    steps =
      Flow.keys()
      |> Enum.flat_map(&Flow.get(rule, &1))
      |> Alternera.Pipelines.Node.flatten("")
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&(Alternera.Pipelines.Node.type(&1) == :step))

    %{
      id: rule.id,
      name: rule.name,
      description: cut_description(rule.description),
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      private: rule.private,
      pivot: pivot_name(rule),
      conditions_count: length(rule.conditions || []),
      steps: length(steps),
      plugins:
        steps
        |> Enum.map(&Node.step_kind/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort(),
      updated_at: rule.updated_at
    }
  end

  defp cut_description(text) when is_binary(text) and byte_size(text) > @description_cap,
    do: String.slice(text, 0, @description_cap) <> "…"

  defp cut_description(text), do: text

  defp format_pipeline(rule) do
    %{
      id: rule.id,
      name: rule.name,
      description: rule.description,
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      private: rule.private,
      pivot: pivot_name(rule),
      conditions_count: length(rule.conditions || []),
      before: section_labels(rule.before, :before),
      implementation: section_labels(rule.implementation, :implementation),
      after: section_labels(rule.after, :after),
      on_error: section_labels(rule.on_error, :on_error),
      deadline_ms: rule.deadline_ms,
      body_max_bytes: rule.body_max_bytes,
      over_limit: rule.over_limit,
      failure_log_level: rule.failure_log_level,
      request_body_index: rule.request_body_index,
      response_body_index: rule.response_body_index,
      access_groups: rule.access_groups,
      access_clients: rule.access_clients,
      access_scopes: rule.access_scopes,
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at
    }
  end

  # A refused stale write says `stale` and gives the current updated_at and
  # who changed the pipeline; any other failure keeps the generic text.
  defp update_error_message(error),
    do:
      DraftGuard.stale_message(error, "pipeline") ||
        "Failed to update pipeline: #{inspect(error)}"

  # How the pipeline nests with the tenant's others (`Pipelines.Nesting`):
  # for a wrapper the endpoints inside it, for any the wrappers around it;
  # nil when they could not be read (logged).
  defp nesting(rule) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^rule.tenant_id and id != ^rule.id)
    |> Ash.read(
      actor: Alternera.SystemActor.new(),
      tenant: rule.tenant_id,
      authorize?: false
    )
    |> case do
      {:ok, others} ->
        %{
          inner:
            if Nesting.wrapper?(rule) do
              for entry <- Nesting.inner(rule, others) do
                %{
                  id: entry.pipeline.id,
                  name: entry.pipeline.name,
                  class: Atom.to_string(entry.class),
                  fills: entry.outer_fills,
                  reads_context: ContextRefs.reads(entry.pipeline)
                }
              end
            else
              []
            end,
          wrappers:
            for entry <- Nesting.wrappers(rule, others) do
              %{
                id: entry.pipeline.id,
                name: entry.pipeline.name,
                class: Atom.to_string(entry.class),
                parameters: entry.parameters,
                context: entry.context
              }
            end
        }

      {:error, error} ->
        ErrorLog.log("read pipelines for nesting", error)
        %{inner: nil, wrappers: nil}
    end
  end

  # `get_pipeline_responses`: the pipeline's own answers, its wrappers'
  # and the proxy's (`Pipelines.Responses`). The wrappers are read as the
  # caller, as the editor reads them: a pipeline it may not read is not
  # named.
  defp responses(rule, read_opts) do
    others =
      Pipeline
      |> Ash.Query.filter(id != ^rule.id)
      |> Ash.read(read_opts)
      |> case do
        {:ok, others} ->
          others

        {:error, error} ->
          ErrorLog.log("read pipelines for the outer pipelines' responses", error)
          []
      end

    rule
    |> Responses.of()
    |> responses_json()
    |> Map.put(
      :outer,
      for wrapper <- Responses.around(rule, others) do
        wrapper.responses
        |> responses_json()
        |> Map.merge(%{id: wrapper.id, name: wrapper.name, class: Atom.to_string(wrapper.class)})
        |> Map.delete(:pivot)
      end
    )
    |> Map.put(:proxy, Responses.proxy(rule, rule.tenant_id))
  end

  defp responses_json(responses) do
    %{
      answers: responses.answers,
      pivot: responses.pivot && Atom.to_string(responses.pivot),
      run_time: responses.run_time,
      errors: responses.errors,
      on_error_answers: responses.on_error_answers?
    }
  end

  # Format pipeline with full details
  defp format_pipeline_full(rule) do
    %{
      id: rule.id,
      name: rule.name,
      description: rule.description,
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      private: rule.private,
      conditions: rule.conditions,
      before: rule.before,
      implementation: rule.implementation,
      after: rule.after,
      on_error: rule.on_error,
      parameters: rule.parameters,
      context: rule.context,
      deadline_ms: rule.deadline_ms,
      body_max_bytes: rule.body_max_bytes,
      over_limit: rule.over_limit,
      failure_log_level: rule.failure_log_level,
      request_body_index: rule.request_body_index,
      response_body_index: rule.response_body_index,
      access_groups: rule.access_groups,
      access_clients: rule.access_clients,
      access_scopes: rule.access_scopes,
      labels: rule.labels,
      source_exchange_id: rule.source_exchange_id,
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at,
      # What the save warned about (`Changes.ValidateDeclarations`); only a
      # record a create or update returned carries them.
      warnings: Ash.Resource.get_metadata(rule, :warnings) || []
    }
  end

  defp format_compilation_status(status) do
    %{
      status: status.status,
      compiled_at: status.compiled_at,
      compilation_time_us: status.compilation_time_us,
      pipelines_hash: status.pipelines_hash,
      module_version: status.module_version,
      active_version: status.active_version,
      available_versions: status.available_versions || [],
      error_message: status.error_message,
      semantics_version: status.semantics_version,
      needs_recompile:
        NeedsRecompile.needs_recompile?(status.active_version, status.semantics_version),
      updated_at: status.updated_at
    }
  end

  @doc """
  An execution as the pipeline tools return it, and the saved-search tools
  for a `pipeline_executions` search. `step_time_us` is the pipeline's own
  steps' time, `execution_time_us` the whole cascade's engine window;
  `response_time_us` and `status_code` are the exchange's. The summary
  holds the headers, variables and bodies the steps saw, so it is masked
  under `scope` (`StepVars.mask_summary/2`); the read masked the URLs. The
  mask is put on here and not on the read, because a pipeline's preview
  reads the same records and runs on their values.
  """
  @spec format_execution(map(), Alternera.DataMasker.scope()) :: map()
  def format_execution(execution, scope) do
    %{
      id: execution.id,
      pipeline_id: execution.pipeline_id,
      pipeline_revision: Map.get(execution, :pipeline_revision),
      exchange_id: execution.exchange_id,
      request_id: execution.request_id,
      method: execution.method,
      original_url: execution.original_url,
      transformed_url: execution.transformed_url,
      conditions_matched: execution.conditions_matched,
      summary: StepVars.mask_summary(execution.summary, scope),
      execution_time_us: execution.execution_time_us,
      step_time_us: Map.get(execution, :step_time_us),
      response_time_us: Map.get(execution, :response_time_us),
      status_code: Map.get(execution, :status_code),
      reductions: execution.reductions,
      # Work outside the BEAM the reductions leave out; nil when none.
      outside_us: Map.get(execution, :outside_us),
      outside: Map.get(execution, :outside_kinds),
      success: execution.success,
      error_message: execution.error_message,
      inserted_at: execution.inserted_at
    }
  end
end
