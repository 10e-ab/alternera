# Script to create an API key for testing MCP
# Run with: mix run create_api_key.exs

alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

# First, check if we have any users
query = User |> Ash.Query.limit(10)

case Ash.read(query, actor: :system, authorize?: false) do
  {:ok, []} ->
    IO.puts("No users found. Creating a test user...")

    # Create a test user
    case Ash.Changeset.for_create(User, :register_with_password, %{
           email: "mcp_test@example.com",
           password: "TestPassword123!",
           password_confirmation: "TestPassword123!"
         })
         |> Ash.create(authorize?: false) do
      {:ok, user} ->
        IO.puts("Created user: #{user.email}")

        # Create an API key for this user
        expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

        case Ash.Changeset.for_create(ApiKey, :create, %{
               user_id: user.id,
               expires_at: expires_at
             })
             |> Ash.create(authorize?: false) do
          {:ok, api_key} ->
            # The API key token should be in the metadata
            token = api_key.__metadata__[:api_key]

            if token do
              IO.puts("\n" <> String.duplicate("=", 50))
              IO.puts("API KEY CREATED SUCCESSFULLY")
              IO.puts(String.duplicate("=", 50))
              IO.puts("User: #{user.email}")
              IO.puts("API Key Token: #{token}")
              IO.puts("Expires: #{expires_at}")
              IO.puts(String.duplicate("=", 50))
              IO.puts("\nUse this API key in your tests:")
              IO.puts("export API_KEY=\"#{token}\"")
              IO.puts("\nOr in curl:")
              IO.puts("curl -H \"Authorization: Bearer #{token}\" ...")
            else
              IO.puts("API key created but token not found in metadata")
              IO.puts("Check the database directly for the API key")
            end

          {:error, error} ->
            IO.puts("Failed to create API key: #{inspect(error)}")
        end

      {:error, error} ->
        IO.puts("Failed to create user: #{inspect(error)}")
        IO.puts("Error details: #{inspect(error, pretty: true)}")
    end

  {:ok, users} ->
    # Use the first user
    user = List.first(users)
    IO.puts("Using existing user: #{user.email}")

    # Create an API key for this user
    expires_at = DateTime.utc_now() |> DateTime.add(365, :day)

    case Ash.Changeset.for_create(ApiKey, :create, %{
           user_id: user.id,
           expires_at: expires_at
         })
         |> Ash.create(authorize?: false) do
      {:ok, api_key} ->
        # The API key token should be in the metadata
        token = api_key.__metadata__[:api_key]

        if token do
          IO.puts("\n" <> String.duplicate("=", 50))
          IO.puts("API KEY CREATED SUCCESSFULLY")
          IO.puts(String.duplicate("=", 50))
          IO.puts("User: #{user.email}")
          IO.puts("API Key Token: #{token}")
          IO.puts("Expires: #{expires_at}")
          IO.puts(String.duplicate("=", 50))
          IO.puts("\nUse this API key in your tests:")
          IO.puts("export API_KEY=\"#{token}\"")
          IO.puts("\nOr in curl:")
          IO.puts("curl -H \"Authorization: Bearer #{token}\" ...")
          IO.puts("\nOr in the test script:")
          IO.puts("Edit test_mcp_curl.sh and set:")
          IO.puts("API_KEY=\"#{token}\"")
        else
          IO.puts("API key created but token not found in metadata")
          IO.puts("API key ID: #{api_key.id}")
          IO.puts("You may need to check the logs or database for the actual token")
        end

      {:error, error} ->
        IO.puts("Failed to create API key: #{inspect(error)}")
        IO.puts("\nTrying to list existing API keys for this user...")

        # Try to list existing API keys
        query =
          ApiKey
          |> Ash.Query.filter(user_id == ^user.id)
          |> Ash.Query.filter(valid == true)

        case Ash.read(query, authorize?: false) do
          {:ok, keys} ->
            if length(keys) > 0 do
              IO.puts("Found #{length(keys)} existing valid API key(s) for this user.")
              IO.puts("Note: We cannot retrieve the actual token after creation.")
              IO.puts("You'll need to create a new API key to get the token.")
            else
              IO.puts("No valid API keys found for this user.")
            end

          {:error, _} ->
            IO.puts("Could not list API keys.")
        end
    end

  {:error, error} ->
    IO.puts("Failed to read users: #{inspect(error)}")
    IO.puts("Error details: #{inspect(error, pretty: true)}")
end
