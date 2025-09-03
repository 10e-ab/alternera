# Run this in iex -S mix
# Creates an API key for MCP authentication

alias ReactiveProxy.Accounts
alias ReactiveProxy.Accounts.User

email = "mcp@aliveproxy.local"

IO.puts("🔑 Creating API key for MCP authentication...")

user =
  case Accounts.User |> Ash.Query.filter(email == ^email) |> Ash.read!(authorize?: false) do
    [] ->
      IO.puts("Creating new user: #{email}")

      User
      |> Ash.Changeset.for_create(:register_with_password, %{
        email: email,
        password: "McpTestPassword123!",
        password_confirmation: "McpTestPassword123!"
      })
      |> Ash.create!(authorize?: false)

    [user | _] ->
      IO.puts("Found existing user: #{user.email}")
      user
  end

# Generate raw key
raw_key = :crypto.strong_rand_bytes(32) |> Base.encode64()

# Hash with bcrypt
hashed_key = Bcrypt.hash_pwd_salt(raw_key)

# Create API key
api_key =
  ReactiveProxy.Accounts.ApiKey
  |> Ash.Changeset.for_create(:create, %{
    user_id: user.id,
    key: hashed_key,
    prefix: "aliveproxy",
    metadata: %{
      "purpose" => "MCP Authentication",
      "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  })
  |> Ash.create!(authorize?: false)

full_key = "#{api_key.prefix}_#{raw_key}"

IO.puts("\n================================================================================")
IO.puts("🎉 API Key created successfully!")
IO.puts("================================================================================")
IO.puts("\n🔑 Full API Key:\n")
IO.puts("   #{full_key}\n")
IO.puts("================================================================================")

# Save to file for easy access
File.write!("mcp_api_key.txt", full_key)
IO.puts("\n💾 Key saved to: mcp_api_key.txt")

full_key
