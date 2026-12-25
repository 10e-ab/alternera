defmodule Alternera.Alerts.AlertEvent do
  @moduledoc """
  One line of an alert's timeline (plan 072 phase 6): `kind` (`:raised`,
  `:again`, `:told`, `:taken`, `:quiet`, `:note`, `:task`, `:over`,
  `:reopened`), what happened in a sentence (`text`), an optional detail
  line, and when.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @members [:tenant_admin, :developer, :log_viewer]

  postgres do
    table "alert_events"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :alert, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id, :alert_id]
    end
  end

  json_api do
    type "alert_event"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/alert-events"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The timeline of the alerts, the oldest first."
      prepare build(sort: [at: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :add do
      primary? true
      accept [:alert_id, :kind, :text, :detail, :at]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action(:add) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end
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
      constraints one_of: [:raised, :again, :told, :taken, :quiet, :note, :task, :over, :reopened]
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints max_length: 2000
    end

    attribute :detail, :string do
      public? true
      constraints max_length: 2000
    end

    attribute :at, :utc_datetime_usec do
      allow_nil? false
      public? true
      default &DateTime.utc_now/0
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :alert, Alternera.Alerts.Alert do
      allow_nil? false
      public? true
    end
  end
end
