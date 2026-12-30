defmodule Alternera.Conversations.Document do
  @moduledoc """
  A file of a request, a system or a person (exactly one of `intake_id`,
  `system_id`, `person_id`), of one of three kinds:

    * `:file`: uploaded, or attached to a message (`message_id`); its bytes
      are `data`, never read unless asked for (`select_by_default?` off),
      at most `max_bytes/0`.
    * `:page`: written here, in place; `body` is its Markdown. A page the
      assistant wrote is `drafted` until a person changes it.
    * `:generated`: made from the record it is on; `generated_from` says
      from what (`"brief"`: a request's brief), and it is drawn from the
      record each time it is read, so it follows it.

  Every member of the tenant reads every document, adds one and edits a
  page; its author or a tenant admin deletes it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Conversations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Conversations.ChangedNotifier]

  alias Alternera.Conversations.Changes
  alias Alternera.Conversations.Validations

  @kinds [:file, :page, :generated]
  @members [:tenant_admin, :developer, :log_viewer]
  @max_bytes 10 * 1024 * 1024

  @in_tenant [
    ids: [
      intake_id: "intakes",
      system_id: "external_systems",
      person_id: "people",
      message_id: "conversation_messages"
    ]
  ]

  postgres do
    table "conversation_documents"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :system, on_delete: :delete
      reference :person, on_delete: :delete
      reference :message, on_delete: :nilify
      reference :author_user, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :intake_id]
      index [:tenant_id, :system_id]
      index [:tenant_id, :person_id]
    end
  end

  json_api do
    type "document"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/documents"
      index :api_read
      get :read
    end

    # `GET /documents/:document/content` hands out the bytes.
    hide_fields [:data]
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The documents of requests, systems and people, the newest first, without a file's bytes: `GET /documents/:document/content` reads one."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [inserted_at: :desc, id: :desc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :upload do
      description "Keep an uploaded file on a request, a system or a person."
      primary? true
      accept [:intake_id, :system_id, :person_id, :message_id, :name, :media_type, :data]
      change set_attribute(:kind, :file)
      change {Alternera.Intakes.Changes.SetActorUser, attribute: :author_user_id}
      change Changes.DocumentAuthor
      change Changes.MeasureData
      change Changes.WithinDocumentLimits
      validate Validations.OneSubject
      validate {Alternera.Changes.InTenant, @in_tenant}
    end

    create :write do
      description "Write a page, in place, on a request, a system or a person."
      accept [:intake_id, :system_id, :person_id, :name, :body]
      change set_attribute(:kind, :page)
      change set_attribute(:media_type, "text/markdown")
      change {Alternera.Intakes.Changes.SetActorUser, attribute: :author_user_id}
      change Changes.DocumentAuthor
      change Changes.MarkPageDrafted
      validate Validations.OneSubject
      validate {Alternera.Changes.InTenant, @in_tenant}
    end

    create :generate do
      description "Add a document drawn from the record it is on (a request's brief)."
      accept [:intake_id, :system_id, :person_id, :name, :generated_from]
      change set_attribute(:kind, :generated)
      change set_attribute(:media_type, "text/markdown")
      change {Alternera.Intakes.Changes.SetActorUser, attribute: :author_user_id}
      change Changes.DocumentAuthor
      validate present(:generated_from)
      validate Validations.OneSubject
      validate {Alternera.Changes.InTenant, @in_tenant}
    end

    create :import do
      description "Recreate a document from an export, as it was."

      accept [
        :intake_id,
        :system_id,
        :person_id,
        :kind,
        :name,
        :media_type,
        :data,
        :body,
        :generated_from,
        :author_name,
        :drafted,
        :author_user_id,
        :message_id,
        :inserted_at
      ]

      change Changes.MeasureData
      change Changes.WithinDocumentLimits
      validate Validations.OneSubject
    end

    update :import_update do
      description "Bring a document the tenant already has up to the one in an export (the system actor only)."

      accept [
        :kind,
        :name,
        :media_type,
        :data,
        :body,
        :generated_from,
        :author_name,
        :drafted,
        :author_user_id,
        :message_id
      ]

      require_atomic? false
      change Changes.MeasureData
      change Changes.WithinDocumentLimits
    end

    update :edit_page do
      description "Change a page's name or text."
      require_atomic? false
      accept [:name, :body]
      validate attribute_equals(:kind, :page), message: "only a page is written in place"
      change Changes.MarkPageDrafted
    end

    destroy :delete do
      primary? true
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
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action([:upload, :write, :generate, :edit_page]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action([:import, :import_update]) do
      forbid_if always()
    end

    policy action(:delete) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}

      authorize_if expr(
                     author_user_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [
              {Alternera.Intakes.Intake, :intake_id},
              {Alternera.Landscape.ExternalSystem, :system_id},
              {Alternera.Landscape.Person, :person_id}
            ]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
      description "file (uploaded), page (written here) or generated (drawn from the record)."
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255, trim?: true, allow_empty?: false
      description "The file name, or the page's title."
    end

    attribute :media_type, :string do
      public? true
      constraints max_length: 255
      description "The file's media type."
    end

    attribute :data, :binary do
      public? true
      select_by_default? false
      description "An uploaded file's bytes."
    end

    attribute :size, :integer do
      public? true
      description "An uploaded file's size in bytes."
    end

    attribute :body, :string do
      public? true
      constraints max_length: 200_000, trim?: false, allow_empty?: true
      description "A page's Markdown."
    end

    attribute :generated_from, :string do
      public? true
      constraints max_length: 40
      description "What a generated document is drawn from: brief."
    end

    attribute :author_name, :string do
      public? true
      constraints max_length: 200
      description "Who added it, as shown."
    end

    attribute :drafted, :boolean do
      allow_nil? false
      public? true
      default false
      description "A page the assistant wrote that no person has changed since."
    end

    create_timestamp :inserted_at, writable?: true, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake, public?: true
    belongs_to :system, Alternera.Landscape.ExternalSystem, public?: true
    belongs_to :person, Alternera.Landscape.Person, public?: true
    belongs_to :message, Alternera.Conversations.Message, public?: true
    belongs_to :author_user, Alternera.Accounts.User, public?: true
  end

  @doc "The largest file kept, in bytes."
  def max_bytes, do: @max_bytes
end
