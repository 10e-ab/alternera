defmodule AliveProxy.Accounts.ProxyCredential do
  @moduledoc """
  Proxy authentication credentials for users.
  Each user can have proxy credentials to authenticate with the HTTP proxy.
  """
  
  use Ash.Resource,
    otp_app: :alive_proxy,
    domain: AliveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_credentials"
    repo AliveProxy.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:user_id, :active, :auth_mode]
      
      change fn changeset, _context ->
        # Generate unique username
        username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"
        # Generate secure password
        password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)
        
        changeset
        |> Ash.Changeset.change_attribute(:username, username)
        |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
        |> Ash.Changeset.set_context(%{plaintext_password: password})
      end
      
      # Make plaintext password available in metadata
      change fn changeset, _context ->
        context = changeset.context || %{}
        case Map.get(context, :plaintext_password) do
          nil -> changeset
          password ->
            Ash.Changeset.after_action(changeset, fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)
        end
      end
    end

    update :update do
      primary? true
      accept [:active, :auth_mode]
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
          nil -> changeset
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
    
    policy always() do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :username, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^proxy_user_[a-f0-9]{16}$/
      description "Unique username for proxy authentication"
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
    belongs_to :user, AliveProxy.Accounts.User do
      allow_nil? false
    end
  end

  identities do
    identity :unique_username, [:username]
  end
  
  calculations do
    # Calculate usage statistics from proxy_requests table
    calculate :total_requests, :integer do
      calculation fn records, _opts ->
        if Enum.empty?(records) do
          []
        else
          # Convert string UUIDs to binary format for PostgreSQL
          user_ids = Enum.map(records, fn r -> 
            case Ecto.UUID.dump(r.user_id) do
              {:ok, binary} -> binary
              _ -> nil
            end
          end) |> Enum.reject(&is_nil/1)
          
          if Enum.empty?(user_ids) do
            Enum.map(records, fn _ -> 0 end)
          else
            query = """
            SELECT user_id, COUNT(*) as count
            FROM proxy_requests
            WHERE user_id = ANY($1::uuid[])
            GROUP BY user_id
            """
            
            case Ecto.Adapters.SQL.query(AliveProxy.Repo, query, [user_ids]) do
              {:ok, %{rows: rows}} ->
                # Convert binary UUIDs back to strings for comparison
                counts = Map.new(rows, fn [user_id, count] -> 
                  {:ok, string_id} = Ecto.UUID.load(user_id)
                  {string_id, count}
                end)
                
                Enum.map(records, fn record ->
                  Map.get(counts, record.user_id, 0)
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
          # Convert string UUIDs to binary format for PostgreSQL
          user_ids = Enum.map(records, fn r -> 
            case Ecto.UUID.dump(r.user_id) do
              {:ok, binary} -> binary
              _ -> nil
            end
          end) |> Enum.reject(&is_nil/1)
          
          if Enum.empty?(user_ids) do
            Enum.map(records, fn _ -> nil end)
          else
            query = """
            SELECT user_id, MAX(created_at) as last_used
            FROM proxy_requests
            WHERE user_id = ANY($1::uuid[])
            GROUP BY user_id
            """
            
            case Ecto.Adapters.SQL.query(AliveProxy.Repo, query, [user_ids]) do
              {:ok, %{rows: rows}} ->
                # Convert binary UUIDs back to strings for comparison
                last_used_map = Map.new(rows, fn [user_id, last_used] -> 
                  {:ok, string_id} = Ecto.UUID.load(user_id)
                  {string_id, last_used}
                end)
                
                Enum.map(records, fn record ->
                  Map.get(last_used_map, record.user_id)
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
    define :by_username
    define :regenerate
    define :update
  end
end