defmodule Alternera.Landscape.ExternalSystem do
  @moduledoc """
  An external system the tenant's integrations connect (spec 070): an ERP, a
  SaaS, a partner API, a database. Called a "system" on screen and over
  MCP; `ExternalSystem` in the code because `System*` is taken.

  A system is defined by its endpoints (`Landscape.SystemEndpoint`). What
  configuration and traffic belong to it is derived from them
  (`Landscape.Links`, `Landscape.Traffic`); nothing else stores a link to
  a system. Another core record that wants to name one references it by
  `id` (a `belongs_to :external_system`); `key` is the name an export, an
  import and a person use for it.

  Tenant admins write; every member of the tenant reads, as for
  pipelines. Free: no licence gates it. Every change is kept as a version
  (`ExternalSystem.Version`, with who made it). Deleting a system deletes
  its endpoints through their own destroy action, so each of those is
  versioned too, and changes nothing else.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource],
    notifiers: [Alternera.Landscape.ChangedNotifier]

  alias Alternera.Landscape.Avatar

  @kinds [:saas, :erp, :database, :partner_api, :internal_service, :other]
  @lifecycles [:planned, :active, :retiring, :retired]
  @criticalities [:low, :medium, :high, :critical]
  @prose [:what_it_is, :used_for, :good_to_know]
  @fields [
            :key,
            :name,
            :kind,
            :description,
            :lifecycle,
            :criticality,
            :run_by,
            :requires_yes,
            :callers
          ] ++
            @prose ++ [:picture_kind, :picture_letters, :picture_icon, :picture_colour]

  @doc "The kinds of system, in the order a picker offers them."
  def kinds, do: @kinds

  @doc "The lifecycle states, in order."
  def lifecycles, do: @lifecycles

  @doc "The criticalities, lowest first."
  def criticalities, do: @criticalities

  @doc "The prose sections of a system's Overview, in the order the page shows them."
  def prose_fields, do: @prose

  @doc "The attributes a create or an update takes."
  def fields, do: @fields

  postgres do
    table "external_systems"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  json_api do
    type "system"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/systems"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at, :changed_at])
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's systems."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept @fields

      argument :endpoints, {:array, :map} do
        allow_nil? true
        default []

        description "Endpoints to create with the system, each `%{host_pattern: …, environment_id: …}`."
      end

      argument :picture_image, :map do
        allow_nil? true
        description "An uploaded image for the picture, `%{\"data\" => bytes}`: PNG, JPEG or SVG."
      end

      # In the same transaction, through the endpoint's own create action,
      # so each one is checked (tier, ties) and versioned.
      change manage_relationship(:endpoints, type: :create)
      change {Alternera.Landscape.Changes.SetPicture, owner: :system}
    end

    update :update do
      primary? true
      accept @fields
      require_atomic? false

      argument :picture_image, :map do
        allow_nil? true
        description "An uploaded image for the picture, `%{\"data\" => bytes}`: PNG, JPEG or SVG."
      end

      change {Alternera.Landscape.Changes.SetPicture, owner: :system}
    end

    update :set_picture do
      description "The system's picture: initials, an icon or an uploaded image, on a colour."
      accept [:picture_kind, :picture_letters, :picture_icon, :picture_colour]
      require_atomic? false

      argument :picture_image, :map do
        allow_nil? true
        description "An uploaded image, `%{\"data\" => bytes}`: PNG, JPEG or SVG up to 256 KB."
      end

      change {Alternera.Landscape.Changes.SetPicture, owner: :system}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change {Alternera.Landscape.Changes.DestroyRoles, key: :external_system_id}
      change {Alternera.Landscape.Changes.DestroyEndpoints, []}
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

    # Every member reads, whatever the role, as for pipelines.
    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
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
  end

  validations do
    validate string_length(:name, min: 1, max: 120)

    validate {Alternera.Landscape.Validations.Callers, []}

    validate match(:picture_letters, ~r/\A[\p{L}\p{N}]{1,3}\z/u) do
      where present(:picture_letters)
      message "is one to three letters or digits"
    end

    validate match(:key, ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/) do
      message "is 1 to 64 lower-case letters, digits, - or _, starting with a letter or digit"
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 64

      description "The system's short name, unique in the tenant (erp, billing-api): what an " <>
                    "export, an import and a person name it by."
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 120
      description "What the system is called on screen."
    end

    attribute :kind, :atom do
      allow_nil? false
      default :other
      public? true
      constraints one_of: @kinds
      description "saas, erp, database, partner_api, internal_service or other."
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
    end

    attribute :lifecycle, :atom do
      allow_nil? false
      default :active
      public? true
      constraints one_of: @lifecycles
      description "planned, active, retiring or retired."
    end

    attribute :criticality, :atom do
      allow_nil? false
      default :medium
      public? true
      constraints one_of: @criticalities
      description "low, medium, high or critical."
    end

    attribute :what_it_is, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: what the system is, who runs it and how it is reached."
    end

    attribute :used_for, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: what the tenant's integrations use it for through Alternera."
    end

    attribute :good_to_know, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: maintenance windows, quirks, anything a builder should know."
    end

    attribute :run_by, :string do
      allow_nil? true
      public? true
      constraints max_length: 200
      description "Who runs the system (the supplier, an internal team)."
    end

    attribute :requires_yes, :boolean do
      allow_nil? false
      default false
      public? true

      description "When true, nothing is built against the system without its owner's yes: " <>
                    "a request that names it cannot be approved without one."
    end

    attribute :callers, {:array, :string} do
      allow_nil? false
      default []
      public? true

      description "The clients and reverse sites that are this system calling Alternera: " <>
                    "`client:<client id>` or `site:<reverse site id>`. Their calls count " <>
                    "as the system's calls to Alternera."
    end

    attribute :picture_kind, :atom do
      allow_nil? true
      public? true
      constraints one_of: Avatar.system_kinds()
      description "What the system's picture is: initials, icon or image. Unset, its initials."
    end

    attribute :picture_letters, :string do
      allow_nil? true
      public? true
      constraints max_length: 3
      description "Up to three letters for the picture; unset, the first letters of the name."
    end

    attribute :picture_icon, :atom do
      allow_nil? true
      public? true
      constraints one_of: Avatar.icons()
      description "The generic icon the picture shows when `picture_kind` is icon."
    end

    attribute :picture_colour, :atom do
      allow_nil? true
      public? true
      constraints one_of: Avatar.colours()
      description "The colour behind the initials or icon; unset, one that follows from the name."
    end

    attribute :picture_digest, :string do
      allow_nil? true
      public? true
      writable? false
      constraints max_length: 64

      description "The version of the uploaded image (`Landscape.PictureImage`); nil when there is none."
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

      description "When the record or a part of it last changed: an endpoint, a person's part in it, a message, a document or a task."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_one :picture_image, Alternera.Landscape.PictureImage do
      public? false
      destination_attribute :external_system_id
    end

    has_many :endpoints, Alternera.Landscape.SystemEndpoint do
      public? true
      sort inserted_at: :asc
    end

    has_many :roles, Alternera.Landscape.SystemRole do
      public? true
      sort inserted_at: :asc
    end
  end

  identities do
    identity :unique_key, [:tenant_id, :key] do
      message "another system of the tenant has this key"
    end
  end
end
