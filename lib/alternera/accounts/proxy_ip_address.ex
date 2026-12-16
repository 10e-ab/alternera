defmodule Alternera.Accounts.ProxyIpAddress do
  @moduledoc """
  IP addresses reserved by clients for proxy authentication.
  Each client can reserve up to 10 IP addresses for authentication.
  Scoped to tenants via the client relationship.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo
  alias Ecto.Adapters.SQL

  require Logger

  # Window the usage calculations below look back over. Matches the client
  # row stats in AlterneraWeb.TenantShow.ClientsTab.fetch_client_stats/1
  # (and the "Requests (24h)" label both render).
  @usage_window_hours 24

  postgres do
    table "proxy_ip_addresses"
    repo Alternera.Repo
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:client_id, :tenant_id, :ip_address, :description, :active]

      # The client must be one of the row's tenant (the update action
      # cannot change either, so create is the only place this can be wrong).
      validate Alternera.Accounts.Validations.ClientInTenant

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

      # Check client doesn't exceed 10 IPs
      change fn changeset, _context ->
        client_id = Ash.Changeset.get_attribute(changeset, :client_id)

        case count_client_ips(client_id) do
          {:ok, count} when count >= 10 ->
            Ash.Changeset.add_error(changeset,
              message: "Maximum of 10 IP addresses allowed per client"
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
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all IP addresses
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Creating a row claims the address installation-wide (identity :unique_ip),
    # and a connection from it is then served as the client. Another
    # tenant's admin must not be able to claim an address that tenant's clients
    # use, so beyond the bypasses above only a single-tenant installation lets a
    # tenant admin create one.
    policy action_type(:create) do
      forbid_unless {Alternera.Policies.SingleTenantInstallation, []}
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    # A key acts with the lower of its role and its owner's, so a log_viewer
    # key of a tenant admin does not toggle or release an address.
    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}
      authorize_if always()
    end

    # Tenant admins can read, toggle and release IP addresses in their tenant:
    # a super admin assigned the address, so these are not claims.
    policy action_type([:read, :update, :destroy]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  changes do
    # The IP allowlist is cached alongside the auth decision, so allowlist edits
    # need the same treatment. :create counts here too — the cache can hold a
    # "not allowed" decision for an address being added right now.
    change {Alternera.Accounts.Changes.InvalidateClientAuthCache, field: :client_id},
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
    belongs_to :client, Alternera.Accounts.Client do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    # Usage statistics from the http_exchanges table — see usage_stats/3 for
    # why both are bounded to the last @usage_window_hours.
    calculate :total_requests, :integer do
      calculation fn records, _opts -> usage_stats(records, "COUNT(*)", 0) end
    end

    calculate :last_used_at, :utc_datetime_usec do
      calculation fn records, _opts -> usage_stats(records, "MAX(requested_at)", nil) end
    end
  end

  identities do
    # Ensure IP addresses are globally unique
    identity :unique_ip, [:ip_address]
  end

  # Per-address usage over the last @usage_window_hours, in record order.
  #
  # `http_exchanges` is partitioned and holds millions of rows across every
  # tenant, so both bounds below are load-bearing:
  #
  #   * `tenant_id` — the PK is (tenant_id, id), so this is what turns a scan
  #     into an index seek. It is also a correctness fix: addresses are reused
  #     over time, and without it a tenant's count included every other
  #     tenant's rows for the same address.
  #   * `id >= <window start>` — ids are UUIDv7, so a lower bound on the id
  #     prunes partitions (same trick as
  #     AlterneraWeb.TenantShow.ClientsTab.fetch_client_stats/1).
  #
  # Unbounded these ran as full scans on every render of the IP list —
  # measured 13.4 s (count) + 14.2 s (max) over 3.8M rows against 4 ms for the
  # bounded pair.
  #
  # Grouping by `auth_ip` alone is unambiguous: `identity :unique_ip` makes
  # addresses globally unique, so one address maps to exactly one record here.
  defp usage_stats([], _aggregate, _default), do: []

  defp usage_stats(records, aggregate, default) do
    ips = records |> Enum.map(& &1.ip_address) |> Enum.filter(&is_binary/1) |> Enum.uniq()
    tenant_ids = records |> Enum.map(& &1.tenant_id) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    cond do
      ips == [] ->
        Enum.map(records, fn _ -> default end)

      tenant_ids == [] ->
        # Never silently report zero usage: a caller that selected neither
        # :tenant_id nor loaded it cannot be answered without scanning every
        # tenant's rows, which is the thing this function exists to avoid.
        Logger.warning(
          "[ProxyIpAddress] usage calculation skipped: :tenant_id was not selected " <>
            "on the #{length(records)} loaded record(s); select it to get usage stats"
        )

        Enum.map(records, fn _ -> default end)

      true ->
        by_ip = query_usage(ips, tenant_ids, aggregate)
        Enum.map(records, fn record -> Map.get(by_ip, record.ip_address, default) end)
    end
  end

  defp query_usage(ips, tenant_ids, aggregate) do
    sql = """
    SELECT auth_ip, #{aggregate}
    FROM http_exchanges
    WHERE tenant_id = ANY($1::uuid[])
      AND auth_ip = ANY($2::text[])
      AND id >= $3::uuid
    GROUP BY auth_ip
    """

    tenant_binaries = Enum.map(tenant_ids, &dump_uuid!/1)

    window_start =
      DateTime.utc_now()
      |> DateTime.add(-@usage_window_hours, :hour)
      |> UUIDv7.from_datetime()
      |> dump_uuid!()

    case SQL.query(Repo, sql, [tenant_binaries, ips, window_start]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [ip, value] -> {ip, value} end)

      {:error, error} ->
        Logger.error("[ProxyIpAddress] usage query failed: #{inspect(error)}")
        %{}
    end
  end

  # Postgrex binds `uuid` parameters as 16-byte binaries, not strings.
  defp dump_uuid!(uuid) do
    {:ok, binary} = Ecto.UUID.dump(to_string(uuid))
    binary
  end

  # Helper functions
  defp valid_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp valid_ip?(_), do: false

  defp count_client_ips(client_id) do
    require Ash.Query

    __MODULE__
    |> Ash.Query.filter(client_id == ^client_id)
    |> Ash.count(actor: Alternera.SystemActor.new())
  end
end
