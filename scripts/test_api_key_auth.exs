# Test API key authentication
# Run with: mix run test_api_key_auth.exs

alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

IO.puts("Testing API key authentication...")

# First, let's check what API keys exist
api_keys =
  ApiKey
  |> Ash.Query.limit(10)
  |> Ash.read!(authorize?: false)

IO.puts("Found #{length(api_keys)} API keys in database")

if length(api_keys) > 0 do
  first_key = List.first(api_keys)
  IO.puts("First API key ID: #{first_key.id}")

  IO.puts(
    "API key hash (first 20 bytes): #{Base.encode16(binary_part(first_key.api_key_hash, 0, min(20, byte_size(first_key.api_key_hash))))}..."
  )

  IO.puts("Expires at: #{first_key.expires_at}")
  IO.puts("User ID: #{first_key.user_id}")
end

# Now let's test the sign_in_with_api_key action
test_token = "aliveproxy_k0UP3HXPKOT95K5YfLBYqqTgrOY4AMYAEtAUP-G9fkg"

IO.puts("\nTesting sign_in_with_api_key action with our token...")

# The action expects to find a user with a matching API key
query =
  User
  |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: test_token})

case Ash.read(query, authorize?: false) do
  {:ok, [user]} ->
    IO.puts("✅ Authentication successful! User: #{user.email}")

  {:ok, []} ->
    IO.puts("❌ No user found with this API key")

    # Let's check what the hash should be
    expected_hash = :crypto.hash(:sha256, test_token)
    IO.puts("\nExpected hash for our token: #{Base.encode16(expected_hash)}")

    # Check if any API key has this hash
    matching_keys =
      ApiKey
      |> Ash.Query.filter(api_key_hash == ^expected_hash)
      |> Ash.read!(authorize?: false)

    if length(matching_keys) > 0 do
      IO.puts("Found #{length(matching_keys)} API keys with matching hash!")
    else
      IO.puts("No API keys found with this hash.")

      # Let's try the bcrypt approach that AshAuthentication might expect
      IO.puts("\nChecking if AshAuthentication expects bcrypt...")

      # Get a user to test with
      users = User |> Ash.Query.limit(1) |> Ash.read!(authorize?: false)

      if length(users) > 0 do
        user = List.first(users)

        # Create a proper API key using the AshAuthentication way
        IO.puts("Creating API key the proper way for user: #{user.email}")

        # Generate a token with the expected prefix
        random_bytes = :crypto.strong_rand_bytes(32)
        token_without_prefix = Base.url_encode64(random_bytes, padding: false)
        full_token = "aliveproxy_#{token_without_prefix}"

        # Hash it with bcrypt (which is what AshAuthentication likely uses)
        hashed = Bcrypt.hash_pwd_salt(full_token)

        # Store it
        expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

        changeset =
          Ash.Changeset.for_create(ApiKey, :create, %{
            user_id: user.id,
            expires_at: expires_at
          })

        # We need to set the hash directly - but the create action generates its own
        IO.puts("\nThe issue is that the ApiKey :create action generates its own token.")
        IO.puts("We need to use the generated token from the action.")
      end
    end

  {:error, error} ->
    IO.puts("❌ Error during authentication: #{inspect(error)}")
end

# Let's try creating an API key the proper way and capture the token
IO.puts("\n" <> String.duplicate("=", 50))
IO.puts("Creating a new API key the proper way...")

users = User |> Ash.Query.limit(1) |> Ash.read!(authorize?: false)

if length(users) > 0 do
  user = List.first(users)
  expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

  # The create action should generate a token and return it in metadata
  changeset =
    Ash.Changeset.for_create(ApiKey, :create, %{
      user_id: user.id,
      expires_at: expires_at
    })

  case Ash.create(changeset, authorize?: false, return_notifications?: true) do
    {:ok, api_key, notifications} ->
      IO.puts("API key created successfully!")
      IO.puts("API key ID: #{api_key.id}")

      # Check metadata
      if api_key.__metadata__[:api_key] do
        token = api_key.__metadata__[:api_key]
        IO.puts("\n✅ TOKEN FOUND IN METADATA!")
        IO.puts("Token: #{token}")
        IO.puts("\nUse this token for authentication:")
        IO.puts("export API_KEY=\"#{token}\"")
      else
        IO.puts("No token in metadata.")

        # Check notifications
        IO.puts("\nChecking notifications...")

        Enum.each(notifications, fn notification ->
          IO.inspect(notification, label: "Notification")
        end)
      end

    {:error, error} ->
      IO.puts("Failed to create API key: #{inspect(error)}")
  end
end
