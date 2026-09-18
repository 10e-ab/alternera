defmodule ReactiveProxy.Observatory.Target do
  @moduledoc """
  A named test destination for the Observatory (027): the proxy/Phoenix hosts
  a system or load test run is executed against, plus the tenant IDs and
  API keys used to authenticate to that target instance.

  Exactly one seeded target is `is_local` (this instance) and cannot be
  destroyed. Other targets are ordinary rows, refused for destroy only while
  referenced by a `Observatory.Schedule` (see `restrict_if_referenced/2`) —
  `Observatory.TestRun` references are nilified on delete instead, so run
  history survives (the hosts actually used are snapshotted into
  `TestRun.config["target_snapshot"]`).

  ## Secret Handling

  `system_api_key` and `load_api_key` are write-only virtual arguments on
  create/update, encrypted with `ReactiveProxy.Vault.encrypt!/1` into the
  `encrypted_system_api_key` / `encrypted_load_api_key` binary columns.
  Omitting the argument on update leaves the existing ciphertext untouched
  (never clobbers). Use `get_decrypted_system_api_key/1` and
  `get_decrypted_load_api_key/1` to retrieve plaintext — executor use only,
  never for API responses.
  """

  require Ash.Query
  require Logger

  use Ash.Resource,
    domain: ReactiveProxy.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Observatory.Schedule

  postgres do
    table "observatory_targets"
    repo ReactiveProxy.Repo

    custom_indexes do
      # Structural "exactly one local target" invariant (review finding on
      # PR #70) — previously held only because LocalTargetSeeder was the sole
      # caller passing is_local
      index [:is_local],
        unique: true,
        where: "is_local = true",
        name: "observatory_targets_single_local_index"
    end
  end

  code_interface do
    define :create
    define :read
    define :update
    define :destroy
    define :active
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :name,
        :is_local,
        :proxy_host,
        :proxy_port,
        :phoenix_scheme,
        :phoenix_host,
        :phoenix_port,
        :system_tenant_id,
        :system_tenant_2_id,
        :load_tenant_id,
        :telemetry_node,
        :enabled,
        :test_auth_mode
      ]

      argument :system_api_key, :string do
        allow_nil? true
        sensitive? true
      end

      argument :system_api_key_2, :string do
        allow_nil? true
        sensitive? true
      end

      argument :load_api_key, :string do
        allow_nil? true
        sensitive? true
      end

      change &encrypt_secrets/2
    end

    update :update do
      primary? true
      require_atomic? false

      # :is_local deliberately NOT accepted — it is set once by
      # LocalTargetSeeder at create; letting update flip it would defeat the
      # local-target destroy protection (review finding on PR #70)
      accept [
        :name,
        :proxy_host,
        :proxy_port,
        :phoenix_scheme,
        :phoenix_host,
        :phoenix_port,
        :system_tenant_id,
        :system_tenant_2_id,
        :load_tenant_id,
        :telemetry_node,
        :enabled,
        :test_auth_mode
      ]

      argument :system_api_key, :string do
        allow_nil? true
        sensitive? true
      end

      argument :system_api_key_2, :string do
        allow_nil? true
        sensitive? true
      end

      argument :load_api_key, :string do
        allow_nil? true
        sensitive? true
      end

      change &encrypt_secrets/2
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      validate &refuse_local_destroy/2
      validate &refuse_destroy_if_scheduled/2
    end

    read :active do
      filter expr(enabled == true)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Defense-in-depth (review finding on PR #70): targets are operator-level
    # data (remote hosts, tenant refs, stored credentials). All current call
    # sites read via the system actor; a super-admin dashboard user is the
    # only real-person actor ever allowed directly. Everything else is denied
    # even if a future call site forgets to gate.
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:is_super_admin, true)
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      description ~s(Display name, e.g. "local", "staging-eu")
    end

    attribute :is_local, :boolean do
      allow_nil? false
      default false
      description "True for the (exactly one) seeded target representing this instance"
    end

    attribute :proxy_host, :string do
      allow_nil? false
    end

    attribute :proxy_port, :integer do
      allow_nil? false
      default 8888
      constraints min: 1, max: 65_535
    end

    attribute :phoenix_scheme, :atom do
      allow_nil? false
      default :http
      constraints one_of: [:http, :https]
    end

    attribute :phoenix_host, :string do
      allow_nil? false
    end

    attribute :phoenix_port, :integer do
      allow_nil? false
      default 4000
      constraints min: 1, max: 65_535
    end

    attribute :system_tenant_id, :uuid do
      description "Tenant on the target instance used by system tests (not a local FK — the tenant may live in a remote DB)"
    end

    attribute :system_tenant_2_id, :uuid do
      description "Second tenant on the target instance, used by the system suite's multi-tenant isolation tests (connection pooling, redaction, certificate errors). Optional — absent means those tests cannot configure a second tenant. Each tenant needs its OWN key: an API key carries a single tenant_id, so a key scoped to the first tenant is correctly refused when it targets this one."
    end

    attribute :load_tenant_id, :uuid do
      description "Tenant on the target instance used by load tests (not a local FK — the tenant may live in a remote DB)"
    end

    attribute :encrypted_system_api_key, :binary do
      public? false
      description "Vault-encrypted API key used for system tests"
    end

    attribute :encrypted_system_api_key_2, :binary do
      public? false

      description "Vault-encrypted API key for `system_tenant_2_id`. Scoped to that tenant, NOT a privileged key — cross-tenant reach would need super_admin, which a test harness has no business holding."
    end

    attribute :encrypted_load_api_key, :binary do
      public? false
      description "Vault-encrypted API key used for load tests"
    end

    attribute :telemetry_node, :string do
      description "Distributed-Erlang node name for server-metrics RPC (e.g. reactive_proxy@127.0.0.1); nil = metrics omitted"
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      description "Disabled targets are hidden from run/schedule pickers"
    end

    attribute :test_auth_mode, :atom do
      allow_nil? false
      default :auto
      public? true
      constraints one_of: [:auto, :ip, :basic, :none]

      description "How spawned test suites authenticate to this target's proxy (FR-052): :auto = basic for non-local targets, ip for the local target; :ip / :basic force the mode; :none sends no proxy credentials at all (the front-end handles auth, e.g. the companion tunnel presenting a client certificate)"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_name, [:name]
  end

  @doc """
  Get the decrypted system-test API key for a target.

  Returns `{:ok, plaintext}`, `{:ok, nil}` when not set, or
  `{:error, :decrypt_failed}` when the stored ciphertext can't be decrypted
  (e.g. the CLOAK_KEY changed). For executor use only, never for API responses.
  """
  def get_decrypted_system_api_key(target),
    do: decrypt_if_present(target.encrypted_system_api_key, "system API key")

  @doc """
  Get the decrypted API key for the target's SECOND system-test tenant.

  Same contract as `get_decrypted_system_api_key/1`; `{:ok, nil}` when the
  target has no second tenant configured, which is the normal case for a
  target whose suites never exercise cross-tenant isolation.
  """
  def get_decrypted_system_api_key_2(target),
    do: decrypt_if_present(target.encrypted_system_api_key_2, "second system API key")

  @doc """
  Get the decrypted load-test API key for a target.

  Same contract as `get_decrypted_system_api_key/1`. For executor use only,
  never for API responses.
  """
  def get_decrypted_load_api_key(target),
    do: decrypt_if_present(target.encrypted_load_api_key, "load API key")

  defp decrypt_if_present(nil, _field), do: {:ok, nil}

  defp decrypt_if_present(encrypted, field) do
    case ReactiveProxy.Vault.safe_decrypt(encrypted) do
      {:ok, plaintext} ->
        {:ok, plaintext}

      {:error, reason} ->
        Logger.error(
          "[Observatory.Target] Cannot decrypt stored #{field} (#{inspect(reason)}) — " <>
            "the CLOAK_KEY encryption key likely changed since the secret was saved; " <>
            "re-enter the secret on the target"
        )

        {:error, :decrypt_failed}
    end
  end

  defp encrypt_secrets(changeset, _context) do
    changeset
    |> encrypt_argument(:system_api_key, :encrypted_system_api_key)
    |> encrypt_argument(:system_api_key_2, :encrypted_system_api_key_2)
    |> encrypt_argument(:load_api_key, :encrypted_load_api_key)
  end

  # Encrypts a plaintext virtual argument (when supplied) into its
  # corresponding encrypted_* attribute. Leaves the existing encrypted value
  # untouched when the argument is absent/nil (never clobbers on update).
  defp encrypt_argument(changeset, argument_name, attribute_name) do
    case Ash.Changeset.get_argument(changeset, argument_name) do
      nil ->
        changeset

      plaintext ->
        encrypted = ReactiveProxy.Vault.encrypt!(plaintext)
        Ash.Changeset.force_change_attribute(changeset, attribute_name, encrypted)
    end
  end

  defp refuse_local_destroy(changeset, _context) do
    if Ash.Changeset.get_data(changeset, :is_local) do
      {:error, field: :is_local, message: "the local target cannot be destroyed"}
    else
      :ok
    end
  end

  defp refuse_destroy_if_scheduled(changeset, context) do
    target_id = Ash.Changeset.get_data(changeset, :id)
    actor = context.actor || ReactiveProxy.SystemActor.new()

    case Schedule
         |> Ash.Query.filter(target_id == ^target_id)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor, authorize?: false) do
      {:ok, []} ->
        :ok

      {:ok, [_ | _]} ->
        {:error, message: "cannot destroy a target referenced by one or more schedules"}

      {:error, error} ->
        Logger.error(
          "[Observatory.Target] failed to check schedule references for #{target_id}: #{inspect(error)}"
        )

        {:error, message: "failed to verify schedule references"}
    end
  end
end
