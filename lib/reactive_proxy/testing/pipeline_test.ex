defmodule ReactiveProxy.Testing.PipelineTest do
  @moduledoc """
  A pipeline test (spec 067): one saved request with what the pipelines
  should make of it, owned by one pipeline.

    * `input` — the request as the client sent it, `%{"method", "url",
      "headers", "body"}`. A header value may be replaced by a fixed test
      value or a `{{NAME}}` / `{{secret.NAME}}` reference, resolved when
      the test runs.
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

  The test goes with its pipeline: the foreign key removes it, and its
  stubs, when the pipeline is deleted. Who may write one is who may write
  a mock: a tenant admin or a test admin.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  @editable [
    :name,
    :labels,
    :enabled,
    :input,
    :expectations,
    :ignored_diff_patterns,
    :store_seed,
    :redaction_flags
  ]

  postgres do
    table "pipeline_tests"
    repo ReactiveProxy.Repo

    references do
      reference :pipeline, on_delete: :delete
      reference :tenant, on_delete: :restrict
    end

    custom_indexes do
      index [:pipeline_id]
      index [:tenant_id, :capture_test_id]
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

    belongs_to_actor(:user, ReactiveProxy.Accounts.User,
      domain: ReactiveProxy.Accounts,
      public?: true
    )
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :update
    define :accept_result, args: [:expectations]
    define :destroy
    define :list_for_pipeline, args: [:pipeline_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept @editable ++
               [:pipeline_id, :capture_test_id, :input_digest, :source_exchange_id]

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

      validate ReactiveProxy.Testing.Validations.ExpectedUpdatedAt

      change {ReactiveProxy.Editing.RecheckUpdatedAt,
              validation: ReactiveProxy.Testing.Validations.ExpectedUpdatedAt}
    end

    update :accept_result do
      description "Accept new result: the run's snapshot becomes the expectations"
      accept []
      argument :expectations, :map, allow_nil?: false

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The test's updated_at as you last read it; the update is refused if the test changed since."
      end

      validate ReactiveProxy.Testing.Validations.ExpectedUpdatedAt

      change {ReactiveProxy.Editing.RecheckUpdatedAt,
              validation: ReactiveProxy.Testing.Validations.ExpectedUpdatedAt}

      change set_attribute(:expectations, arg(:expectations))
      change set_attribute(:last_snapshot_at, &DateTime.utc_now/0)
      require_atomic? false
    end

    read :list_for_pipeline do
      argument :pipeline_id, :uuid, allow_nil?: false
      filter expr(pipeline_id == ^arg(:pipeline_id))
      prepare build(sort: [inserted_at: :asc], load: [:stubs])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # As a mock (`Testing.Test`): a test holds recorded values, so a role
    # that reads recorded traffic masked must not make one.
    policy action_type(:create) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {ReactiveProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  changes do
    change ReactiveProxy.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]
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
      description "REACTIVE-PROXY-TEST-ID of the traffic the test was captured from"
    end

    attribute :input, :map do
      allow_nil? false
      public? true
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

    attribute :last_snapshot_at, :utc_datetime_usec do
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, ReactiveProxy.Pipelines.Pipeline do
      allow_nil? false
      public? true
      domain ReactiveProxy.Pipelines
    end

    has_many :stubs, ReactiveProxy.Testing.PipelineTestStub do
      public? true
      sort ordinal: :asc
    end
  end
end
