defmodule ReactiveProxy.Accounts.InstallationSettings do
  @moduledoc """
  Singleton row holding per-installation settings — currently just the
  licence key.

  There is exactly one row, `id: "installation"`. It exists so a single
  ReactiveProxy install (which may run several tenants) has one place to
  store the licence key entered through the UI, rather than something
  tenant-scoped or environment-configured. The `license_key` column holds
  the opaque, signed licence key string as issued (format `"RPL1-…"`);
  verifying and decoding it is `ReactiveProxy.Licensing.License`'s job, not
  this resource's — this table only persists the raw value.

  This is a GLOBAL infrastructure table, like
  `ReactiveProxy.Monitoring.InstanceRegistry` — it is not scoped to a
  tenant and has no `multitenancy` block. Callers should go through
  `ReactiveProxy.Licensing.Store` rather than calling this resource
  directly.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "installation_settings"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :read
    define :set_license_key, args: [:license_key]
    define :clear_license_key
  end

  actions do
    defaults [:read]

    create :set_license_key do
      primary? true
      upsert? true
      upsert_identity :primary_key
      upsert_fields [:license_key]

      accept [:license_key]

      change set_attribute(:id, "installation")
    end

    create :clear_license_key do
      upsert? true
      upsert_identity :primary_key
      upsert_fields [:license_key]

      change set_attribute(:id, "installation")
      change set_attribute(:license_key, nil)
    end
  end

  policies do
    # Allow system operations (the ReactiveProxy.Licensing.Store facade).
    # The web layer authorizes the operator UI action and then writes
    # through the facade with the system actor.
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Not user-facing: forbid everything else
    policy always() do
      forbid_if always()
    end
  end

  attributes do
    attribute :id, :string do
      allow_nil? false
      default "installation"
      primary_key? true
      writable? true
      public? true
      description "Always the literal string \"installation\" — this table has exactly one row."
    end

    attribute :license_key, :string do
      allow_nil? true
      sensitive? true
      public? true
      description "Opaque, signed licence key string (format \"RPL1-…\"), or nil when unset."
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :primary_key, [:id]
  end
end
