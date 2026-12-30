defmodule Alternera.Testing.MigrationFinding do
  @moduledoc """
  One thing a migration's pipeline does differently from the platform it is to
  replace, over all the requests that showed it, and what a person decided:

    * `:open`: to be looked at;
    * `:accepted`: the pipeline's way is right;
    * `:ignored`: it does not matter;
    * `:fixed`: set by the comparison (`MigrationComparison`), when requests
      that had it no longer do. Found again, it is open again.

  `key` names it without its values (`Testing.Difference`), so it is the same
  finding in the next comparison. The values themselves are recorded traffic
  and are not kept here, where they would outlive it and be masked for one
  viewer, but for the two statuses of an answer, which are in `key` and
  `name`: `MigrationComparison.examples/3` runs one of `exchange_ids` again.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Pipelines.MigrationUnit

  postgres do
    table "migration_findings"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :unit, on_delete: :delete
      reference :decided_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :found do
      accept [:unit_id, :key, :outcome, :where, :part, :name, :exchange_ids, :last_seen_at]
      upsert? true
      upsert_identity :unique_key
      upsert_fields [:outcome, :where, :part, :name, :exchange_ids, :last_seen_at]
    end

    update :set_status do
      accept [:status]
    end

    # `Intakes.MigrationProposal`.
    update :propose do
      accept [:proposed_row_id]
      require_atomic? false

      validate attribute_equals(:status, :accepted),
        message: "only a difference that was accepted is proposed for the spec"
    end

    update :decide do
      accept [:status]
      require_atomic? false

      validate attribute_in(:status, [:open, :accepted, :ignored]),
        message: "is open, accepted or ignored"

      change set_attribute(:decided_at, &DateTime.utc_now/0)
      change set_attribute(:proposed_row_id, nil)

      change fn changeset, %{actor: actor} ->
        Ash.Changeset.force_change_attributes(changeset, %{
          decided_by_id: Map.get(actor || %{}, :id),
          decided_by_name: Map.get(actor || %{}, :name)
        })
      end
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

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # The comparison writes as the system, after it asked who runs it.
    policy action([:found, :set_status]) do
      forbid_if always()
    end

    policy action([:decide, :propose]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id
    attribute :key, :string, allow_nil?: false, public?: true

    attribute :outcome, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:different, :failed, :not_compared]
    end

    attribute :where, :string do
      allow_nil? false
      public? true

      description "answer, order, step, copy (the old platform was asked and gave nothing to compare), recording (it has none of the backend calls the pipeline's could be answered from), or the call's method, host and path."
    end

    attribute :part, :string, allow_nil?: false, public?: true
    attribute :name, :string, public?: true

    attribute :status, :atom do
      allow_nil? false
      default :open
      public? true
      constraints one_of: [:open, :accepted, :ignored, :fixed]
    end

    attribute :exchange_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true

      description "The requests that had it in the last comparison of their site, the newest first."
    end

    attribute :last_seen_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :decided_at, :utc_datetime_usec, public?: true
    attribute :decided_by_name, :string, public?: true

    attribute :proposed_row_id, :string do
      public? true

      description "The row of the request's scenario changes that says it, once it was proposed for the spec."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :unit, MigrationUnit do
      allow_nil? false
      public? true
      attribute_writable? true
      domain Alternera.Pipelines
    end

    belongs_to :decided_by, Alternera.Accounts.User do
      domain Alternera.Accounts
      public? true
    end
  end

  identities do
    identity :unique_key, [:unit_id, :key]
  end
end
