defmodule AliveProxy.Accounts.ProxyIpAddress do
  @moduledoc """
  IP addresses reserved by users for proxy authentication.
  Each user can reserve up to 10 IP addresses for authentication.
  """
  
  use Ash.Resource,
    otp_app: :alive_proxy,
    domain: AliveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_ip_addresses"
    repo AliveProxy.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:user_id, :ip_address, :description, :active]
      
      # Validate IP format and uniqueness
      change fn changeset, _context ->
        ip = Ash.Changeset.get_attribute(changeset, :ip_address)
        
        if ip && valid_ip?(ip) do
          changeset
        else
          Ash.Changeset.add_error(changeset, field: :ip_address, message: "Invalid IP address format")
        end
      end
      
      # Check user doesn't exceed 10 IPs
      change fn changeset, _context ->
        user_id = Ash.Changeset.get_attribute(changeset, :user_id)
        
        case count_user_ips(user_id) do
          {:ok, count} when count >= 10 ->
            Ash.Changeset.add_error(changeset, message: "Maximum of 10 IP addresses allowed per user")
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

  attributes do
    uuid_primary_key :id

    attribute :user_id, :uuid do
      allow_nil? false
      public? true
    end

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
    belongs_to :user, AliveProxy.Accounts.User do
      source_attribute :user_id
      destination_attribute :id
    end
  end

  identities do
    # Ensure IP addresses are globally unique
    identity :unique_ip, [:ip_address]
  end

  policies do
    policy always() do
      authorize_if always()
    end
  end
  
  calculations do
    # Calculate usage statistics from proxy_requests table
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
            FROM proxy_requests
            WHERE auth_ip = ANY($1::text[])
            GROUP BY auth_ip
            """
            
            case Ecto.Adapters.SQL.query(AliveProxy.Repo, query, [ips]) do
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
            SELECT auth_ip, MAX(created_at) as last_used
            FROM proxy_requests
            WHERE auth_ip = ANY($1::text[])
            GROUP BY auth_ip
            """
            
            case Ecto.Adapters.SQL.query(AliveProxy.Repo, query, [ips]) do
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
  
  code_interface do
    domain AliveProxy.Accounts
    
    define :create
    define :read
    define :update
    define :destroy
    define :toggle_active
  end
  
  # Helper functions
  defp valid_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, _} -> true
      _ -> false
    end
  end
  defp valid_ip?(_), do: false
  
  defp count_user_ips(user_id) do
    require Ash.Query
    
    __MODULE__
    |> Ash.Query.filter(user_id == ^user_id)
    |> Ash.count(authorize?: false)
  end
end