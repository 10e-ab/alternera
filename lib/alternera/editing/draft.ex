defmodule Alternera.Editing.Draft do
  @moduledoc """
  The working copy of one document being edited (a pipeline, a test, an API
  definition or a request's draft of a pipeline).

  `rev` only ever increases; `apply_op` and `rebase` are compare-and-set on
  it, so two writers from the same base cannot both succeed. `dirty` is true
  while the draft holds unsaved edits. A draft is removed only by an explicit
  discard or by the deletion of its document.
  """

  use Ash.Resource,
    domain: Alternera.Editing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @log_cap 500

  postgres do
    table "editing_drafts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :start do
      primary? true

      accept [
        :tenant_id,
        :kind,
        :document_id,
        :document,
        :dirty,
        :base_updated_at,
        :base_version_id,
        :last_editor
      ]
    end

    read :by_key do
      get? true
      argument :kind, :atom, allow_nil?: false
      argument :document_id, :string, allow_nil?: false
      filter expr(kind == ^arg(:kind) and document_id == ^arg(:document_id))
    end

    read :dirty_for_kind do
      argument :kind, :atom, allow_nil?: false
      filter expr(kind == ^arg(:kind) and dirty == true)
    end

    update :apply_op do
      require_atomic? false

      argument :base_rev, :integer, allow_nil?: false
      argument :document, :map, allow_nil?: false
      argument :entry, :map, allow_nil?: false
      argument :last_editor, :string

      change Alternera.Editing.Changes.ApplyOp
    end

    update :rebase do
      require_atomic? false

      argument :base_rev, :integer, allow_nil?: false
      argument :document, :map, allow_nil?: false
      argument :base_updated_at, :utc_datetime_usec, allow_nil?: true
      argument :base_version_id, :uuid, allow_nil?: true
      argument :entry, :map, allow_nil?: false
      argument :last_editor, :string, allow_nil?: true

      change Alternera.Editing.Changes.Rebase
    end

    # A rename made in another pipeline, carried into this draft by the
    # save that made it (`Editing.RenameApply`): the draft keeps its unsaved
    # edits, takes the rename, and moves onto the stored version that save
    # wrote, so opening it finds base and stored in step.
    update :carry_rename do
      require_atomic? false

      argument :base_rev, :integer, allow_nil?: false
      argument :document, :map, allow_nil?: false
      argument :base_updated_at, :utc_datetime_usec, allow_nil?: true
      argument :base_version_id, :uuid, allow_nil?: true
      argument :move_base?, :boolean, default: false
      argument :entry, :map, allow_nil?: false

      change Alternera.Editing.Changes.CarryRename
    end

    update :mark_diverged do
      accept [:diverged_at, :diverged_by]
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
      constraints one_of: [:pipeline, :test, :api_definition, :request_draft]
      public? true
    end

    attribute :document_id, :string do
      allow_nil? false
      public? true
      description "A row id, or \"new:<uuid>\" for a document not saved yet."
    end

    attribute :document, :map do
      allow_nil? false
      public? true
    end

    attribute :rev, :integer do
      allow_nil? false
      default 0
      public? true
      description "Never reset; only ever increases."
    end

    attribute :dirty, :boolean do
      allow_nil? false
      default false
      public? true
      description "True while the draft holds unsaved edits."
    end

    attribute :base_updated_at, :utc_datetime_usec, public?: true
    attribute :base_version_id, :uuid, public?: true
    attribute :diverged_at, :utc_datetime_usec, public?: true
    attribute :diverged_by, :string, public?: true

    attribute :log, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :last_editor, :string, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
      define_attribute? false
      source_attribute :tenant_id
    end
  end

  identities do
    identity :unique_key, [:tenant_id, :kind, :document_id]
  end

  @doc "The most log entries a draft keeps."
  def log_cap, do: @log_cap
end
