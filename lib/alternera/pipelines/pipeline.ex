defmodule Alternera.Pipelines.Pipeline do
  @moduledoc """
  A pipeline matches traffic and runs its steps on it.

  The match is a host pattern and conditions; pipelines are evaluated in
  priority order (then name). Matched pipelines nest: a pipeline whose
  Implementation is a Continue step lets the next matched one run inside
  it, and the first one whose Implementation is an Upstream step, or its
  own steps, ends the set.

  Its steps are in three sections, Before, Implementation and After, plus
  On error (`Pipelines.Flow`), each a tree of nodes (`Pipelines.Node`):
  plugin steps and the containers `choice` and `try`. Before runs on the
  request; Implementation is a pivot step (Continue or Upstream) or the
  steps that make the response; After runs on the response. Each step has a
  step id, names a plugin by its plugin id (`Alternera.Plugins`),
  carries that plugin's settings and may carry a description, an error
  policy and a timeout (`Pipelines.Step`); `Changes.ValidateSections`
  checks them on every write and `Pipelines.Runner` runs them. `deadline_ms` is the
  pipeline's budget of step time per exchange. `body_max_bytes` is the
  largest body its body steps take and `over_limit` what happens to a
  body over it (refuse, bypass or warn).
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource],
    primary_read_warning?: false

  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Calculations
  alias Alternera.Pipelines.Catalogue

  postgres do
    table "pipelines"
    repo Alternera.Repo

    references do
      # `:restrict`, not `:delete`: pipelines are a DELETION BLOCKER
      # (Alternera.Accounts.TenantDeletion) — the operator removes them by
      # hand first. Until this constraint existed the blocker was a bare
      # `COUNT` in the destroy transaction, so a pipeline created between the count
      # and the tenant-row delete survived as an orphan with a dangling
      # tenant_id. Postgres now refuses that delete instead.
      reference :tenant, on_delete: :restrict, on_update: :update
    end
  end

  json_api do
    type "pipeline"

    routes do
      base "/tenants/:tenant_id/pipelines"
      # Before `get :read`, whose `/:id` would take "describe" for an id.
      route :get, "/describe", :describe
      get :read
      post :create
      patch :update
      delete :destroy
      index :api_read
      post :create_from_exchange, route: "/from-exchange"
      route :post, "/validate", :validate
      route :post, "/preview", :preview
      route :post, "/run-step", :run_step
      route :post, "/forget-step-output", :forget_step_output
      route :post, "/use-recorded-call", :use_recorded_call
      route :post, "/match-test", :match_test
    end
  end

  # Every version holds the whole definition as that save left it, with
  # its `revision`: an exchange names the revision its pipelines ran at,
  # and `Pipelines.Revisions` reads it back from one row. Versions written
  # before tracking took snapshots were rewritten as snapshots by the
  # migration that added `revision`.
  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)

    version_extensions(
      extensions: [AshJsonApi.Resource],
      authorizers: [Ash.Policy.Authorizer]
    )

    mixin(
      {Alternera.PaperTrail.VersionJsonApi, :build,
       [
         [
           type: "pipeline-version",
           base: "/tenants/:tenant_id/pipeline-versions",
           table: "pipelines_versions"
         ]
       ]}
    )

    metadata :api_key_name, :string, allow_nil?: true

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    # The copy of the linked exchange is a cache of recorded traffic, not
    # part of the pipeline's definition: versions do not carry it.
    ignore_attributes([
      :inserted_at,
      :updated_at,
      :changed_at,
      :linked_exchange_snapshot,
      :linked_exchange_snapshot_at,
      :step_outputs,
      :released_revision
    ])

    # Saving or dropping a played step's output changes `step_outputs`
    # only, which versions ignore; Ash still counts it as a change, so
    # without this each one would write an empty version row.
    # Connecting an exchange is no edit of the definition either.
    ignore_actions([
      :save_step_output,
      :drop_step_output,
      :connect_exchange,
      :refresh_exchange_copy
    ])
  end

  # On the resource rather than the domain: the domain lists its resources
  # at compile time, so a call to the domain from code those resources reach
  # put `Alternera.Pipelines` in a compile-time dependency cycle.
  code_interface do
    define :update_pipeline, action: :update
    define :delete_pipeline, action: :destroy
    define :get_pipeline, action: :read, get_by: [:id]
    define :list_enabled_pipelines_by_tenant, action: :enabled_by_tenant, args: [:tenant_id]
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :private,
        :conditions,
        :before,
        :implementation,
        :after,
        :on_error,
        :parameters,
        :context,
        :deadline_ms,
        :body_max_bytes,
        :over_limit,
        :failure_log_level,
        :request_body_index,
        :response_body_index,
        :access_groups,
        :access_clients,
        :access_scopes,
        :labels,
        :source_exchange_id
      ]

      # Extract and set tenant from route params for API requests
      change Alternera.Pipelines.Changes.SetTenantFromRoute

      change fn changeset, context ->
        # Only set tenant_id from actor if not already set from accepted input or SetTenantFromRoute
        existing_tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

        if is_nil(existing_tenant_id) do
          # Use Map.get to safely access current_tenant_id in case the actor doesn't have it
          current_tenant_id = context.actor && Map.get(context.actor, :current_tenant_id)

          if current_tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, current_tenant_id)
          else
            changeset
          end
        else
          changeset
        end
      end

      # No implementation given: the default for where its requests come in.
      change Alternera.Pipelines.Changes.DefaultFlow

      # A copy of the linked exchange, when one is given.
      change Alternera.Pipelines.Changes.SnapshotLinkedExchange

      # Clear pipeline cache after creation
      change {Alternera.Pipelines.Changes.ClearCacheAfterChange, []}

      # Validate conditions and steps (skip if prior validations failed)
      change {Alternera.Pipelines.Changes.ValidateConditions, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateSections, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateDeclarations, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateTenantVars, []} do
        only_when_valid? true
      end
    end

    create :create_from_exchange do
      description """
      Create a pipeline that matches requests like a recorded exchange: its
      host as the host pattern, a method and a path condition, and no
      steps (add them with an update). The exchange needs no response.
      """

      argument :exchange_id, :uuid do
        allow_nil? false
        description "UUID of the HTTP exchange to build the pipeline from"
      end

      argument :name, :string do
        description "Name for the pipeline; the request's method and URL when omitted"
      end

      argument :enabled, :boolean do
        description "Whether the pipeline is active (default true)"
      end

      argument :priority, :integer do
        description "Evaluation order, lower first, 1..1000 (default 100)"
      end

      change Alternera.Pipelines.Changes.SetTenantFromRoute
      change Alternera.Pipelines.Changes.SeedFromExchange
      change Alternera.Pipelines.Changes.SnapshotLinkedExchange
      change {Alternera.Pipelines.Changes.ClearCacheAfterChange, []}

      change {Alternera.Pipelines.Changes.ValidateConditions, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateSections, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateDeclarations, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateTenantVars, []} do
        only_when_valid? true
      end
    end

    read :api_read do
      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, name: :asc])
      prepare Alternera.Pipelines.Preparations.SetTenantFromRoute
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :enabled_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and enabled == true)
      prepare build(sort: [priority: :asc, name: :asc])
    end

    read :read do
      primary? true
      # Extract and set tenant from route params for API requests
      prepare Alternera.Pipelines.Preparations.SetTenantFromRoute
    end

    update :update do
      primary? true

      accept [
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :private,
        :conditions,
        :before,
        :implementation,
        :after,
        :on_error,
        :parameters,
        :context,
        :deadline_ms,
        :body_max_bytes,
        :over_limit,
        :failure_log_level,
        :request_body_index,
        :response_body_index,
        :access_groups,
        :access_clients,
        :access_scopes,
        :labels,
        :source_exchange_id
      ]

      require_atomic? false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The pipeline's updated_at as you last read it; the update is refused if the pipeline changed since."
      end

      validate Alternera.Pipelines.Validations.ExpectedUpdatedAt

      change {Alternera.Editing.RecheckUpdatedAt,
              validation: Alternera.Pipelines.Validations.ExpectedUpdatedAt}

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change Alternera.Pipelines.Changes.SetTenantFromRoute

      # The editor's Connected Exchange box: a new link must name an exchange
      # the pipeline's tenant recorded.
      change Alternera.Pipelines.Changes.ValidateSourceExchange

      # A copy of a newly linked exchange; clearing the link clears it.
      change Alternera.Pipelines.Changes.SnapshotLinkedExchange do
        only_when_valid? true
      end

      # Clear pipeline cache after update
      change {Alternera.Pipelines.Changes.ClearCacheAfterChange, []}

      # A raised body limit clears the pipeline's "over its limit" notice
      change Alternera.Pipelines.Changes.ResolveOverLimitNotice

      # Validate conditions and steps (skip if prior validations failed)
      change {Alternera.Pipelines.Changes.ValidateConditions, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateSections, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateDeclarations, []} do
        only_when_valid? true
      end

      change {Alternera.Pipelines.Changes.ValidateTenantVars, []} do
        only_when_valid? true
      end

      # Outputs of steps this write removed go with them.
      change Alternera.Pipelines.Changes.PruneStepOutputs do
        only_when_valid? true
      end

      # Last, so its hook sees every attribute the others changed: a write
      # that changes one takes the next revision (and paper_trail a version).
      change Alternera.Pipelines.Changes.BumpRevision do
        only_when_valid? true
      end
    end

    # (`:drop_step_output`, not `:forget_step_output`: that is the generic
    # action below, which calls this one.)
    # Saving and dropping a played step's output (`Pipelines.SavedStepOutputs`).
    # Neither is an edit of the definition: no validation, no cache
    # clearing (the compiled pipelines do not hold outputs, so nothing is
    # recompiled), no version (`ignore_actions` above). Same write policy
    # as `:update`.
    update :save_step_output do
      accept []
      require_atomic? false

      argument :step_id, :string, allow_nil?: false
      argument :entry, :map, allow_nil?: false

      change {Alternera.Pipelines.Changes.UpdateStepOutput, op: :save}
    end

    update :drop_step_output do
      accept []
      require_atomic? false

      argument :step_id, :string, allow_nil?: false

      change {Alternera.Pipelines.Changes.UpdateStepOutput, op: :forget}
    end

    # The flow's Executions tab: Connect pipeline to this exchange, at once,
    # with no save. The connection and its copy are not part of the
    # definition: no revision, no version, no cache clearing (the compiled
    # pipelines hold neither). Same write policy as `:update`.
    update :connect_exchange do
      accept [:source_exchange_id]
      require_atomic? false

      change Alternera.Pipelines.Changes.ValidateSourceExchange

      change Alternera.Pipelines.Changes.SnapshotLinkedExchange do
        only_when_valid? true
      end
    end

    # The copy of the connected exchange taken again, the link unchanged:
    # for a copy taken before copies held all a preview now reads
    # (`Pipelines.ExchangeCopyRefresh`). An exchange no longer stored
    # keeps the copy there is. No revision, no version, as above.
    update :refresh_exchange_copy do
      accept []
      require_atomic? false

      change {Alternera.Pipelines.Changes.SnapshotLinkedExchange, refresh: true}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change Alternera.Pipelines.Changes.SetTenantFromRoute

      # A pipeline another one calls cannot be deleted (disabling it is
      # allowed: the calls then fail with `not_found`).
      change Alternera.Pipelines.Changes.RefuseDeleteWhileCalled

      # Clear pipeline cache after deletion
      change {Alternera.Pipelines.Changes.ClearCacheAfterChange, []}

      # The body file a "Call upstream now" kept (`PreviewUpstream.body_file/2`).
      change Alternera.Pipelines.Changes.RemoveKeptBody

      # Its live-editing draft goes with it.
      change Alternera.Pipelines.Changes.DiscardEditingDraft
    end

    # ── Capabilities a program needs besides CRUD (FR-083 to FR-088) ────
    # Each runs `Pipelines.ApiActions`, which the MCP tools of the same
    # names run too. They read; none writes.

    action :validate, :map do
      description """
      Check a pipeline as a save would, without saving: the same checks the
      create action runs (or, with pipeline_id, the update action against
      that stored pipeline: only the given fields change). Returns valid,
      errors (each with field, section, node and message), warnings, and
      the sections and On error as save would store them, every node with its
      id.
      """

      argument :pipeline_id, :uuid do
        description "A stored pipeline to check the input against as an update."
      end

      argument :name, :string
      argument :description, :string
      argument :host_pattern, :string
      argument :priority, :integer
      argument :enabled, :boolean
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
      argument :labels, :map
      argument :source_exchange_id, :uuid

      run fn input, context ->
        ApiActions.validate(input.arguments, context)
      end
    end

    action :preview, :map do
      description """
      Run a pipeline against a recorded exchange without sending anything:
      what the editor's preview shows (match, request and response before
      and after, bodies, each step's outcome, the branch taken), masked for
      the caller. The pipeline is the stored one (pipeline_id) with any
      field given replacing its own, or the fields given alone. The exchange
      is exchange_id, else the pipeline's linked exchange (or its copy).
      """

      argument :pipeline_id, :uuid do
        description "A stored pipeline to preview."
      end

      argument :exchange_id, :uuid do
        description "The recorded exchange to run against; default: the pipeline's linked exchange."
      end

      argument :name, :string
      argument :host_pattern, :string
      argument :conditions, {:array, :map}
      argument :before, {:array, :map}
      argument :implementation, {:array, :map}
      argument :after, {:array, :map}
      argument :on_error, {:array, :map}
      argument :deadline_ms, :integer
      argument :body_max_bytes, :integer
      argument :over_limit, :string

      argument :parameters, {:array, :map}
      argument :context, {:array, :map}
      argument :inputs, :map
      argument :outer_values, :map
      argument :context_values, :map

      run fn input, context ->
        ApiActions.preview(input.arguments, context)
      end
    end

    action :run_step, :map do
      description """
      Run one step that reaches outside (a Request step) for real, with the inputs the preview has at that point, and save its output on the pipeline so later previews feed it to the steps after it. Sends the call as the step's client and records it. Needs the right to edit the pipeline. Returns the preview, masked, with played.
      """

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline whose step to play."
      end

      argument :step_id, :string do
        allow_nil? false

        description "The id of the step to play, or \"__upstream__\" for the upstream call (sent straight to the upstream of a forward-proxy exchange, not recorded)."
      end

      argument :exchange_id, :uuid do
        description "The recorded exchange to run against; default: the pipeline's linked exchange."
      end

      run fn input, context ->
        ApiActions.run_step(input.arguments, context)
      end
    end

    action :forget_step_output, :map do
      description "Drop the saved output of a played step."

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline."
      end

      argument :step_id, :string do
        allow_nil? false
        description "The id of the step whose saved output to drop."
      end

      run fn input, context ->
        ApiActions.forget_step_output(input.arguments, context)
      end
    end

    action :use_recorded_call, :map do
      description "Save, as a step's output, the call the step made when the pipeline's linked exchange went through it on live traffic, without sending anything."

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "The stored pipeline."
      end

      argument :step_id, :string do
        allow_nil? false
        description "The id of the step to save the recorded call for."
      end

      argument :exchange_id, :uuid do
        description "The exchange that went through the pipeline; default: its linked exchange."
      end

      run fn input, context ->
        ApiActions.use_recorded_call(input.arguments, context)
      end
    end

    action :describe, :map do
      description """
      What a program needs to build a pipeline, read from the code that
      enforces it (Pipelines.Catalogue): plugins (id, name, description,
      the sides of the sections it may stand in, whether a timeout stops it, its phases and
      settings) and vocabulary (location kinds with the sides they may be
      read and written on, condition types and operators, error types,
      limits).
      """

      run fn _input, context -> {:ok, Catalogue.describe(context.tenant)} end
    end

    action :match_test, :map do
      description """
      Run a request built from method, url and headers through the tenant's
      enabled, saved pipelines, as live traffic runs them (request head
      only, nothing sent): the request before and after, the changes in
      words, and every pipeline that matched with its steps' outcomes, in
      evaluation order. With pipeline_id, matched says whether that one did.
      """

      argument :method, :string do
        default "GET"
      end

      argument :url, :string do
        allow_nil? false
        description "An absolute http or https URL."
      end

      argument :headers, :map do
        description "Request headers by name; a Host header wins over the URL's host."
      end

      argument :pipeline_id, :uuid do
        description "A pipeline whose match the result reports as matched."
      end

      run fn input, context ->
        ApiActions.match_test(input.arguments, context)
      end
    end
  end

  policies do
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do anything — but not when using a role-limited API key
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    # The read-only capabilities (validate, preview, match test, describe):
    # any enabled member of the tenant, whatever the role, as for reads.
    policy action_type(:action) do
      authorize_if {Alternera.Checks.ActorTenantMembership, []}
    end

    # Users can only access pipelines in their tenants
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # API-key actors need an effective tenant_admin or developer role
    # (ApiKeyInsufficientRole); session actors need an enabled membership in
    # one of those roles in the target tenant. (relates_to_actor_via doesn't work for
    # create — record doesn't exist yet)
    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    # For update and destroy: API key actors need the tenant_admin or
    # developer role; session actors need an enabled membership in one of
    # them. A log_viewer may read a pipeline but must not write it.
    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :developer] and
                         disabled == false
                     )
                   )
    end
  end

  changes do
    change Alternera.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]
    # After a save that took a new revision (a create, or an update
    # `Changes.BumpRevision` moved on): the revision linked to the task it
    # was saved for (`Work.PipelineChanges`).
    change Alternera.Pipelines.Changes.LinkToTask, on: [:create, :update]

    # Snapshot versions dump every attribute of the result: a record read
    # with a narrower select must still come back whole.
    change Alternera.Pipelines.Changes.SelectVersionedAttributes, on: [:update, :destroy]
  end

  validations do
    # Note: present validation for :name and :host_pattern is not needed
    # since both attributes have allow_nil? false which already enforces presence
    validate string_length(:name, min: 1, max: 255)
    validate string_length(:description, max: 1000)
    validate string_length(:host_pattern, min: 1, max: 255)
    validate Alternera.Pipelines.Validations.HostPattern
    validate Alternera.Matching.Validations.NoHostConditions
    validate numericality(:priority, greater_than: 0, less_than_or_equal_to: 1000)
    validate one_of(:over_limit, ["refuse", "bypass", "warn"])
    validate one_of(:failure_log_level, ["off", "debug", "info", "warning", "error"])
    validate one_of(:request_body_index, ["auto", "always", "off"])
    validate one_of(:response_body_index, ["auto", "always", "off"])
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :host_pattern, :string do
      allow_nil? false
      public? true

      description "The host the pipeline matches: an exact host (api.example.com), *.example.com for every host below example.com, or * for any host; no port (use a port condition). A private pipeline keeps its host for grouping and for the site it belongs to, but matches nothing."
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :private, :boolean do
      allow_nil? false
      default false
      public? true

      description "A private pipeline matches no request, whatever its host and conditions: it runs only when another pipeline calls it, with a Call step or Lua pipeline.call (default false)."
    end

    attribute :conditions, {:array, :map} do
      default []
      public? true
    end

    # The sections (`Pipelines.Flow`): trees of nodes, plugin steps
    # (`Pipelines.Step`) and `choice` / `try` / `cache` containers
    # (`Pipelines.Node`).
    attribute :before, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|Nodes run on the request (head, then body), before the implementation. No Continue or Upstream here. A node is a step {"plugin": plugin id, "settings": that plugin's settings (no "direction": the section gives it), "id": step id, "description": text, "enabled": false to keep it without running it, "on_error": "continue" to record a failure and go on (default: fail, which goes to the nearest try, else On error, else answers the error's status: 500 for the pipeline's own failures, 502 for the upstream's, 504 for a time-out; a new set step added through the MCP tools without it continues), "timeout_ms": 1..600000 (default 10000)}, a For each {"type": "for_each", "id", "settings": {"each", "inputs", "targets", "on_item_error", "on_empty", "max_items", and "pipeline_id" when it runs a pipeline per item}, "steps": [nodes] when it runs its own steps instead}, a choice {"type": "choice", "id", "branches": [{"when": [conditions], "steps": [nodes]}], "otherwise": [nodes]} or a try {"type": "try", "id", "steps": [nodes], "catches": [{"errors": [error types], "when": [conditions], "steps": [nodes], "then": "continue" or "propagate"}]} or an around container {"type": "around", "plugin": "response_cache", "throttle" or "circuit_breaker", "id", "settings": that plugin's container settings, "steps": [nodes]}. A cache (plugin "response_cache") has the settings "key": a template (default "${method} ${scheme} ${host} ${port} ${path}?${query}"; also ${host}, ${port}, ${scheme}, ${header.<name>}, ${var.<name>}, ${steps.<id>.<output>}; a part that does not resolve bypasses the cache), "ttl": seconds (0 never expires), "store": a store name (default: the container's own entries, dropped when the pipeline's steps change), "skip_lookup_when": [conditions], "store_when": [conditions], "wait_ms": 0..60000, "limits": {"max_entries", "max_value_bytes", "max_bytes", "max_body_bytes", "spill_threshold_bytes"}: on a miss its steps run and what they did is kept, on a hit it is replayed without running them; it holds no Continue, and Upstream only as a response cache in implementation. Branch, catch and cache conditions use the match vocabulary (whose header conditions read the request) plus "var", "response_status", "response_header" ({"name", "operator", "value"}, read from the response, not in before) and "error"; a key_exchange on the "upstream" field not in before either; no body conditions. Ids are slugs, unique across the pipeline; <plugin>-<n>, for_each-<n>, choice-<n>, try-<n>, cache-<n>, throttle-<n> or circuit_breaker-<n> when left out.|
    end

    attribute :implementation, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|Where the response comes from: either one pivot step, {"type": "continue"} (run the next matched pipeline, then the upstream; the proxy's 404 on a site with no upstream) or {"type": "upstream"} (call the site's upstream now; the matched set ends), with no settings, optionally as the only step of a try whose catches handle what fails behind it (inner pipelines, the upstream); Upstream may also be the only step of a cache, a response cache ({"type": "around", "plugin": "response_cache", "id", "settings": {"key", "ttl", "store", "response": {"statuses": [200, 203, 204, 301, 404, 410], "cache_authorized": false, "allow_set_cookie": false, "status_header": false}}, "steps": [{"type": "upstream"}]}, alone or alone in a try): a GET or HEAD whose key holds a stored response is answered from it with Age and the upstream is not called, else the upstream's response is kept when the rules allow; or the pipeline's own nodes, which make the response: what they write to response_status, response_headers and response_body, else the last producing step's output (a Request: status, body and Content-Type; a Script: what it returned); nothing produced fails with no_response. Own nodes end the matched set. Omitted on create: [{"type": "upstream"}] when no reverse site's hostname matches the host pattern (the forward proxy), [{"type": "continue"}] on a reverse site with an upstream, [] on a site with no upstream. A Call to this pipeline runs its before, own implementation nodes and after and skips a pivot. Nodes as in before.|
    end

    attribute :after, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|Nodes run on the response (head, then body), whichever made it: the upstream, an inner pipeline or this pipeline's own implementation. Response sides run innermost first. No Continue or Upstream here. Nodes as in before.|
    end

    attribute :on_error, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description "Nodes run when an error no try caught reaches the pipeline, in the phase the error happened in; error.type, error.message, error.status and error.cause (the error an inner On error was handling when it failed itself) are readable. On error runs innermost first: one that finishes without answering passes the error to the next outer pipeline's, one that fails passes its own error. Usually ends in a Respond step; when none answers the exchange gets the error answer (500 for the pipeline's own failures, 502 for the upstream's, 504 for a time-out). An On error's answer gets the response sides of the pipelines outside it, never its own."
    end

    # The parameters a Call passes or, for a wrapper, the pipelines inside
    # it fill (`Pipelines.Declarations`, spec 059, Q10).
    attribute :parameters, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|The pipeline's parameters, like a function signature, in order: [{"name": a letter or _ first, then letters, digits and _ (at most 64), "required": true or false (default false), "type": "text" (default), "number", "boolean" or "json", "kind": "input" (default) or "inner", "default": the value an omitted optional one gets (not on a required one; it must convert to the type), "description": text}], at most 32, each name once. Both kinds are read as input (the location {"in": "input", "name": ...}, ${input.<name>}, an input condition, Lua input.<name>). Empty: nothing is declared, and a Call passes any input. Declared: a step may read only these names (save refuses another). An input parameter is passed by a Call step or Lua pipeline.call: a caller passing a name not declared, or an inner parameter, is refused at save, one omitting a required one is warned about; at run time, before any step runs, an omitted optional one gets its default, each value is converted (number and boolean also take their text, json parses a text), and a missing required one, a value that does not convert or a name not declared fails the Call with input_error. Only an omitted input is missing: an empty text is a value. An inner parameter belongs to a pipeline whose Implementation is a Continue: the pipelines inside it fill it with a To row to {"in": "outer", "name": ...}, and it is read only once the pipelines inside have answered (in After, On error, or a catch around the Continue; save refuses a read before), as written or else its default. Save refuses an inner pipeline writing a name no wrapper around it declares, and warns about an endpoint that matches and does not fill a required one. At run time, when the response comes back through the Continue from an endpoint that fills any of them, a required one missing or of the wrong type fails the Continue with input_error before the After runs. A call skips a wrapper's Continue, so a called wrapper reads its inner parameters as missing (or their defaults).|
    end

    attribute :context, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|What this pipeline establishes for itself, the pipelines inside it and the pipelines they call, in order: [{"name": a letter or _ first, then letters, digits and _ (at most 64), "type": "text" (default), "number", "boolean" or "json", "description": text}], at most 32, each name once, no name shared with parameters. Only this pipeline writes a name, once, from a Before step that runs on the request head, with a To row to {"in": "context", "name": ...}; it is read as context.<name> by this pipeline, every pipeline inside it and every pipeline they call (${context.<name>}, {"in": "context", "name": ...}, a context condition, Lua context.<name>). A value not written reads as missing.|
    end

    attribute :deadline_ms, :integer do
      allow_nil? false
      default 10_000
      public? true
      constraints min: 1, max: 600_000

      description "The pipeline's budget of step time per exchange, in milliseconds (default 10000): every step's time is taken from it, across the request and response phases; the wait for the upstream is not. A step that starts with none left fails with deadline."
    end

    attribute :body_max_bytes, :integer do
      allow_nil? true
      public? true
      constraints min: 0

      description "The largest request or response body, in bytes, this pipeline's body steps take; 0 is the instance's ceiling on a held body (1 GiB by default), past which a body is always refused; a larger limit holds up to the ceiling too. Unset, the tenant's body inspection cap applies. When several matched pipelines set one, the largest applies to the exchange (0 above all). Past the tenant's spool threshold a held body is written to the body storage directory while the steps run. Over the limit, over_limit decides."
    end

    attribute :over_limit, :string do
      allow_nil? false
      default "refuse"
      public? true

      description "What this pipeline's body steps do with a body the proxy cannot hold: one over body_max_bytes or the tenant's body inspection cap, or one it cannot hold for another reason (body transformations off for the tenant, a coding it cannot decode, an event stream, a 206, the held-bytes or held-disk budget, a failed spool). refuse (default) fails the first body step the walk reaches, with body_too_large for a size (413 for a request body, 502 for a response body) and body_unavailable otherwise (502; 503 when a budget is full), which a catch or On error can answer; bypass skips the body steps and sends the body on untouched; warn holds the body whole up to the instance's ceiling, never streamed, and runs every body step on a body over the limit as on any other, and lets a body a step leaves past the limit go on, with a line on each such step in the execution, a log line and a tenant notification at most once a minute (a body it cannot hold for another reason is refused as under refuse, and a body a step leaves past the ceiling fails body_too_large). A trigger's message run never bypasses: it refuses where bypass would skip, and refuses a body a step leaves past the limit even under warn. A message without a body (a request without one, a HEAD, 204 or 304 response) is never refused. A body past the instance's ceiling (which a body_max_bytes of 0, or one at or above it, holds up to) is refused whatever over_limit says."
    end

    attribute :failure_log_level, :string do
      allow_nil? false
      default "debug"
      public? true

      description "The level at which the proxy's log records a failure of one of this pipeline's steps: off, debug (default), info, warning or error. A failure is the pipeline's outcome, recorded in its execution either way: a Fail step, a status outside a Request step's success statuses, an input that does not convert, a script error, a deadline. A step that crashed is a fault of the proxy and is logged as an error whatever this says."
    end

    attribute :request_body_index, :string do
      allow_nil? false
      default "auto"
      public? true

      description "When the request body's JSON index is built, which every JSON path read of the exchange then shares, so a large body is parsed once: auto (default) at the first step that reads a JSON path of a large body or writes one of any body; always before the first request body step, whether a step reads the body or not; off never kept, each read scanning the body on its own and a write editing through one it drops. When several matched pipelines set it, always wins over off, and off over auto. Each execution records the value the exchange ran with and whether an index was built."
    end

    attribute :response_body_index, :string do
      allow_nil? false
      default "auto"
      public? true

      description "As request_body_index, for the response body."
    end

    # The access block (`Pipelines.Access`): who may run the pipeline once it
    # is picked. All three empty: anyone.
    attribute :access_groups, {:array, :string} do
      allow_nil? false
      default []
      public? true

      constraints max_length: 32,
                  items: [match: ~r/^[a-z0-9][a-z0-9._-]{0,63}$/, max_length: 64]

      description "Groups whose clients may run this pipeline: a client in one of them (Client.groups) is allowed. With access_clients, the pipeline's access block; both empty (default): anyone may run it. A client the block does not allow is answered 403 forbidden when the pipeline is picked, before any of its steps runs and without falling through to another pipeline. Each name lower-case letters, digits, ., _ and -, at most 64 characters; at most 32."
    end

    attribute :access_clients, {:array, :uuid} do
      allow_nil? false
      default []
      public? true
      constraints max_length: 100

      description "Clients (by id) who may run this pipeline, whatever their groups. With access_groups, the pipeline's access block; both empty (default): anyone may run it. An id that names no client of the tenant allows no one."
    end

    attribute :access_scopes, {:array, :string} do
      allow_nil? false
      default []
      public? true
      constraints max_length: 32, items: [match: ~r/^[\x21\x23-\x5B\x5D-\x7E]{1,128}$/]

      description "Scopes a client must all carry to run this pipeline, from the token it signed in with (a JWT's scope claim, TrustedIssuer.scope_claim). Checked as well as access_groups and access_clients when those are set; on its own, any signed-in caller with the scopes may run it. A caller signed in another way carries none. Each scope 1 to 128 printable characters, no space, quote or backslash (RFC 6749); at most 32."
    end

    # Which saved state of the pipeline this is: 1 when created, one more
    # with every update that changes it (`Changes.BumpRevision`). What the
    # proxy records of a run names it, and the version of each save holds
    # it, so an old exchange's pipeline is shown as it ran
    # (`Pipelines.Revisions`). Not accepted by any action.
    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true

      description "Which saved state of the pipeline this is: 1 when it is created, one more with every save that changes it. An execution records the revision its pipeline ran at (pipeline_revision), an exchange the revisions of the pipelines that applied to it (applied_pipeline_revisions); the pipeline's version of that save holds the definition."
    end

    # The revision everyone gets where the tenant has release control on;
    # null for a pipeline never released. Written by a release
    # (`Changes.ApplyRelease`) and accepted by no action. Not versioned: a
    # release is no save.
    attribute :released_revision, :integer do
      public? true

      description "The revision everyone gets where the tenant has release control on; null for a pipeline never released. Ignored while release control is off."
    end

    # Key-value labels for organizing and filtering pipelines
    attribute :labels, :map do
      default %{}
      public? true
      description "Key-value labels for organizing and filtering pipelines"
    end

    # The exchange the pipeline is connected to: the one it was made from
    # (Create Pipeline in the monitor or Search, the `from-exchange` route,
    # the MCP tool), one connected in the editor's Connected Exchange box or
    # the flow's Executions tab (`:connect_exchange`), which
    # the editor's preview can run against. Not a foreign key: exchanges live in the
    # partitioned traffic store and retention deletes them, so the id may
    # name an exchange that is no longer stored. Not exported: an exchange id
    # means nothing in another tenant or installation.
    attribute :source_exchange_id, :uuid do
      public? true

      description "The recorded exchange this pipeline is connected to (the one it was made from, or one connected in the editor or the flow's Executions tab), if any; it may no longer be stored"
    end

    # A copy of the connected exchange, taken whenever `source_exchange_id`
    # is set or changed (`Changes.SnapshotLinkedExchange`) and cleared with
    # it, so the editor's preview, its completions and the "Connected
    # exchange" line still work once retention has removed the exchange, or
    # its executions. Built by `Pipelines.ExchangeSnapshot.build_for_pipeline/1`
    # from the exchange as recorded (already redacted), with its executions
    # and the outputs of its calls; masked where it is shown, as the
    # exchange is. Private (not in the JSON:API or the MCP tools: it holds
    # raw recorded values) and not selected by default: the proxy's reads
    # of the pipelines never need it, the editor loads it when the linked
    # exchange is gone.
    attribute :linked_exchange_snapshot, :map do
      public? false
      select_by_default? false
    end

    # When the copy above was taken.
    attribute :linked_exchange_snapshot_at, :utc_datetime_usec do
      public? false
    end

    # The outputs of the pipeline's played steps (`Pipelines.SavedStepOutputs`),
    # keyed by step id: what a step that reaches outside wrote when it ran
    # for real, which a later preview feeds to the steps after it. A cache
    # of real calls, not part of the definition: not in versions, not
    # exported, not imported. Private (not in the JSON:API or the MCP
    # tools: raw values) and not selected by default: the proxy's reads of
    # the pipelines never need it, the editor and the preview load it.
    attribute :step_outputs, :map do
      allow_nil? false
      default %{}
      public? false
      select_by_default? false
    end

    # When the record or a part of it last changed (`Changes.TouchParent`);
    # `updated_at` is the record's own row alone, and a save checks it.
    attribute :changed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      writable? false
      default &DateTime.utc_now/0
      update_default &DateTime.utc_now/0
      match_other_defaults? true
      description "When the record or a part of it last changed: a pipeline test or a trigger."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
    end

    has_many :pipeline_executions, Alternera.Pipelines.PipelineExecution
  end

  calculations do
    calculate :conditions_count, :integer, expr(length(conditions))

    calculate :steps_count,
              :integer,
              expr(
                length(before) + length(implementation) + length(^ref(:after)) + length(on_error)
              )

    calculate :callers, {:array, :map}, Calculations.Callers do
      public? true

      description "The tenant's other pipelines that call this one (Call steps by id or name, literal pipeline.call in a Script), as id and name, sorted by name; nil when they could not be read. A pipeline with clients cannot be deleted."
    end
  end

  identities do
    # The error names `name`, the field a client can change, not the tenant.
    identity :unique_name_per_tenant, [:tenant_id, :name], field_names: [:name]
  end
end
