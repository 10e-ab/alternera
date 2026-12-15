defmodule Alternera.Proxy.ClientUse.Refusal do
  @moduledoc """
  How many requests of a client were refused on one day (UTC) at one
  bucket, for one reason, summed over every node, with the newest one as
  an example: when, and from which address.

  The reasons: `rate_limited` and `quota_exceeded` (its usage plan,
  `Proxy.ClientLimits`), `key_ended` (a key turned off or past its end) and
  `site_not_allowed` (a key of a client that may not sign in at the site),
  both from `Proxy.ApiKeySignIn`.

  Written only by `Proxy.ClientUse.Flusher`; rows older than
  `refusals_retention_days` (90) are deleted. Not exported.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @reasons ~w(rate_limited quota_exceeded key_ended site_not_allowed)

  @doc "Every reason a refusal is counted under."
  def reasons, do: @reasons

  postgres do
    table "client_refusals"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :client, on_delete: :delete
    end

    custom_indexes do
      index [:day], all_tenants?: true
      index [:tenant_id, :client_id, :day], all_tenants?: true
    end
  end

  actions do
    defaults [:read, :destroy]
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    attribute :bucket, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :reason, :string do
      primary_key? true
      allow_nil? false
      public? true
      constraints match: ~r/\A(rate_limited|quota_exceeded|key_ended|site_not_allowed)\z/
    end

    attribute :day, :date do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :refused, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :example_at, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :example_address, :string do
      allow_nil? true
      public? true
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      primary_key? true
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :client, Alternera.Accounts.Client do
      primary_key? true
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end
end
