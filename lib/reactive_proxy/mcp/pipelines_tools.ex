defmodule ReactiveProxy.Mcp.PipelinesTools do
  @moduledoc """
  MCP tools for managing pipelines via the MCP protocol.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Pipelines.CompilationStatus
  alias ReactiveProxy.Pipelines.CompilationSupervisor
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Pipelines.Step
  require Ash.Query
  require Logger

  alias ReactiveProxy.Mcp.ErrorLog
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.TrafficQuery

  actions do
    action :list_pipelines, :map do
      description """
      List pipelines with optional filtering.

      Supports filtering by:
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """

      argument :enabled, :boolean do
        description "Filter by enabled status"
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

          query = build_pipelines_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, rules} ->
              results = Enum.map(rules, &format_pipeline/1)
              {:ok, %{pipelines: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list pipelines", error)
              {:error, "Failed to list pipelines: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_pipelines: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_pipeline, :map do
      description """
      Get a specific pipeline by ID.

      Returns the full pipeline details including conditions and steps.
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
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Pipeline, input.arguments[:pipeline_id], read_opts) do
            {:ok, nil} ->
              {:error, "Pipeline not found"}

            {:ok, rule} ->
              {:ok, format_pipeline_full(rule)}

            {:error, error} ->
              ErrorLog.log("get pipeline", error)
              {:error, "Failed to get pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_pipeline: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_pipeline, :map do
      description """
      Create a new pipeline.

      A pipeline matches requests by host pattern and conditions, then runs
      its steps. Pipelines are evaluated by priority (lower first); the first
      match ends evaluation unless continue is true.

      ## Sections
      The steps sit in three sections, each a list of nodes:
      "on_receive" (run on the request, before the upstream), "on_send"
      (run on the response, also on an answer a pipeline gave) and
      "on_error" (run when an error no try caught reaches the pipeline, in
      the phase it happened in). The section is a step's phase: settings
      carry no "direction". A node is a step:
      {"plugin": "<plugin id>", "settings": {...}, "id": "<step id>",
      "description": "<text>", "enabled": false, "on_error": "continue",
      "timeout_ms": 2000}, or a container:
      {"type": "choice", "branches": [{"when": [<condition>...], "steps": [<node>...]}],
       "otherwise": [<node>...]} runs the first branch whose conditions hold;
      {"type": "try", "steps": [<node>...], "catches": [{"errors": ["timeout", ...],
       "when": [<condition>...], "steps": [<node>...], "then": "continue|propagate"}]}
      runs the first catch that matches a failure in its steps. Branch and
      catch conditions use the conditions below (no body conditions) plus
      {"type": "var", "name": "kind", "operator": "equals|not_equals|exists|contains|regex", "value": "x"},
      {"type": "response_status", "operator": "equals|in_list|class|range", "value": "5xx"}
      (On send and On error only) and
      {"type": "error", "name": "type|message|status|step_id|attempt", "operator": ..., "value": ...}.

      ## Errors
      "on_error" on a step is its error policy: absent means fail (the
      failure goes to the nearest try, else the On error section of this
      pipeline or of an earlier matched one, else the client gets 502
      {"error": "pipeline_failed"}); "continue" records the failure and goes
      on with the message as it was. Error types: timeout, deadline,
      script_error, crashed, invalid_result, write_refused, not_found,
      depth_exceeded, failed, and for upstream failures (which reach On
      error too) connection, tls, timeout, unavailable; a Fail step may name
      its own. In a catch and On error, ${error.type}, ${error.message},
      ${error.status} resolve in templates.

      ## Time
      "timeout_ms" (1..600000, default 10000) bounds one step; the
      pipeline's "deadline_ms" (default 10000) is a budget of step time per
      exchange (the upstream wait is not counted). Overrunning fails with
      timeout or deadline.

      ## Step ids and descriptions
      "id" identifies the node in its pipeline ("plugin" is the plugin id).
      It is optional: a slug of lowercase letters, digits and "-", starting
      with a letter or digit, at most 64 characters, unique across all
      sections. A node without one gets "<plugin>-<n>" (or "choice-<n>",
      "try-<n>"), n the smallest number not already used ("rewrite-1",
      "transform-1", "transform-2"); a step without an id identical to a
      stored step keeps that step's id. A step id is kept when steps move
      and is recorded on every execution of the step. "description" is
      optional free text about the node, at most 500 characters, no control
      characters but the line break; it is not recorded on executions.

      ## Disabling a step
      "enabled" is optional, true or false (default true). A step with
      "enabled": false is kept but never runs: it changes nothing, holds no
      body, and its executions list it with outcome "disabled". Its settings
      are still checked, so it can be enabled again as it is. A disabled
      step is stored as "enabled": false; an enabled one without the key.

      ## Locations and variables
      A Transform or Script step reads and writes places of the exchange,
      each an object {"in": <kind>, "name" | "path": ...}: "query" (a
      query parameter, by name; without a name all of them as one JSON
      object, as a source only), "request_headers" / "response_headers" (a
      header, by name, any case; without a name all of them, likewise), "request_body" / "response_body" (the
      whole body, or with "path" the JSON value at a dot path like
      "user.id"), "vars" (a variable of the exchange, by name: letters,
      digits and _, at most 64). A variable lives for one exchange: set on
      the request, it is read on the response; at most 64 per exchange,
      each as large as the tenant's body_inspect_max_bytes as JSON (at
      least 64 KiB), so a variable can hold a body; an execution records at
      most 64 KiB of each value. A request step reads and writes the request and
      the variables; a response step reads everything and writes the
      response and the variables. A header or query parameter sent twice
      reads as its values joined with ", ". Content-Length and
      Transfer-Encoding cannot be written.

      ## Plugins
      - rewrite: changes the head of the request or of the response.
        settings: {"rewrites": [<rewrite>...]}
        In On receive: headers, query, path, rewrite_host, protocol. In On
        response: headers only. A value may name a variable: "${var.user}"
        (a JSON value as JSON text, nothing when unset).
      - transform: reads one value, runs its actions on it, writes the result.
        settings: {"source": <location>, "target": <location>,
                   "actions": [<body action>...]}
        source and target default to the section's whole body;
        no actions copies the value; an action has no "type". A value that
        is not a string goes through the actions as JSON. A source with
        nothing there skips the step.
      - script: runs a Lua 5.3 script that reads the exchange and writes one
        target.
        settings: {"language": "lua", "source": "<Lua>", "target": <location>}
        target defaults to the section's whole body. The script reads
        req (the request) and, on a response step, res (the response), each
        with headers (lower-case names), body (a string, nil when not held)
        and content_type, req.query (parameters by name), and vars. It
        returns a string for a body, a header or a query parameter, any
        JSON value for a variable; a body target is the whole body, never a
        path in it; nil leaves the target
        unchanged; anything else fails the step. JSON is the script's own
        job: local input = json.decode(req.body) ... return
        json.encode(value). For a body target (the whole body or a path in
        it), a second return value, a string, replaces the message's
        Content-Type (return json.encode(v), "application/json"); without
        one it is unchanged; for any other target it is ignored. An invalid value
        (control characters, empty, over 256 bytes) fails the step. The
        bodies a step holds follow from what its text reads: a request
        script that never names req.body holds no request body.
        Helpers: obj(k1, v1, ...) (ordered
        object, nil is null), arr(...), map(list, fn) (nil drops the element),
        json.null, json.decode, json.encode. XML: xml.decode(s) gives an
        element {name, attrs, children} (attrs ordered, children elements and
        strings; a DOCTYPE is refused), xml.encode(node[, {declaration = true}]),
        xml.element(name, attrs, children), xml.find(node, "a/b") and
        xml.findall(node, "a/*") (child-name paths), xml.text(node),
        xml.attr(node, name), xml.totable(node[, {arrays = {"item"}}]) (for
        JSON: "@attr", "#text", repeated names as arrays).
        Limits: the step's timeout_ms (default 10 s) and a memory cap per
        call; a script stopped by either, or that errors, fails the step
        (script_error or timeout). pipeline.call("<name>") runs another
        pipeline on the exchange and returns true; its failure raises.
      - configuration: replaces tenant settings for matched requests.
        settings: {"retry_policy": "disabled|safe|idempotent|all_methods",
                   "timeout_ms": 1000..600000, "protocol_preference": "http1|http2"}
        Licence-gated (configuration_plugin): on an installation without that
        feature a new or changed configuration step is refused, and stored ones
        are not applied. On receive only.
      - respond: answers the exchange from the pipeline.
        settings: {"status": 200 or "${error.status}", "headers": [{"name": ..., "value": ...}],
                   "body": "<template>" | "body_from": <location>, "content_type": "..."}
        In On receive the upstream is not contacted (every matched
        pipeline's On send runs on the answer); in On send it
        replaces the upstream's response; in a catch or On error it answers
        the error.
      - fail: fails on purpose.
        settings: {"type": "<slug>" (default failed), "message": "<template>", "status": 404}
      - call: runs another pipeline's On receive or On send (the
        current phase's) on the exchange; its failures are this step's.
        settings: {"pipeline_id": "<id>"}. Calls nest at most 8 deep; a
        pipeline another calls cannot be deleted.
      This list is the same on every installation.

      ## Host Pattern
      Use regex format starting with ^: "^.*example\\.com.*$"
      Or simple glob: "*example.com*"

      ## Conditions (array of objects)
      - path: {"type": "path", "operator": "equals", "pattern": "/api/test"}
      - method: {"type": "method", "operator": "equals", "value": "GET"}
      - header: {"type": "headers", "operator": "exists", "pattern": "X-Custom"}
      - query: {"type": "query", "operator": "equals", "pattern": "page", "value": "1"}
      - proxy user: {"type": "proxy_user", "value": "<proxy user id>"} — the proxy user
        the request authenticated as; a request with none never matches
      - request body: {"type": "request_body", "operator": "contains", "value": "needle"}
        (operators equals, contains, regex)
      - request body JSON: {"type": "request_body_json", "json_path": "$.kind",
        "expected_value": "order"} (omit expected_value to test that the path exists)
      - request body XML: {"type": "request_body_xml", "xpath": "//kind",
        "expected_value": "order"}

      Body conditions hold only while the tenant has body_matching_enabled on, and
      then cost something: the proxy reads the request body, up to
      body_match_max_bytes, before applying pipelines, for the requests the pipeline's other
      conditions match, and holds them until the client has sent all of it. A pipeline
      with body conditions only is refused unless its host pattern names one host.

      Operators: equals, contains, starts_with, exists, regex, matches
      Add "negate": true to a condition to require that it does NOT hold.

      ## Rewrites (a rewrite step's "rewrites")
      - Add headers: {"type": "headers", "add": {"X-New": "value", "X-Other": "val2"}}
      - Remove headers: {"type": "headers", "remove": ["X-Old", "X-Remove"]}
      - Add query params: {"type": "query", "add": {"key": "value"}}
      - Rewrite path: {"type": "path", "action": "rewrite", "value": "/new/path"}
      - Path prefix: {"type": "path", "action": "prefix", "value": "/api/v2"}
      - Rewrite host: {"type": "rewrite_host", "target_host": "new.example.com:8080"}

      ## Body actions (a transform step's "actions", either direction)
        {"action": "replace" | "append" | "prepend", "value": "text"}
        {"action": "regex_replace", "pattern": "a+", "replacement": "b"}
        {"action": "json_set", "field": "user.name", "value": "\\"Ada\\""}
        (value is JSON; text that is not JSON is set as a string)
        {"action": "json_remove", "field": "user.password"}
        {"action": "json_merge", "value": "{\\"debug\\": true}"}
        field is a dot path of object keys; a number addresses an array element.

      Body transformations (transform and script steps) apply only while the
      tenant has body_transformations_enabled on, and then cost something: the request or response is held in memory, up to
      body_inspect_max_bytes, decoded, rewritten, re-compressed with its own coding and
      sent with a new Content-Length. A body over that cap, a coding the proxy cannot
      decode, a 206, a HEAD/204/304 or text/event-stream response, or a request
      without a body is forwarded untouched. Tests and the recording see the body as
      the client or upstream sent it.
      """

      argument :name, :string do
        description "Name for the pipeline (required)"
        allow_nil? false
      end

      argument :host_pattern, :string do
        description "Regex pattern for matching hosts (required)"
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

      argument :continue, :boolean do
        description "Continue to next pipeline after match (default: false)"
        default false
      end

      argument :conditions, {:array, :map} do
        description "Array of condition objects for matching requests"
        default []
      end

      argument :on_receive, {:array, :map} do
        description "On receive nodes (steps, choice, try); see Sections above"
        default []
      end

      argument :on_send, {:array, :map} do
        description ~s(On send nodes; see Sections above)
        default []
      end

      argument :on_error, {:array, :map} do
        description ~s(On error nodes, usually ending in a respond step; see Errors above)
        default []
      end

      argument :deadline_ms, :integer do
        description "The pipeline's budget of step time per exchange, 1..600000 ms (default 10000)"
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

          # Build create attributes - conditions and sections pass through as given
          attrs = %{
            tenant_id: tenant_id,
            name: input.arguments[:name],
            description: input.arguments[:description],
            host_pattern: input.arguments[:host_pattern],
            priority: input.arguments[:priority],
            enabled: input.arguments[:enabled],
            continue: input.arguments[:continue],
            conditions: input.arguments[:conditions] || [],
            on_receive: input.arguments[:on_receive] || [],
            on_send: input.arguments[:on_send] || [],
            on_error: input.arguments[:on_error] || [],
            deadline_ms: input.arguments[:deadline_ms],
            labels: input.arguments[:labels] || %{}
          }

          # Remove nil values
          attrs = Map.reject(attrs, fn {_k, v} -> is_nil(v) end)

          create_opts = [actor: actor, tenant: tenant_id]

          case Ash.create(Pipeline, attrs, create_opts) do
            {:ok, rule} ->
              {:ok, format_pipeline_full(rule)}

            {:error, error} ->
              ErrorLog.log("create pipeline", error)
              {:error, "Failed to create pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_pipeline: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_pipeline_from_exchange, :map do
      description """
      Create a pipeline that matches requests like a recorded HTTP exchange:
      the exchange's host as the host pattern, a method and a path condition
      (no query), and no steps; add them with update_pipeline. The exchange
      needs no response.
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

          Pipeline
          |> Ash.Changeset.for_create(:create_from_exchange, args,
            actor: actor,
            tenant: tenant_id
          )
          |> Ash.create(actor: actor, tenant: tenant_id)
          |> case do
            {:ok, pipeline} ->
              {:ok, format_pipeline_full(pipeline)}

            {:error, error} ->
              ErrorLog.log("create pipeline from exchange", error)
              {:error, "Failed to create pipeline from exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_pipeline_from_exchange: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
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
        description "Updated host pattern"
      end

      argument :priority, :integer do
        description "Updated priority"
      end

      argument :enabled, :boolean do
        description "Updated enabled status"
      end

      argument :continue, :boolean do
        description "Updated continue flag"
      end

      argument :conditions, {:array, :map} do
        description "Updated conditions array"
      end

      argument :on_receive, {:array, :map} do
        description ~s|Replacement On receive nodes (see create_pipeline); omit to keep them. Send each node's "id" back to keep it; a step without an id identical to a stored one keeps that step's id, any other gets its default. "enabled": false disables a node (it is kept but does not run)|
      end

      argument :on_send, {:array, :map} do
        description "Replacement On send nodes; omit to keep them"
      end

      argument :on_error, {:array, :map} do
        description "Replacement On error nodes; omit to keep them"
      end

      argument :deadline_ms, :integer do
        description "Replacement budget of step time per exchange, 1..600000 ms"
      end

      argument :labels, :map do
        description "Replacement labels (the whole map); omit to keep the current labels"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Pipeline, input.arguments[:pipeline_id], read_opts) do
            {:ok, nil} ->
              {:error, "Pipeline not found"}

            {:ok, rule} ->
              # Build update attributes from provided arguments - pass through as-is
              attrs =
                input.arguments
                |> Map.drop([:pipeline_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              update_opts = [actor: actor, tenant: tenant_id]

              case Ash.update(rule, attrs, update_opts) do
                {:ok, updated_pipeline} ->
                  {:ok, format_pipeline_full(updated_pipeline)}

                {:error, error} ->
                  ErrorLog.log("update pipeline", error)
                  {:error, "Failed to update pipeline: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get pipeline for update", error)
              {:error, "Failed to get pipeline: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_pipeline: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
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
              [actor: ReactiveProxy.SystemActor.new()]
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
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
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
            {:ok, result} ->
              {:ok,
               %{
                 status: "compiling",
                 message: "Compilation started",
                 result: inspect(result)
               }}

            {:error, error} ->
              ErrorLog.log("compile pipelines", error)
              {:error, "Failed to compile pipelines: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in compile_pipelines: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_pipelines_compilation_status, :map do
      description """
      Get the current pipeline compilation status for the current tenant.

      Returns: status (idle/compiling/compiled/failed), compiled_at, compilation_time_us,
      active_version, available_versions, error_message.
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
            {:error, "Error processing request: #{Exception.message(error)}"}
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
                     actor: ReactiveProxy.SystemActor.new(),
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
            {:error, "Error processing request: #{Exception.message(error)}"}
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
                     actor: ReactiveProxy.SystemActor.new(),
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
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :list_pipeline_executions, :map do
      description """
      List pipeline execution history with optional filtering.

      Shows when pipelines matched requests and their results.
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
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              results = Enum.map(executions, &format_execution/1)
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list pipeline executions", error)
              {:error, "Failed to list pipeline executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_pipeline_executions: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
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
             :list_pipeline_executions,
             :get_pipelines_compilation_status
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Write operations: tenant_admin only
    policy action([
             :create_pipeline,
             :create_pipeline_from_exchange,
             :update_pipeline,
             :delete_pipeline,
             :compile_pipelines,
             :activate_compiled_pipelines,
             :deactivate_compiled_pipelines
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Private helper functions

  # Compiled-pipelines is a licensed feature. MCP actions that activate a compiled
  # version do so via a SystemActor (bypassing authorization), so gate them
  # explicitly here. Only *activation* is gated — deactivate_compiled_pipelines and
  # activate_compiled_pipelines(nil) revert to the free interpreted mode and stay
  # open. Raised message is surfaced by each action's rescue clause.
  defp ensure_compiled_pipelines_enabled!(tenant_id) do
    unless ReactiveProxy.Licensing.feature_enabled?(:compiled_pipelines) do
      Logger.warning(
        "Compiled-pipelines MCP action blocked: :compiled_pipelines not enabled (tenant #{tenant_id})"
      )

      raise "Pipeline compilation requires a license"
    end
  end

  defp build_pipelines_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    Pipeline
    |> apply_enabled_filter(arguments[:enabled])
    |> sort(priority: :asc, name: :asc)
    |> limit(limit)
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
  defp section_labels(nodes) do
    (nodes || [])
    |> ReactiveProxy.Pipelines.Node.flatten("")
    |> Enum.map(fn {node, _path} ->
      case ReactiveProxy.Pipelines.Node.type(node) do
        :step -> step_label(node)
        type -> "#{ReactiveProxy.Pipelines.Node.id(node)} (#{type})"
      end
    end)
  end

  defp step_label(%{"plugin" => _id} = step) do
    if Step.enabled?(step),
      do: enabled_step_label(step),
      else: enabled_step_label(step) <> " [disabled]"
  end

  defp step_label(_step), do: "invalid step"

  defp enabled_step_label(%{"plugin" => id} = step) do
    prefix =
      case Step.id(step) do
        nil -> id
        step_id -> "#{step_id} (#{id})"
      end

    case ReactiveProxy.Plugins.fetch(id) do
      {:ok, plugin} -> "#{prefix}: #{plugin.describe(step["settings"] || %{})}"
      :error -> "#{prefix}: not installed"
    end
  end

  defp format_pipeline(rule) do
    %{
      id: rule.id,
      name: rule.name,
      description: rule.description,
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      continue: rule.continue,
      conditions_count: length(rule.conditions || []),
      on_receive: section_labels(rule.on_receive),
      on_send: section_labels(rule.on_send),
      on_error: section_labels(rule.on_error),
      deadline_ms: rule.deadline_ms,
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at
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
      continue: rule.continue,
      conditions: rule.conditions,
      on_receive: rule.on_receive,
      on_send: rule.on_send,
      on_error: rule.on_error,
      deadline_ms: rule.deadline_ms,
      labels: rule.labels,
      source_exchange_id: rule.source_exchange_id,
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at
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
      updated_at: status.updated_at
    }
  end

  defp format_execution(execution) do
    %{
      id: execution.id,
      pipeline_id: execution.pipeline_id,
      exchange_id: execution.exchange_id,
      request_id: execution.request_id,
      method: execution.method,
      original_url: execution.original_url,
      transformed_url: execution.transformed_url,
      conditions_matched: execution.conditions_matched,
      summary: execution.summary,
      execution_time_us: execution.execution_time_us,
      success: execution.success,
      error_message: execution.error_message,
      inserted_at: execution.inserted_at
    }
  end
end
