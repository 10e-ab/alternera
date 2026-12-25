defmodule Alternera.Landscape.Person do
  @moduledoc """
  A person or a team the tenant's integrations concern (plan 072 phase 2):
  someone who asks for integrations, decides about a system, looks after
  one, is told about one, or is an outside contact at a supplier. Most of
  them never log in; `user_id` links the ones who do to their account.

  What a person is to each system is a `Landscape.SystemRole`; the part
  decides who is asked for a yes, who is told, and what a login would
  show. There is no separate permission screen.

  The page is the record: the name and the one line under it (`title`,
  `description`) and three prose sections are written on the page. The
  name is unique in the tenant, since an export and an import match a
  person by it.

  Tenant admins write; every member of the tenant reads, as for systems.
  Free: no licence gates the record. Every change is kept as a version
  (`Person.Version`, with who made it).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  alias Alternera.Landscape.Avatar

  @kinds [:person, :team]
  @prose [:what_they_decide, :how_to_work_with, :good_to_know]
  @fields [
            :name,
            :kind,
            :title,
            :description,
            :outside,
            :organisation,
            :email,
            :phone,
            :hours,
            :team_size,
            :shared_mailbox,
            :away_from,
            :away_until,
            :stands_in_id,
            :user_id,
            :picture_kind,
            :picture_colour
          ] ++ @prose

  # What the person is sent by mail, and when (screen "What I am sent by
  # mail"): each kind of mail at once, in the morning summary, or not by
  # mail; the reminder is on or off and follows `mail_waiting`.
  @mail_whens [:at_once, :summary, :off]
  @mail_fields [
    :mail_waiting,
    :mail_reminder,
    :mail_conversation,
    :mail_alert_decided,
    :mail_alert_told,
    :mail_alert_over,
    :mail_request_done
  ]

  @doc "person or team."
  def kinds, do: @kinds

  @doc "The prose sections of a person's About tab, in the order the page shows them."
  def prose_fields, do: @prose

  @doc "The attributes a create or an update takes."
  def fields, do: @fields ++ @mail_fields

  @doc "The attributes that say what the person is sent by mail."
  def mail_fields, do: @mail_fields

  @doc "When a kind of mail goes: at once, in the morning summary, or not by mail."
  def mail_whens, do: @mail_whens

  postgres do
    table "people"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :stands_in, on_delete: :nilify
      reference :user, on_delete: :nilify
    end
  end

  json_api do
    type "person"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/people"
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

    belongs_to_actor(:actor, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at, :changed_at])
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's people."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept @fields ++ @mail_fields

      argument :picture_image, :map do
        allow_nil? true

        description "An uploaded photo, `%{\"data\" => bytes}`: a square PNG or JPEG of at most 256 px."
      end

      change {Alternera.Landscape.Changes.SetPicture, owner: :person}
    end

    update :update do
      primary? true
      accept @fields ++ @mail_fields
      require_atomic? false

      argument :picture_image, :map do
        allow_nil? true

        description "An uploaded photo, `%{\"data\" => bytes}`: a square PNG or JPEG of at most 256 px."
      end

      change {Alternera.Landscape.Changes.SetPicture, owner: :person}
    end

    update :set_picture do
      description "The person's picture, initials on a colour or a photo: by a tenant admin, or by the person themselves when they have a login (a guest's included)."
      accept [:picture_kind, :picture_colour]
      require_atomic? false

      argument :picture_image, :map do
        allow_nil? true

        description "An uploaded photo, `%{\"data\" => bytes}`: a square PNG or JPEG of at most 256 px."
      end

      change {Alternera.Landscape.Changes.SetPicture, owner: :person}
    end

    update :set_mail do
      description "What the person is sent by mail: by a tenant admin, or by the person themselves when they have a login."
      accept @mail_fields
      require_atomic? false
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change {Alternera.Landscape.Changes.DestroyRoles, []}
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
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    # The person sets their own mail and picture through their login (a
    # guest's too); an admin may too.
    policy action([:set_mail, :set_picture]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if expr(not is_nil(user_id) and user_id == ^actor(:id))

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    policy action([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  validations do
    validate string_length(:name, min: 1, max: 120)

    validate match(:email, ~r/\A[^@\s]+@[^@\s]+\z/) do
      where present(:email)
      message "is not a mail address"
    end

    validate compare(:away_until, greater_than_or_equal_to: :away_from) do
      where [present(:away_from), present(:away_until)]
      message "ends before it starts"
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 120
      description "The person's or team's name, unique in the tenant."
    end

    attribute :kind, :atom do
      allow_nil? false
      default :person
      public? true
      constraints one_of: @kinds
      description "person or team (a group with a shared mailbox, say)."
    end

    attribute :title, :string do
      allow_nil? true
      public? true
      constraints max_length: 200
      description "What the person does, in a few words (Head of finance systems)."
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
      description "One sentence: who the person is to the tenant's integrations."
    end

    attribute :outside, :boolean do
      allow_nil? false
      default false
      public? true
      description "True for someone outside the company: a supplier's or a partner's contact."
    end

    attribute :organisation, :string do
      allow_nil? true
      public? true
      constraints max_length: 200
      description "Where the person works: a department (Finance) or, outside, the company."
    end

    attribute :email, :string do
      allow_nil? true
      public? true
      constraints max_length: 320
    end

    attribute :phone, :string do
      allow_nil? true
      public? true
      constraints max_length: 60
    end

    attribute :hours, :string do
      allow_nil? true
      public? true
      constraints max_length: 200
      description "When the person can be reached (Weekdays 08 to 17 Stockholm time)."
    end

    attribute :team_size, :integer do
      allow_nil? true
      public? true
      constraints min: 1
      description "For a team: how many people are in it."
    end

    attribute :shared_mailbox, :boolean do
      allow_nil? false
      default false
      public? true
      description "True when the mail address is a shared mailbox rather than one person's."
    end

    attribute :away_from, :date, public?: true, allow_nil?: true
    attribute :away_until, :date, public?: true, allow_nil?: true

    attribute :what_they_decide, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: what the person decides, and what needs their yes."
    end

    attribute :how_to_work_with, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: how to reach the person and work with them."
    end

    attribute :good_to_know, :string do
      allow_nil? true
      public? true
      constraints max_length: 20_000, trim?: false, allow_empty?: true
      description "Prose: anything else worth knowing (absences, stand-ins)."
    end

    attribute :mail_waiting, :atom do
      allow_nil? false
      default :at_once
      public? true
      constraints one_of: @mail_whens
      description "When the person is mailed that something waits for their yes or their answer."
    end

    attribute :mail_reminder, :boolean do
      allow_nil? false
      default true
      public? true

      description "Remind the person of what has waited three days for them, at most once every three days, when `mail_waiting` sends mail."
    end

    attribute :mail_conversation, :atom do
      allow_nil? false
      default :summary
      public? true
      constraints one_of: @mail_whens

      description "When the person is mailed that someone wrote in a conversation they are in, and the copy of what was written in their name."
    end

    attribute :mail_alert_decided, :atom do
      allow_nil? false
      default :at_once
      public? true
      constraints one_of: @mail_whens

      description "When the person is mailed that an alert opened on a system they decide about or look after."
    end

    attribute :mail_alert_told, :atom do
      allow_nil? false
      default :summary
      public? true
      constraints one_of: @mail_whens

      description "When the person is mailed that an alert opened on a system they are told about."
    end

    attribute :mail_alert_over, :atom do
      allow_nil? false
      default :summary
      public? true
      constraints one_of: @mail_whens
      description "When the person is mailed that an alert they were told about is over."
    end

    attribute :mail_request_done, :atom do
      allow_nil? false
      default :at_once
      public? true
      constraints one_of: @mail_whens

      description "When the person is mailed that a request about one of their systems, or one they asked for, is done."
    end

    attribute :picture_kind, :atom do
      allow_nil? true
      public? true
      constraints one_of: Avatar.person_kinds()
      description "What the person's picture is: initials or image (a photo). Unset, initials."
    end

    attribute :picture_colour, :atom do
      allow_nil? true
      public? true
      constraints one_of: Avatar.colours()
      description "The colour behind the initials; unset, one that follows from the name."
    end

    attribute :picture_digest, :string do
      allow_nil? true
      public? true
      writable? false
      constraints max_length: 64

      description "The version of the uploaded photo (`Landscape.PictureImage`); nil when there is none."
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

      description "When the record or a part of it last changed: a part in a system or a client, a message or a document."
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
      destination_attribute :person_id
    end

    belongs_to :stands_in, __MODULE__ do
      public? true
      allow_nil? true
      description "Who decides in the person's place while they are away."
    end

    belongs_to :user, Alternera.Accounts.User do
      domain Alternera.Accounts
      public? true
      allow_nil? true
      description "The person's login, when they have one."
    end

    has_many :roles, Alternera.Landscape.SystemRole do
      public? true
      sort inserted_at: :asc
    end

    has_many :client_parts, Alternera.Landscape.ClientPart do
      public? true
      sort inserted_at: :asc
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name] do
      message "another person of the tenant has this name"
    end
  end
end
