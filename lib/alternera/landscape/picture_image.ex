defmodule Alternera.Landscape.PictureImage do
  @moduledoc """
  The uploaded image of a system's or a person's picture
  (`Landscape.Avatar`): one per record, checked and cleaned by
  `Landscape.PictureFile` before it is stored. It belongs to exactly one
  of `external_system` and `person`, and the database deletes it with
  its record, so removing a person removes their photo.

  It is written only by `Landscape.Changes.SetPicture`, inside the
  record's own action (and its policy), never on its own; the record
  keeps the image's `digest` as `picture_digest`. The bytes stay out of
  the record and its versions, so a list of systems never reads them.
  `AlterneraWeb.PictureController` serves it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "picture_images"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :external_system, on_delete: :delete
      reference :person, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :store do
      primary? true
      accept [:content_type, :data, :digest, :external_system_id, :person_id]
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

    # Every member reads, as the records it belongs to.
    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Written only through the record's own action, which has its policy.
    policy action_type([:create, :destroy]) do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # The picture route reads by record id, then checks the reader itself.
    global? true
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :content_type, :string do
      allow_nil? false
      public? true
      constraints max_length: 40
      description "image/png, image/jpeg or image/svg+xml."
    end

    attribute :data, :binary do
      allow_nil? false
      public? true
      description "The image as stored: a square PNG or JPEG of at most 256 px, or a cleaned SVG."
    end

    attribute :digest, :string do
      allow_nil? false
      public? true
      constraints max_length: 64
      description "The first 16 hex digits of the SHA-256 of `data`."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :external_system, Alternera.Landscape.ExternalSystem do
      public? true
      allow_nil? true
    end

    belongs_to :person, Alternera.Landscape.Person do
      public? true
      allow_nil? true
    end
  end

  identities do
    identity :unique_system, [:external_system_id]
    identity :unique_person, [:person_id]
  end
end
