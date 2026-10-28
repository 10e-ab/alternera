defmodule AlterneraProxy.Testing.TestUpdateCandidate do
  @moduledoc """
  Represents a potential update to a test based on a newer, similar HTTP exchange.

  When the staleness checker detects that a test's response may be outdated
  (by finding newer exchanges with similar request patterns but different responses),
  it creates update candidates that show the differences and allow users to
  review and apply updates.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias AlterneraProxy.Testing.Errors.NotDismissed
  alias AlterneraProxy.Testing.Review

  # The shape of `Review.dismissed_view/1`, typed so the JSON:API's generated
  # OpenAPI spec and reference page document what `list_dismissed` and
  # `restore` answer.
  @dismissed_view_fields [
    id: [type: :uuid, allow_nil?: false],
    test_id: [type: :uuid, allow_nil?: false],
    comparison: [
      type: :string,
      allow_nil?: false,
      description: "update, status_only or body_drift"
    ],
    changes: [
      type: {:array, :string},
      allow_nil?: false,
      description: "The parts of the response the change touches: body, headers, status"
    ],
    detected_at: [type: :utc_datetime_usec, allow_nil?: false],
    dismissed_at: [type: :utc_datetime_usec, description: "nil once restored"],
    dismissed_reason: [type: :string]
  ]

  postgres do
    table "test_update_candidates"
    repo AlterneraProxy.Repo

    references do
      # A pipeline test's stub (spec 067 S7) goes with its candidates.
      reference :pipeline_test_stub, on_delete: :delete
    end

    custom_indexes do
      index [:pipeline_test_stub_id]
    end

    check_constraints do
      check_constraint :test_id, "one_owner",
        check: "(test_id IS NULL) <> (pipeline_test_stub_id IS NULL)",
        message: "a candidate belongs to a mock or to a pipeline test's stub"
    end
  end

  # Only the dismissal round-trip is on the JSON:API: a candidate's diff is
  # recorded traffic, and these two actions answer with `Review.dismissed_view/1`,
  # which carries no value, rather than the record.
  json_api do
    type "test_update_candidate"

    routes do
      base "/tenants/:tenant_id/test-update-candidates"
      route :get, "/dismissed/:test_id", :list_dismissed
      route :post, "/:id/restore", :restore
    end
  end

  code_interface do
    domain AlterneraProxy.Testing
    define :create
    define :update
    define :apply_update
    define :dismiss_update
    define :restore_dismissed
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :test_id,
        :pipeline_test_stub_id,
        :exchange_id,
        :similarity_score,
        :diff_summary,
        :response_diff,
        :headers_diff,
        :status_code_changed,
        :detected_at
      ]
    end

    update :update do
      primary? true

      accept [
        :similarity_score,
        :diff_summary,
        :response_diff,
        :headers_diff,
        :status_code_changed,
        :dismissed_at,
        :applied_at,
        :dismissed_reason
      ]
    end

    update :apply_update do
      accept []
      require_atomic? false

      change AlterneraProxy.Testing.Changes.SettleOnce

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :applied_at,
          DateTime.utc_now()
        )
      end
    end

    update :dismiss_update do
      accept [:dismissed_reason]
      require_atomic? false

      change AlterneraProxy.Testing.Changes.SettleOnce

      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :dismissed_at,
          DateTime.utc_now()
        )
      end
    end

    action :list_dismissed, {:array, :map} do
      description "The test's dismissals that still hide a change from the staleness check, newest first."

      constraints items: [fields: @dismissed_view_fields]

      argument :test_id, :uuid, allow_nil?: false

      run fn input, context ->
        opts = [actor: context.actor, tenant: context.tenant]

        with {:ok, candidates} <-
               Review.dismissed_candidates(input.arguments.test_id, opts) do
          {:ok, Enum.map(candidates, &Review.dismissed_view/1)}
        end
      end
    end

    action :restore, :map do
      description "Take a dismissal back: the candidate is pending again and later checks offer its change."

      constraints fields:
                    @dismissed_view_fields ++
                      [state: [type: :string, allow_nil?: false, description: "pending"]]

      argument :id, :uuid, allow_nil?: false

      run fn input, context ->
        opts = [actor: context.actor, tenant: context.tenant]

        case Review.restore_candidate(input.arguments.id, opts) do
          {:ok, restored} ->
            {:ok,
             restored
             |> Review.dismissed_view()
             |> Map.put(:state, "pending")}

          # Logged by `Review.restore_candidate/2`; an atom is not an Ash error,
          # so it is turned into one the JSON:API renders as a 409.
          {:error, :not_dismissed} ->
            {:error, NotDismissed.exception(candidate_id: input.arguments.id)}

          {:error, :covered_by_rules} ->
            {:error,
             NotDismissed.exception(candidate_id: input.arguments.id, covered_by_rules?: true)}

          {:error, error} ->
            {:error, error}
        end
      end
    end

    # Takes a dismissal back: the candidate is pending again, and the change
    # it shows stops hiding later ones (`Testing.DismissedChanges`). Only a
    # dismissed, never-applied row matches the UPDATE, so restoring twice or
    # restoring an applied candidate answers `StaleRecord`.
    update :restore_dismissed do
      accept []
      require_atomic? false

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.filter(expr(not is_nil(dismissed_at) and is_nil(applied_at)))
        |> Ash.Changeset.force_change_attribute(:dismissed_at, nil)
        |> Ash.Changeset.force_change_attribute(:dismissed_reason, nil)
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all update candidates
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Test staleness detection (and the update candidates it produces) is a
    # licensed feature. `AlterneraProxy.Workers.TestStalenessChecker.perform/1`
    # already refuses to run at all when :test_staleness is disabled (it never
    # reaches `TestUpdateCandidate.create/1` on free tier), so this gate is
    # about closing the data-layer hole for MCP/JSON:API/controller paths that
    # could otherwise create, read, apply, or dismiss candidates directly.
    #
    # NOTE: this resource has no `actor_attribute_equals(:system, true)`
    # bypass (unlike most other resources in this codebase) — only the
    # AshAuthentication interaction and super-admin bypasses above. The
    # staleness worker's create call passes no actor at all (see
    # TestStalenessChecker), so it isn't exempted by an actor-based bypass;
    # it is exempted upstream by the worker's own license check instead.
    policy always() do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :test_staleness}
      authorize_if always()
    end

    # The dismissal round-trip over the JSON:API. Listing is a read; restoring
    # is a write and needs the role every other candidate write needs, from a
    # key as from a session (the update it runs re-checks the membership).
    policy action(:list_dismissed) do
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action(:restore) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    # For create actions, check actor's membership directly
    policy action_type(:create) do
      authorize_if always()
    end

    # Tenant admins and test admins can update/destroy candidates in their tenant
    policy action_type([:update, :destroy]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    # Log viewers can read candidates in their tenant
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :similarity_score, :float do
      allow_nil? false
      public? true
      description "Similarity score between test and exchange (0.0-1.0, threshold usually 0.7)"
    end

    attribute :diff_summary, :map do
      public? true
      default %{}
      description "High-level summary of differences (fields added/changed/removed)"
    end

    attribute :response_diff, :string do
      public? true
      description "Detailed diff of response bodies"
    end

    attribute :headers_diff, :map do
      public? true
      default %{}
      description "Diff of response headers (stable headers only)"
    end

    attribute :status_code_changed, :boolean do
      public? true
      default false
      description "Whether the status code changed between test and exchange"
    end

    attribute :detected_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When this update candidate was detected"
    end

    attribute :dismissed_at, :utc_datetime_usec do
      public? true
      description "When this candidate was dismissed (user chose not to apply)"
    end

    attribute :applied_at, :utc_datetime_usec do
      public? true
      description "When this candidate was applied to update the test"
    end

    attribute :dismissed_reason, :string do
      public? true
      description "Reason for dismissing this update candidate"
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :test, AlterneraProxy.Testing.Test do
      allow_nil? true
      public? true
      description "The mock that may need updating; nil for a pipeline test's stub"
    end

    belongs_to :pipeline_test_stub, AlterneraProxy.Testing.PipelineTestStub do
      allow_nil? true
      public? true
      description "The pipeline test's stub that may need updating (spec 067); nil for a mock"
    end

    belongs_to :exchange, AlterneraProxy.Proxy.HttpExchange do
      allow_nil? false
      public? true
      description "The newer exchange that shows potential changes"
    end
  end

  calculations do
    calculate :is_pending, :boolean, expr(is_nil(applied_at) and is_nil(dismissed_at)) do
      public? true
      description "Whether this update is still pending review"
    end
  end
end
