defmodule ReactiveProxy.Accounts.ProxyUser do
  @moduledoc """
  Proxy authentication credentials scoped to a tenant.
  Each tenant can have multiple proxy users with display names shown in logs.
  Replaces the old ProxyCredential resource with tenant support.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Repo

  postgres do
    table "proxy_users"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :create
    define :by_username
    define :regenerate
    define :update
    define :read
    define :destroy
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      require_atomic? false

      # Check if proxy user has been used
      change fn changeset, _context ->
        proxy_user = changeset.data
        proxy_user_id = proxy_user.id
        tenant_id = proxy_user.tenant_id

        # Check if there are any http_exchanges for this proxy user
        exchange_count =
          ReactiveProxy.Proxy.HttpExchange
          |> Ash.Query.new()
          |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
          |> Ash.count!(authorize?: false, tenant: tenant_id)

        if exchange_count > 0 do
          # Don't allow deletion if proxy user has been used
          Ash.Changeset.add_error(
            changeset,
            "Cannot delete proxy user that has been used. Please disable it instead to preserve audit trail."
          )
        else
          # Safe to delete - also clean up any IP addresses
          ReactiveProxy.Accounts.ProxyIpAddress
          |> Ash.Query.new()
          |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
          |> Ash.bulk_destroy(:destroy, %{},
            authorize?: false,
            tenant: tenant_id,
            return_errors?: false
          )

          changeset
        end
      end
    end

    create :create do
      primary? true
      accept [:tenant_id, :display_name, :active, :auth_mode]

      change fn changeset, _context ->
        auth_mode = Ash.Changeset.get_attribute(changeset, :auth_mode)

        case auth_mode do
          :ip ->
            # For IP-only auth, generate username that matches the pattern but no real password
            username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"

            changeset
            |> Ash.Changeset.change_attribute(:username, username)
            |> Ash.Changeset.change_attribute(:password_hash, "not_used")

          _ ->
            # For basic or both, generate username and password
            username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"
            password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

            changeset
            |> Ash.Changeset.change_attribute(:username, username)
            |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
            |> Ash.Changeset.set_context(%{plaintext_password: password})
        end
      end

      # Make plaintext password available in metadata (only for basic/both auth modes)
      change fn changeset, _context ->
        auth_mode = Ash.Changeset.get_attribute(changeset, :auth_mode)

        if auth_mode == :ip do
          # No password for IP-only auth
          changeset
        else
          context = changeset.context || %{}

          case Map.get(context, :plaintext_password) do
            nil ->
              changeset

            password ->
              Ash.Changeset.after_action(changeset, fn _changeset, result ->
                metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
                {:ok, %{result | __metadata__: metadata}}
              end)
          end
        end
      end
    end

    update :update do
      primary? true
      accept [:display_name, :active, :auth_mode]
    end

    update :regenerate do
      accept []
      require_atomic? false

      change fn changeset, _context ->
        # Generate new password
        password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

        changeset
        |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
        |> Ash.Changeset.set_context(%{plaintext_password: password})
      end

      # Make plaintext password available in metadata
      change fn changeset, _context ->
        context = changeset.context || %{}

        case Map.get(context, :plaintext_password) do
          nil ->
            changeset

          password ->
            Ash.Changeset.after_action(changeset, fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)
        end
      end
    end

    read :by_username do
      argument :username, :string, allow_nil?: false
      filter expr(username == ^arg(:username))
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all proxy users
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # Tenant admins can manage proxy users in their tenant
    policy always() do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :username, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^proxy_user_[a-f0-9]{16}$/
      description "Unique username for proxy authentication"
    end

    attribute :display_name, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Display name shown in logs instead of user email"
    end

    attribute :password_hash, :string do
      allow_nil? false
      sensitive? true
      description "Bcrypt hashed password"
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether these credentials are active"
    end

    attribute :auth_mode, :atom do
      allow_nil? false
      default :ip
      public? true
      constraints one_of: [:basic, :ip, :both]
      description "Authentication mode: basic (password), ip (IP address), or both"
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :http_exchanges, ReactiveProxy.Proxy.HttpExchange
    has_many :ip_addresses, ReactiveProxy.Accounts.ProxyIpAddress
  end

  calculations do
    # Calculate usage statistics from http_exchanges table
    calculate :total_requests, :integer do
      calculation fn records, _opts ->
        if Enum.empty?(records) do
          []
        else
          proxy_user_ids =
            Enum.map(records, fn r ->
              case Ecto.UUID.dump(r.id) do
                {:ok, binary} -> binary
                _ -> nil
              end
            end)
            |> Enum.reject(&is_nil/1)

          if Enum.empty?(proxy_user_ids) do
            Enum.map(records, fn _ -> 0 end)
          else
            query = """
            SELECT proxy_user_id, COUNT(*) as count
            FROM http_exchanges
            WHERE proxy_user_id = ANY($1::uuid[])
            GROUP BY proxy_user_id
            """

            case Ecto.Adapters.SQL.query(Repo, query, [proxy_user_ids]) do
              {:ok, %{rows: rows}} ->
                counts =
                  Map.new(rows, fn [proxy_user_id, count] ->
                    {:ok, string_id} = Ecto.UUID.load(proxy_user_id)
                    {string_id, count}
                  end)

                Enum.map(records, fn record ->
                  Map.get(counts, record.id, 0)
                end)

              _ ->
                Enum.map(records, fn _ -> 0 end)
            end
          end
        end
      end
    end

    calculate :last_used_at, :utc_datetime_usec do
      calculation fn records, _opts ->
        if Enum.empty?(records) do
          []
        else
          proxy_user_ids =
            Enum.map(records, fn r ->
              case Ecto.UUID.dump(r.id) do
                {:ok, binary} -> binary
                _ -> nil
              end
            end)
            |> Enum.reject(&is_nil/1)

          if Enum.empty?(proxy_user_ids) do
            Enum.map(records, fn _ -> nil end)
          else
            query = """
            SELECT proxy_user_id, MAX(requested_at) as last_used
            FROM http_exchanges
            WHERE proxy_user_id = ANY($1::uuid[])
            GROUP BY proxy_user_id
            """

            case Ecto.Adapters.SQL.query(Repo, query, [proxy_user_ids]) do
              {:ok, %{rows: rows}} ->
                last_used_map =
                  Map.new(rows, fn [proxy_user_id, last_used] ->
                    {:ok, string_id} = Ecto.UUID.load(proxy_user_id)
                    {string_id, last_used}
                  end)

                Enum.map(records, fn record ->
                  Map.get(last_used_map, record.id)
                end)

              _ ->
                Enum.map(records, fn _ -> nil end)
            end
          end
        end
      end
    end
  end

  identities do
    identity :unique_username, [:username]
  end
end
