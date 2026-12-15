defmodule Alternera.Accounts.GuestLogin do
  @moduledoc """
  A guest's login in a tenant (plan 072 phase 9): a person in People whom
  an admin invited, who signs in and sees only what their parts give them.

  A guest has no membership in the tenant. Every page and every resource
  policy that asks for a membership therefore refuses them, and the guest's
  own pages read what the person's parts allow. The role is set by the
  invitation and never by hand: what a guest sees always follows from the
  person's parts.

  The record holds the invitation: the jti of its token and the text the
  guest was sent. The token itself is AshAuthentication's (the
  `:invitation` strategy on `User`): made, stored, expired and revoked in
  `Accounts.Token`; the jti is no secret, it says which token is the
  current one. It holds how the guest signs in
  (`:link`, a link by mail each time, or `:password`, one they choose), and
  what happened with the login (`events`: invited, opened, signed in, signed
  out everywhere), newest first and at most `@events_kept`.

  It is written only through `Alternera.Accounts.GuestLogins`, which checks
  the admin and the licence first; a tenant admin may read the logins of
  their tenant, and a user their own.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @sign_in_ways [:link, :password, :own]
  @events_kept 50

  @doc "How a guest can sign in."
  def sign_in_ways, do: @sign_in_ways

  @doc "How many events a login keeps."
  def events_kept, do: @events_kept

  postgres do
    table "guest_logins"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :user, on_delete: :delete
      reference :invited_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read, :destroy]

    create :invite do
      primary? true

      accept [
        :tenant_id,
        :user_id,
        :person_id,
        :sign_in_with,
        :invitation_text,
        :invitation_jti,
        :invitation_expires_at,
        :invited_at,
        :invited_by_id,
        :events
      ]
    end

    update :update do
      primary? true

      accept [
        :sign_in_with,
        :invitation_text,
        :invitation_jti,
        :invitation_expires_at,
        :invited_at,
        :invited_by_id,
        :opened_at,
        :last_seen_at,
        :last_link_at,
        :tour_done_at,
        :events
      ]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Written through `Accounts.GuestLogins` only, as the system.
    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  # Scoped to a tenant like every resource with a tenant_id; global, as
  # a guest's logins are read across tenants when they sign in
  # (`GuestLogins.of_user/1`).
  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :person_id, :uuid do
      allow_nil? false
      public? true
      description "The person in People this login is for."
    end

    attribute :sign_in_with, :atom do
      allow_nil? false
      default :link
      public? true
      constraints one_of: @sign_in_ways

      description "link: a link by mail each time; password: one the guest chose; own: the login the person already had."
    end

    attribute :invitation_text, :string do
      public? true
      description "What the invitation said, above the link."
    end

    attribute :invitation_jti, :string do
      description "The jti of the invitation's token in Accounts.Token; nil once it is used to sign in."
    end

    attribute :invitation_expires_at, :utc_datetime_usec do
      public? true

      description "When the token runs out, as its exp claim says; shown to the admin, never checked here."
    end

    attribute :invited_at, :utc_datetime_usec do
      public? true
    end

    attribute :opened_at, :utc_datetime_usec do
      public? true
      description "When the guest opened the invitation and came in the first time."
    end

    attribute :last_seen_at, :utc_datetime_usec do
      public? true
    end

    attribute :last_link_at, :utc_datetime_usec do
      public? true
      description "When a link by mail was last sent, so a burst of requests sends one."
    end

    attribute :tour_done_at, :utc_datetime_usec do
      public? true
      description "When the guest closed the \"This is your view\" card on their Home."
    end

    attribute :events, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s|What happened with the login, newest first: %{"at" => iso8601, "what" => text}.|
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :user, Alternera.Accounts.User do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :invited_by, Alternera.Accounts.User do
      allow_nil? true
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :one_per_person, [:tenant_id, :person_id] do
      message "this person already has a login"
    end

    identity :one_per_user, [:tenant_id, :user_id] do
      message "this address already logs in here"
    end
  end
end
