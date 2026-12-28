defmodule Alternera.Testing.PipelineTest do
  @moduledoc """
  A pipeline test (spec 067): one saved request with what the pipelines
  should make of it, owned by one pipeline.

    * `input` — the request as the client sent it, `%{"method", "url",
      "headers", "body"}`. A header value may be replaced by a fixed test
      value or a `{{NAME}}` / `{{secret.NAME}}` reference, resolved when
      the test runs. `input_body_is_truncated` marks a body that is only
      the start of the recorded one (`input_body_size` its whole size): a
      test saved from an exchange that kept only part of it.
    * the stubs (`Testing.PipelineTestStub`) — the upstream's answer and
      the answers to the calls the Request steps made, frozen when the
      test was saved. They never answer live traffic: no live read path
      touches their table (research R1).
    * `expectations` — an `Testing.Assertions.Evaluator` tree
      (`Pipelines.TestRun.Compare`): what goes upstream, what the client
      gets, which pipeline answered, what was written to the store.
    * `ignored_diff_patterns` — the staleness ignore-rule format; its body
      paths are left out of every body comparison.
    * `store_seed` — the run's private store before it starts,
      `[%{"store", "key", "value", "age_ms", "ttl_ms"}]`.
    * `redaction_flags` — the `[REDACTED]` input values a step read when
      the test was saved (FR-015).
    * `staleness` — how the staleness check compares the stubs with newer
      traffic: on their structure (the default) or in full, and the
      response headers a person watches per answer (`Testing.StubStaleness`).

  A test may belong to a request's draft of the pipeline
  (`request_draft_id`, `Pipelines.RequestDraft`): it says what the request
  asks for, runs against the draft, and is not one of the pipeline's tests.
  So `:read` and `:list_for_pipeline` leave such tests out, for every
  count, export, release and staleness check that reads a pipeline's tests;
  `:any` reads both, for a test named by its id or a reader that shows the
  requests' own.

  The test goes with its pipeline: the foreign key removes it, and its
  stubs, when the pipeline is deleted. Who may write one is who may write
  a mock: a tenant admin or a developer.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Alternera.Testing.PipelineTestNotifier],
    extensions: [AshPaperTrail.Resource, AshJsonApi.Resource],
    # On purpose: `:any` reads the requests' tests too.
    primary_read_warning?: false

  alias Alternera.Testing.PipelineTestApi
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.StubStaleness

  @editable [
    :name,
    :labels,
    :enabled,
    :input,
    :input_body_is_truncated,
    :input_body_size,
    :expectations,
    :ignored_diff_patterns,
    :store_seed,
    :redaction_flags,
    :staleness
  ]

  postgres do
    table "pipeline_tests"
    repo Alternera.Repo

    references do
      reference :pipeline, on_delete: :delete
      reference :tenant, on_delete: :restrict
      reference :request_draft, on_delete: :delete
    end

    custom_indexes do
      index [:pipeline_id]
      index [:request_draft_id], where: "request_draft_id IS NOT NULL"
      index [:tenant_id, :capture_test_id]
    end
  end

  # The JSON:API (spec 067 S11, `contracts/json-api.md`). Every route is a
  # generic action answering `PipelineTestApi`'s map: a resource route
  # would serialise the stored input, stubs and expectations, which are
  # recorded traffic and must reach a caller masked (FR-071).
  json_api do
    type "pipeline_test"

    routes do
      base "/tenants/:tenant_id/pipeline-tests"
      route :get, "/", :api_list, query_params: [:pipeline_id, :label]
      route :post, "/from-exchange", :api_create_from_exchange
      route :post, "/run", :api_run
      route :post, "/run-draft", :api_run_draft
      route :post, "/updates/:candidate_id/update-answer", :api_update_answer
      route :post, "/updates/:candidate_id/ignore", :api_ignore_update
      route :post, "/updates/:candidate_id/dismiss", :api_dismiss_update
      route :get, "/:id/history", :api_history
      route :get, "/:id/ignorable", :api_ignorable
      route :get, "/:id/updates", :api_updates
      route :post, "/:id/accept", :api_accept
      route :post, "/:id/ignore", :api_ignore
      route :post, "/:id/check-staleness", :api_check_staleness
      route :get, "/:id", :api_get
      route :patch, "/:id", :api_update
      route :delete, "/:id", :api_delete
    end
  end

  paper_trail do
    change_tracking_mode(:changes_only)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    metadata :api_key_name, :string, allow_nil?: true
    ignore_attributes([:inserted_at, :updated_at])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      public?: true
    )
  end

  code_interface do
    domain Alternera.Testing
    define :create
    define :update
    define :accept_result, args: [:expectations]
    define :destroy
    define :list_for_pipeline, args: [:pipeline_id]
    define :list_for_requests, args: [:pipeline_id]
  end

  actions do
    defaults [:destroy]

    # The pipelines' own tests: a request's stay with its draft.
    read :read do
      primary? true
      filter expr(is_nil(request_draft_id))
    end

    read :any do
      description "Tests of the pipelines and of the requests' drafts alike."
    end

    action :api_list, :map do
      description "The tenant's pipeline tests: name, labels, enabled, owner, latest stored outcome, pending updates."
      argument :pipeline_id, :uuid, description: "Only this pipeline's tests"
      argument :label, :string, description: ~s(Only tests with this label, "key:value" or "key")
      run fn input, context -> PipelineTestApi.list(input.arguments, context) end
    end

    action :api_get, :map do
      description "One pipeline test: input, stubs, expectations, ignore rules and seed, masked for the caller."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.get(input.arguments, context) end
    end

    action :api_create_from_exchange, :map do
      description "Save a recorded exchange as a pipeline test, its snapshot from a run on the saved pipelines."
      argument :exchange_id, :uuid, allow_nil?: false

      argument :pipeline_id, :uuid,
        description: "The owner; default: the innermost pipeline that applied"

      run fn input, context -> PipelineTestApi.create_from_exchange(input.arguments, context) end
    end

    action :api_update, :map do
      description "Change a pipeline test's name, labels, enabled, input, expectations, ignore rules or seed."
      argument :id, :uuid, allow_nil?: false
      argument :name, :string
      argument :labels, :map
      argument :enabled, :boolean
      argument :input, :map
      argument :expectations, :map
      argument :ignored_diff_patterns, :map
      argument :store_seed, {:array, :map}

      argument :staleness, :map,
        description:
          ~s({"compare": "structure" | "full", "headers": {"<answer>": ["etag"]}}: how the ) <>
            "staleness check compares the stubs"

      argument :expected_updated_at, :utc_datetime_usec,
        description: "The test's updated_at as you read it; refused (409) if it moved since"

      run fn input, context -> PipelineTestApi.update(input.arguments, context) end
    end

    action :api_delete, :map do
      description "Delete a pipeline test with its stubs."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.delete(input.arguments, context) end
    end

    action :api_history, :map do
      description "A pipeline test's last 20 stored results, with the owner's version each ran against."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.history(input.arguments, context) end
    end

    action :api_run, :map do
      description "Run pipeline tests on the saved pipelines and store the run; the answer waits " <>
                    "for it, so a scope of more than 100 enabled tests is refused."

      argument :scope, :map,
        allow_nil?: false,
        description:
          ~s({"test_id": id}, {"pipeline_id": id}, {"labels": [[key, value], ...]} or {"all": true})

      run fn input, context -> PipelineTestApi.run(input.arguments, context) end
    end

    action :api_run_draft, :map do
      description "Run a pipeline's tests against a draft of it, given as the preview takes one. Not stored."
      argument :pipeline_id, :uuid, allow_nil?: false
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

    action :api_accept, :map do
      description "Accept new result: a run on the saved pipelines becomes the test's expectations. " <>
                    "Refused (invalid id) when the pipeline was saved while the test ran; accept again."

      argument :id, :uuid, allow_nil?: false
      argument :expected_updated_at, :utc_datetime_usec
      run fn input, context -> PipelineTestApi.accept(input.arguments, context) end
    end

    action :api_ignorable, :map do
      description "What each failing expectation of a run on the saved pipelines may ignore."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.ignorable(input.arguments, context) end
    end

    action :api_ignore, :map do
      description "Ignore this field: a header (this test) or a JSON body path (this test, or tenant-wide)."
      argument :id, :uuid, allow_nil?: false

      argument :field, :map,
        allow_nil?: false,
        description: ~s({"header": name} or {"body_path": "$.path"})

      argument :scope, :string, description: ~s|"test" (default) or "tenant"|
      argument :expected_updated_at, :utc_datetime_usec
      run fn input, context -> PipelineTestApi.ignore(input.arguments, context) end
    end

    action :api_updates, :map do
      description "A pipeline test's pending staleness updates, masked."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.updates(input.arguments, context) end
    end

    action :api_check_staleness, :map do
      description "Check a pipeline test's stubs for staleness now."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.check_staleness(input.arguments, context) end
    end

    action :api_update_answer, :map do
      description "Update the saved answer from a staleness update; the owner's tests run again."
      argument :candidate_id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.update_answer(input.arguments, context) end
    end

    action :api_ignore_update, :map do
      description "Ignore a field of a staleness update in the pipeline test's rules."
      argument :candidate_id, :uuid, allow_nil?: false
      argument :field, :map, allow_nil?: false
      argument :scope, :string
      run fn input, context -> PipelineTestApi.ignore_update(input.arguments, context) end
    end

    action :api_dismiss_update, :map do
      description "Dismiss a staleness update."
      argument :candidate_id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.dismiss_update(input.arguments, context) end
    end

    create :create do
      primary? true

      accept @editable ++
               [
                 :pipeline_id,
                 :request_draft_id,
                 :capture_test_id,
                 :input_digest,
                 :source_exchange_id
               ]

      argument :stubs, {:array, :map}, default: []
      change set_attribute(:last_snapshot_at, &DateTime.utc_now/0)
      change manage_relationship(:stubs, type: :create)
    end

    update :update do
      primary? true
      accept @editable
      require_atomic? false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The test's updated_at as you last read it; the update is refused if the test changed since."
      end

      validate Alternera.Testing.Validations.ExpectedUpdatedAt

      # Capture finds a test by its input (`PipelineTestCreator`): an edited
      # input is found by its new digest.
      change fn changeset, _context ->
        case Ash.Changeset.fetch_change(changeset, :input) do
          {:ok, %{} = input} ->
            Ash.Changeset.force_change_attribute(
              changeset,
              :input_digest,
              PipelineTestFromExchange.digest(input)
            )

          _unchanged ->
            changeset
        end
      end

      change {Alternera.Editing.RecheckUpdatedAt,
              validation: Alternera.Testing.Validations.ExpectedUpdatedAt, read: :any}
    end

    # `PipelineTests.take_over/2`: the request's draft went into the pipeline.
    update :take_over do
      description "Make a request's test one of the pipeline's own."
      accept []
      change set_attribute(:request_draft_id, nil)
      require_atomic? false
    end

    # `PipelineTests.rename_steps/4`: the fingerprints from before the rename.
    update :keep_fingerprints do
      description "Remember what the test was before a renamed step was carried through it."
      accept [:renamed]
      require_atomic? false
    end

    update :accept_result do
      description "Accept new result: the run's snapshot becomes the expectations"
      accept []
      argument :expectations, :map, allow_nil?: false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The test's updated_at as you last read it; the update is refused if the test changed since."
      end

      validate Alternera.Testing.Validations.ExpectedUpdatedAt

      change {Alternera.Editing.RecheckUpdatedAt,
              validation: Alternera.Testing.Validations.ExpectedUpdatedAt, read: :any}

      change set_attribute(:expectations, arg(:expectations))
      change set_attribute(:last_snapshot_at, &DateTime.utc_now/0)
      require_atomic? false
    end

    read :list_for_pipeline do
      argument :pipeline_id, :uuid, allow_nil?: false
      filter expr(pipeline_id == ^arg(:pipeline_id) and is_nil(request_draft_id))
      prepare build(sort: [inserted_at: :asc], load: [:stubs])
    end

    read :list_for_requests do
      description "The tests the requests' drafts of a pipeline hold."
      argument :pipeline_id, :uuid, allow_nil?: false
      filter expr(pipeline_id == ^arg(:pipeline_id) and not is_nil(request_draft_id))
      prepare build(sort: [inserted_at: :asc], load: [:stubs])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # The API's generic actions: a member of the tenant. Each one reads and
    # writes through the actor, and `PipelineTestApi` asks for the test
    # writer's roles before a write, a run or a verdict.
    policy action_type(:action) do
      authorize_if {Alternera.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :developer, :log_viewer]}
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # As a mock (`Testing.Test`): a test holds recorded values, so a role
    # that reads recorded traffic masked must not make one.
    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    # The system's alone: it says that a test is still the one agreed on.
    policy action(:keep_fingerprints) do
      forbid_if always()
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [{Alternera.Pipelines.Pipeline, :pipeline_id}]},
           on: [:create, :update, :destroy]

    change Alternera.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]

    # Header names lower-case and once each, `owner/<step>` keyed by the
    # pipeline's id as the stubs are (`StubStaleness.stored/2`).
    change fn changeset, _context ->
             case Ash.Changeset.fetch_change(changeset, :staleness) do
               {:ok, setting} ->
                 Ash.Changeset.force_change_attribute(
                   changeset,
                   :staleness,
                   StubStaleness.stored(
                     setting,
                     Ash.Changeset.get_attribute(changeset, :pipeline_id)
                   )
                 )

               :error ->
                 changeset
             end
           end,
           on: [:create, :update]
  end

  validations do
    # The tenant's rules for test names (`Pipelines.Conventions`).
    validate {Alternera.Pipelines.Validations.Convention, field: :name, kind: :test_name} do
      on [:create, :update]
    end

    # A json_schema expectation's registry names exist (`AssertionSchemas`).
    validate {Alternera.Testing.Validations.AssertionSchemas, field: :expectations},
      before_action?: true

    validate Alternera.Testing.Validations.DraftOfPipeline, on: [:create]

    validate Alternera.Testing.Validations.StubStaleness do
      on [:create, :update]
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
    end

    attribute :labels, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :capture_test_id, :string do
      public? true
      description "ALTERNERA-TEST-ID of the traffic the test was captured from"
    end

    attribute :input, :map do
      allow_nil? false
      public? true
    end

    attribute :input_body_is_truncated, :boolean do
      allow_nil? false
      default false
      public? true

      description "The input's body is only the start of the recorded one: the exchange the test " <>
                    "was saved from kept only part of it. Cleared when the body is replaced."
    end

    attribute :input_body_size, :integer do
      public? true
      description "The whole recorded body's size in bytes when input_body_is_truncated"
    end

    attribute :input_digest, :string do
      public? true
      description "Digest of the input, for capture's already-saved check"
    end

    attribute :expectations, :map do
      public? true
    end

    attribute :ignored_diff_patterns, :map do
      public? true
    end

    attribute :store_seed, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :redaction_flags, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :source_exchange_id, :uuid do
      public? true
    end

    attribute :staleness, :map do
      allow_nil? false
      default %{}
      public? true

      description ~s(How the staleness check compares the stubs: {"compare": "structure" | "full", ) <>
                    ~s("headers": {"<answer>": [name]}}; structure when compare is absent)
    end

    attribute :renamed, :map do
      description ~s(The test's fingerprints before its steps were renamed, `%{"now", "before"}` (`Testing.PipelineTestFingerprint`\).)
    end

    attribute :last_snapshot_at, :utc_datetime_usec do
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      allow_nil? false
      public? true
      domain Alternera.Pipelines
    end

    belongs_to :request_draft, Alternera.Pipelines.RequestDraft do
      public? true
      attribute_writable? true
      domain Alternera.Pipelines

      description "The request's draft the test belongs to; nil for one of the pipeline's own tests."
    end

    has_many :stubs, Alternera.Testing.PipelineTestStub do
      public? true
      sort ordinal: :asc
    end
  end
end
