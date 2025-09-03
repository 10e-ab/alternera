# Simple test to check API key authentication
# Run with: iex -S mix run test_auth_simple.exs

alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

IO.puts("\n" <> String.duplicate("=", 60))
IO.puts("TESTING API KEY AUTHENTICATION")
IO.puts(String.duplicate("=", 60))

# Check what we have
api_keys = ApiKey |> Ash.Query.limit(5) |> Ash.read!(authorize?: false)
IO.puts("\nFound #{length(api_keys)} API keys in database")

# Our test token
test_token = "aliveproxy_k0UP3HXPKOT95K5YfLBYqqTgrOY4AMYAEtAUP-G9fkg"
test_hash = :crypto.hash(:sha256, test_token)

IO.puts("\nOur test token: #{String.slice(test_token, 0..30)}...")
IO.puts("SHA256 hash: #{Base.encode16(test_hash) |> String.slice(0..40)}...")

# Check if any API key matches our hash
matching =
  ApiKey
  |> Ash.Query.filter(api_key_hash == ^test_hash)
  |> Ash.read!(authorize?: false)

if length(matching) > 0 do
  IO.puts("✅ Found API key with matching hash!")
  key = List.first(matching)
  IO.puts("   Key ID: #{key.id}")
  IO.puts("   User ID: #{key.user_id}")

  # Now test authentication
  IO.puts("\nTesting authentication with sign_in_with_api_key...")

  query =
    User
    |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: test_token})

  case Ash.read(query, authorize?: false) do
    {:ok, [user]} ->
      IO.puts("✅ Authentication successful!")
      IO.puts("   User: #{user.email}")
      IO.puts("\n🎉 API KEY IS WORKING!")

    {:ok, []} ->
      IO.puts("❌ Authentication failed - no user found")
      IO.puts("   The hash matches but authentication failed")
      IO.puts("   This might be a relationship or query issue")

    {:error, error} ->
      IO.puts("❌ Error: #{inspect(error)}")
  end
else
  IO.puts("❌ No API key found with our hash")
  IO.puts("\nLet's check what hashes exist:")

  Enum.each(api_keys, fn key ->
    hash_preview =
      Base.encode16(binary_part(key.api_key_hash, 0, min(16, byte_size(key.api_key_hash))))

    IO.puts("  Key #{String.slice(to_string(key.id), 0..7)}: #{hash_preview}...")
  end)

  IO.puts("\nThe token we created might be using the wrong hashing.")
  IO.puts("AshAuthentication might expect bcrypt instead of SHA256.")
end

IO.puts("\n" <> String.duplicate("=", 60))
