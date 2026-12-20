defmodule Alternera.Intakes.IntakeDraftChange do
  @moduledoc """
  A request's one draft change, after its first submit: the answers
  someone changed and has not saved yet, kept between sittings until it is
  saved as a version or thrown away (`Intakes.Versions`).

  `values` is a key (an answer's, or one of `Intakes.Versions.parts/0`) to
  its new value; `marks` the same key to `%{"by", "by_id", "at"}`, who
  changed it and when. Whoever may change the request and changes an
  answer while it is open joins it. Nobody else reads it: the deciders,
  the assistant, releases and guests read the saved version
  (`Intake.answers`).

  At most one per request (`unique_intake`).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "intake_draft_changes"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :started_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :start do
      primary? true
      accept [:intake_id, :values, :marks, :started_by_id]
    end

    create :import do
      accept [:intake_id, :values, :marks, :started_by_id, :inserted_at]
    end

    update :put do
      primary? true
      accept [:values, :marks]
      require_atomic? false
    end

    destroy :discard do
      primary? true
      require_atomic? false
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    # Written only by `Intakes.Versions`, as the system actor, once the
    # request's own policy allowed the change (`Intake`'s `:apply_version`).
    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end

    # Read by whoever may change the request: its requester, its builder
    # and a tenant admin. Nobody else sees a draft.
    policy action_type(:read) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin, :log_viewer]}

      authorize_if expr(
                     intake.requester_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
      forbid_if Alternera.Intakes.Checks.ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )

      authorize_if expr(
                     intake.assignee_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :values, :map do
      allow_nil? false
      default %{}
      public? true
      description "Key to the answer's new value."
    end

    attribute :marks, :map do
      allow_nil? false
      default %{}
      public? true
      description ~s[Key to %{"by", "by_id", "at"}: who changed it and when.]
    end

    attribute :inserted_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
      writable? true
    end

    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :started_by, Alternera.Accounts.User do
      allow_nil? true
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_intake, [:intake_id]
  end
end
