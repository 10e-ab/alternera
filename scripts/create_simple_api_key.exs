# Simple script to create an API key for testing MCP
# Run with: mix run create_simple_api_key.exs

alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

IO.puts("Creating a simple API key for testing...")

# First, get or create a user
query = User |> Ash.Query.limit(1)

user =
  case Ash.read(query, actor: :system, authorize?: false) do
    {:ok, [existing_user | _]} ->
      IO.puts("Using existing user: #{existing_user.email}")
      existing_user

    _ ->
      IO.puts("Creating test user...")

      case Ash.Changeset.for_create(User, :register_with_password, %{
             email: "test_mcp@example.com",
             password: "TestPassword123!",
             password_confirmation: "TestPassword123!"
           })
           |> Ash.create(authorize?: false) do
        {:ok, new_user} ->
          IO.puts("Created user: #{new_user.email}")
          new_user

        {:error, _} ->
          nil
      end
  end

if user do
  # Generate a simple token with prefix
  prefix = "aliveproxy"
  random_part = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  token = "#{prefix}_#{random_part}"

  # Hash it for storage
  hash = :crypto.hash(:sha256, token)

  # Create the API key directly in the database
  expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

  # Use Ecto directly to insert the API key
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
          api_key_hash: hash,
          expires_at: expires_at
        }
      ]
    )

  case result do
    {1, _} ->
      IO.puts("\n" <> String.duplicate("=", 60))
      IO.puts("API KEY CREATED SUCCESSFULLY")
      IO.puts(String.duplicate("=", 60))
      IO.puts("User: #{user.email}")
      IO.puts("API Key Token: #{token}")
      IO.puts("Expires: #{expires_at}")
      IO.puts(String.duplicate("=", 60))
      IO.puts("\nUse this API key in your tests:")
      IO.puts("\nexport API_KEY=\"#{token}\"")
      IO.puts("\nFor curl:")
      IO.puts("curl -H \"Authorization: Bearer #{token}\" \\")
      IO.puts("  http://localhost:4000/mcp")
      IO.puts("\nFor the test script:")
      IO.puts("Edit test_mcp_curl.sh and replace 'your-api-key-here' with:")
      IO.puts("API_KEY=\"#{token}\"")
      IO.puts(String.duplicate("=", 60))

    _ ->
      IO.puts("Failed to create API key in database")
  end
else
  IO.puts("Could not get or create a user")
end
