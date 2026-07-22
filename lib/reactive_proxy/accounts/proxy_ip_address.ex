defmodule ReactiveProxy.Accounts.ProxyIpAddress do
  @moduledoc """
  IP addresses reserved by proxy users for proxy authentication.
  Each proxy user can reserve up to 10 IP addresses for authentication.
  Scoped to tenants via the proxy_user relationship.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Ecto.Adapters.SQL
  alias ReactiveProxy.Repo

  postgres do
    table "proxy_ip_addresses"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :create
    define :read
    define :update
    define :destroy
    define :toggle_active
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:proxy_user_id, :tenant_id, :ip_address, :description, :active]

      # Validate IP format and uniqueness
      change fn changeset, _context ->
        ip = Ash.Changeset.get_attribute(changeset, :ip_address)

        if ip && valid_ip?(ip) do
          changeset
        else
          Ash.Changeset.add_error(changeset,
            field: :ip_address,
            message: "Invalid IP address format"
          )
        end
      end

      # Check proxy user doesn't exceed 10 IPs
      change fn changeset, _context ->
        proxy_user_id = Ash.Changeset.get_attribute(changeset, :proxy_user_id)

        case count_proxy_user_ips(proxy_user_id) do
          {:ok, count} when count >= 10 ->
            Ash.Changeset.add_error(changeset,
              message: "Maximum of 10 IP addresses allowed per proxy user"
            )

          _ ->
            changeset
        end
      end
    end

    update :update do
      primary? true
      accept [:description, :active]
    end

    # Action to toggle active status
    update :toggle_active do
      require_atomic? false

      change fn changeset, _context ->
        current = Ash.Changeset.get_attribute(changeset, :active)
        Ash.Changeset.change_attribute(changeset, :active, !current)
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all IP addresses
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Tenant admins can manage IP addresses in their tenant
    policy always() do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  changes do
    # The IP allowlist is cached alongside the auth decision, so allowlist edits
    # need the same treatment. :create counts here too — the cache can hold a
    # "not allowed" decision for an address being added right now.
    change {ReactiveProxy.Accounts.Changes.InvalidateProxyUserAuthCache, field: :proxy_user_id},
      on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :ip_address, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      allow_nil? true
      public? true
    end

    attribute :active, :boolean do
      default true
      allow_nil? false
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :proxy_user, ReactiveProxy.Accounts.ProxyUser do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    # Calculate usage statistics from http_exchanges table
    calculate :total_requests, :integer do
      calculation fn records, _opts ->
        if Enum.empty?(records) do
          []
        else
          # Get IP addresses from records
          ips = Enum.map(records, & &1.ip_address)

          if Enum.empty?(ips) do
            Enum.map(records, fn _ -> 0 end)
          else
            query = """
            SELECT auth_ip, COUNT(*) as count
            FROM http_exchanges
            WHERE auth_ip = ANY($1::text[])
            GROUP BY auth_ip
            """

            case SQL.query(Repo, query, [ips]) do
              {:ok, %{rows: rows}} ->
                # Create a map of IP -> count
                counts = Map.new(rows, fn [ip, count] -> {ip, count} end)

                # Return counts in the same order as records
                Enum.map(records, fn record ->
                  Map.get(counts, record.ip_address, 0)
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
          # Get IP addresses from records
          ips = Enum.map(records, & &1.ip_address)

          if Enum.empty?(ips) do
            Enum.map(records, fn _ -> nil end)
          else
            query = """
            SELECT auth_ip, MAX(requested_at) as last_used
            FROM http_exchanges
            WHERE auth_ip = ANY($1::text[])
            GROUP BY auth_ip
            """

            case SQL.query(Repo, query, [ips]) do
              {:ok, %{rows: rows}} ->
                # Create a map of IP -> last_used
                last_used_map = Map.new(rows, fn [ip, last_used] -> {ip, last_used} end)

                # Return last_used in the same order as records
                Enum.map(records, fn record ->
                  Map.get(last_used_map, record.ip_address)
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
    # Ensure IP addresses are globally unique
    identity :unique_ip, [:ip_address]
  end

  # Helper functions
  defp valid_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp valid_ip?(_), do: false

  defp count_proxy_user_ips(proxy_user_id) do
    require Ash.Query

    __MODULE__
    |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
    |> Ash.count(actor: ReactiveProxy.SystemActor.new())
  end
end
