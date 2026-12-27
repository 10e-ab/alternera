defmodule Alternera.Pipelines.DraftToken do
  @moduledoc """
  A draft token: what a person sends in the `Alternera-Draft` header to
  run a call from outside the app through a request's drafts, or through the
  pipelines as saved (`Proxy.DraftCall` reads it at the doors).

    * `kind`: `:request`, one request's drafts (`intake_id`) laid over the
      saved pipelines; or `:saved`, the pipelines as saved, which only a
      tenant with release control has a use for.
    * `owner`: who made it. The token works while they are an enabled admin
      or developer of the tenant.
    * `token_hash`: the token's SHA-256. The token itself is in the
      `:make` action's metadata (`:plaintext_token`), shown once;
      `token_hint` keeps its first characters.
    * `expires_at`: 7 days after it was made unless `days` says otherwise,
      30 at most.
    * `ended_at`, `ended_reason`, `ended_by`: set once and never cleared.
      The owner or a tenant admin ends one, a new token of the same person
      for the same thing ends the one before it, and building or declining
      the request ends all of its (`Intakes.Changes.EndDraftTokens`), so
      a request opened again does not bring them back.

  A person has one token that is not ended per request, and one for Saved.

  The policies are the token's own, not the request's: only a tenant admin
  or a developer makes or sees one, signed in as themselves. An API key
  does neither, and so no assistant and no MCP tool: a token handed to one of
  them would end up in a conversation.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Checks.ViaApiKey
  alias Alternera.Pipelines.Changes

  @default_days 7
  @max_days 30

  postgres do
    table "pipeline_draft_tokens"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :owner, on_delete: :delete
      reference :ended_by, on_delete: :nilify
    end

    custom_indexes do
      # One that is not ended per person and thing it runs. `intake_id` is
      # null for Saved, so nulls count as equal.
      index [:tenant_id, :owner_id, :kind, :intake_id],
        name: "pipeline_draft_tokens_one_open_index",
        unique: true,
        nulls_distinct: false,
        where: "ended_at IS NULL",
        error_fields: [:intake_id],
        message: "you made another token for this at the same moment; try again"

      index [:intake_id]
    end
  end

  actions do
    defaults [:read]

    create :make do
      description "A new token of the acting person. It ends the one they had for the same request, or for Saved."
      primary? true
      accept [:kind, :intake_id, :name]

      argument :days, :integer do
        allow_nil? false
        default @default_days
        constraints min: 1, max: @max_days
        description "How many days the token works."
      end

      validate present(:intake_id), where: [attribute_equals(:kind, :request)]

      validate absent(:intake_id) do
        where [attribute_equals(:kind, :saved)]
        message "a token for what is saved belongs to no request"
      end

      change Changes.MakeDraftToken

      change {Alternera.Intakes.Changes.RequestOpen, cannot: "called"},
        where: [attribute_equals(:kind, :request)]
    end

    update :end_now do
      description "Stops the token at once; it stays in the list."
      accept []
      require_atomic? false
      change Changes.EndDraftToken
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if ViaApiKey
      authorize_if always()
    end

    policy action_type(:read) do
      forbid_if ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    policy action_type(:create) do
      forbid_if ViaApiKey
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    # The owner, while they are an admin or a developer, or a tenant admin.
    policy action(:end_now) do
      forbid_if ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         (role == :tenant_admin or
                            (role == :developer and parent(owner_id) == ^actor(:id)))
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

    attribute :kind, :atom do
      allow_nil? false
      default :request
      public? true
      constraints one_of: [:request, :saved]

      description "What a call with the token runs: a request's drafts, or the pipelines as saved."
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "What the token is for, shown in the list and in the monitor."
    end

    attribute :token_hash, :string do
      allow_nil? false
      sensitive? true
      description "Lower-case hex SHA-256 of the token."
    end

    attribute :token_hint, :string do
      allow_nil? false
      public? true
      description "The token's first characters, to tell tokens apart in a list."
    end

    attribute :expires_at, :utc_datetime_usec, allow_nil?: false, public?: true

    attribute :ended_at, :utc_datetime_usec do
      public? true
      description "When the token was ended; none while it works or has only expired."
    end

    attribute :ended_reason, :atom do
      public? true
      constraints one_of: [:by_person, :replaced, :request_closed]
    end

    attribute :first_used_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      public? true
      attribute_writable? true
      domain Alternera.Intakes
    end

    belongs_to :owner, Alternera.Accounts.User do
      allow_nil? false
      domain Alternera.Accounts
      public? true
    end

    belongs_to :ended_by, Alternera.Accounts.User do
      domain Alternera.Accounts
      public? true
    end
  end

  identities do
    # Global: a door looks a token up by its hash alone and then compares
    # the tenant.
    identity :unique_token_hash, [:token_hash], all_tenants?: true
  end

  @doc "How many days a token works when nothing else is chosen."
  @spec default_days() :: pos_integer()
  def default_days, do: @default_days

  @doc "The most days a token may work."
  @spec max_days() :: pos_integer()
  def max_days, do: @max_days
end
