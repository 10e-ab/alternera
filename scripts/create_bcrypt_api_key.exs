# Create an API key with bcrypt hashing (what AshAuthentication expects)
alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

IO.puts("Creating API key with bcrypt hashing...")

# Get a user
user = User |> Ash.Query.limit(1) |> Ash.read_one!(authorize?: false)
IO.puts("Using user: #{user.email}")

# Generate a token with prefix
random_part = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
token = "aliveproxy_#{random_part}"

IO.puts("\nGenerated token: #{token}")

# Hash with bcrypt (what AshAuthentication expects)
bcrypt_hash = Bcrypt.hash_pwd_salt(token)

# Create the API key directly with bcrypt hash
expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

# We need to insert directly since the create action generates its own hash
uuid = Ecto.UUID.generate()
{:ok, binary_uuid} = Ecto.UUID.dump(uuid)
{:ok, binary_user_id} = Ecto.UUID.dump(user.id)

result =
  ReactiveProxy.Repo.insert_all(
    "api_keys",
    [
      %{
        id: binary_uuid,
        user_id: binary_user_id,
        api_key_hash: bcrypt_hash,
        expires_at: expires_at
      }
    ]
  )

case result do
  {1, _} ->
    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("API KEY CREATED SUCCESSFULLY WITH BCRYPT")
    IO.puts(String.duplicate("=", 60))
    IO.puts("User: #{user.email}")
    IO.puts("API Key Token: #{token}")
    IO.puts("Key ID: #{uuid}")
    IO.puts("Expires: #{expires_at}")
    IO.puts(String.duplicate("=", 60))

    # Now test authentication
    IO.puts("\nTesting authentication...")

    query =
      User
      |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: token})

    case Ash.read(query, authorize?: false) do
      {:ok, [authenticated_user]} ->
        IO.puts("✅ AUTHENTICATION SUCCESSFUL!")
        IO.puts("   User: #{authenticated_user.email}")
        IO.puts("\n🎉 THIS TOKEN WORKS WITH THE MCP ENDPOINT!")
        IO.puts("\nUse this for testing:")
        IO.puts("export API_KEY=\"#{token}\"")
        IO.puts("\nTest with curl:")
        IO.puts("curl -X POST http://localhost:4000/mcp \\")
        IO.puts("  -H \"Authorization: Bearer #{token}\" \\")
        IO.puts("  -H \"Content-Type: application/json\" \\")
        IO.puts("  -d '{\"jsonrpc\": \"2.0\", \"method\": \"tools/list\", \"id\": 1}'")

      {:ok, []} ->
        IO.puts("❌ Authentication failed - no user found")
        IO.puts("   This shouldn't happen if bcrypt is correct")

      {:error, error} ->
        IO.puts("❌ Error: #{inspect(error)}")
    end

  _ ->
    IO.puts("Failed to create API key")
end
