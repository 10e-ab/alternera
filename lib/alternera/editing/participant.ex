defmodule Alternera.Editing.Participant do
  @moduledoc """
  Who is in a document being edited: one row per participant, refreshed by a
  heartbeat (`last_seen`). A row not seen for 90 seconds counts as gone.

  `kind: :review` rows are the tenant's test review (`Review.Session`,
  `document_id: "tenant"`); their `focus` is the item a participant is on.
  """

  use Ash.Resource,
    domain: Alternera.Editing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "editing_participants"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :upsert do
      primary? true

      accept [
        :tenant_id,
        :kind,
        :document_id,
        :participant_id,
        :instance_id,
        :name,
        :participant_kind,
        :mode,
        :focus,
        :last_seen
      ]

      upsert? true
      upsert_identity :unique_participant
      upsert_fields [:instance_id, :name, :participant_kind, :mode, :focus, :last_seen]
    end

    read :for_draft do
      argument :kind, :atom, allow_nil?: false
      argument :document_id, :string, allow_nil?: false

      filter expr(
               kind == ^arg(:kind) and document_id == ^arg(:document_id) and
                 last_seen > ago(90, :second)
             )
    end

    read :stale do
      filter expr(last_seen <= ago(90, :second))
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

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

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :kind, :atom do
      allow_nil? false
      constraints one_of: [:pipeline, :test, :api_definition, :request_draft, :review]
      public? true
    end

    attribute :document_id, :string, allow_nil?: false, public?: true
    attribute :participant_id, :string, allow_nil?: false, public?: true
    attribute :instance_id, :string, public?: true
    attribute :name, :string, public?: true

    attribute :participant_kind, :atom do
      constraints one_of: [:user, :agent]
      public? true
    end

    attribute :mode, :atom do
      constraints one_of: [:edit, :watch]
      public? true
    end

    attribute :focus, :string, public?: true
    attribute :last_seen, :utc_datetime_usec, allow_nil?: false, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
      define_attribute? false
      source_attribute :tenant_id
    end
  end

  identities do
    identity :unique_participant, [:tenant_id, :kind, :document_id, :participant_id]
  end
end
