defmodule AlterneraProxy.Assistant.PluginNote do
  @moduledoc """
  What a tenant tells the assistant about one plugin, beside the plugin's
  guide topic: one row per plugin per tenant, read and written through
  `AlterneraProxy.Assistant.PluginNotes`.

    * `plugin_id` — the plugin's id, as its step names it. A row for a
      plugin not installed here is kept, and the Context page lists it as
      such; it is served once the plugin is installed.
    * `text` — the note. `get_pipeline_guide` serves it under "In this
      tenant" after the plugin's topic as the tenant reads it, shipped or
      edited (`PluginNotes.block/1`), so it never goes stale. It counts
      against the topic's `guide_topic` budget with the text it follows:
      the caller passes the room that text leaves as the `room` argument
      (`Mcp.PipelineGuide.note_room/2`, which `Assistant` may not call),
      and without one the note is held to the whole budget.
    * `updated_by` — the user who last saved it; a deleted user leaves nil.

  Tenant admins write the rows; every member reads them; the assistant's
  conversation key may read and never write (`Validations.NotByAssistant`
  with `fields: :all`): what the model is told is the tenant's to decide.
  A write drops the tenant's cached context (`ContextOverrides.refresh/1`,
  which holds these rows beside the overrides) after its transaction.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.PluginNotes

  postgres do
    table "assistant_plugin_notes"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :updated_by, on_delete: :nilify
    end
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :put
    define :remove, action: :destroy
    define :list, action: :read
  end

  actions do
    defaults [:read]

    create :put do
      description "Writes a tenant's note for a plugin, over the stored one if any."
      upsert? true
      upsert_identity :unique_plugin
      upsert_fields [:text, :updated_by_id, :updated_at]

      accept [:tenant_id, :plugin_id, :text]

      argument :room, :integer do
        allow_nil? true
        description "The bytes the plugin's topic leaves for its note; the whole budget without."
      end

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      validate &__MODULE__.validate_size/2
      change &__MODULE__.set_updated_by/2
      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      change after_transaction(&__MODULE__.refresh_cache/3)
    end
  end

  @doc false
  def validate_size(changeset, _context) do
    text = Ash.Changeset.get_attribute(changeset, :text)
    room = Ash.Changeset.get_argument(changeset, :room) || PluginNotes.max_bytes()
    bytes = if is_binary(text), do: byte_size(text), else: 0

    if bytes > room do
      {:error,
       field: :text,
       message:
         "is #{bytes} bytes; the plugin's topic leaves #{max(room, 0)} bytes of its budget " <>
           "for the note (#{bytes - max(room, 0)} over)"}
    else
      :ok
    end
  end

  # The user who saved it; another actor (the system, an API key) leaves
  # nil, as a deleted user does.
  @doc false
  def set_updated_by(changeset, context) do
    case context.actor do
      %AlterneraProxy.Accounts.User{id: id} ->
        Ash.Changeset.force_change_attribute(changeset, :updated_by_id, id)

      _other ->
        Ash.Changeset.force_change_attribute(changeset, :updated_by_id, nil)
    end
  end

  @doc false
  def refresh_cache(_changeset, {:ok, record}, _context) do
    ContextOverrides.refresh(record.tenant_id)
    {:ok, record}
  end

  def refresh_cache(_changeset, {:error, error}, _context), do: {:error, error}

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false
                     )
                   )
    end

    # What the model is told is the tenant's to decide: a tenant admin's,
    # and a key acting for one needs that role too.
    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type(:destroy) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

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
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :plugin_id, :string do
      allow_nil? false
      public? true
      constraints match: ~r/\A[a-z0-9_\-]{1,80}\z/
      description "The plugin's id, as its steps name it."
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false
      description "The tenant's note, served under \"In this tenant\" after the plugin's topic."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :updated_by, AlterneraProxy.Accounts.User do
      allow_nil? true
      public? true
    end
  end

  identities do
    identity :unique_plugin, [:tenant_id, :plugin_id]
  end
end
