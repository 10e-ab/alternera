defmodule Alternera.Pipelines.PluginSwitch do
  @moduledoc """
  A plugin turned off, for the whole installation (`tenant_id` nil) or for
  one tenant. A plugin that is built in is on until a row says otherwise, so
  most installations have no rows; turning a plugin back on deletes its
  row. The effective state is "on for the installation, and on for the
  tenant": a tenant's row cannot turn on what the installation's turned
  off.

  `Alternera.Pipelines.PluginSwitches` reads the rows into a snapshot and is the only
  writer (`turn_off/3`, `turn_on/2`): it checks the pin from the
  installation settings file, writes as the system actor, and has every
  node reload. The page that calls it checks the user's role first (a super
  admin at installation scope, a tenant admin at tenant scope).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "plugin_switches"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :turn_off do
      primary? true
      accept [:plugin_id, :tenant_id, :turned_off_by]
      upsert? true
      upsert_identity :unique_plugin_scope
      upsert_fields [:turned_off_by, :updated_at]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :plugin_id, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 200
    end

    # nil: the whole installation.
    attribute :tenant_id, :uuid do
      allow_nil? true
      public? true
    end

    # The email of the user who turned it off.
    attribute :turned_off_by, :string do
      allow_nil? true
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? true
      attribute_writable? false
      define_attribute? false
    end
  end

  identities do
    identity :unique_plugin_scope, [:plugin_id, :tenant_id], nils_distinct?: false
  end
end
