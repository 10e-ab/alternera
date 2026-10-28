#!/usr/bin/env elixir
# Script to create an API key for a specific user

alias AlterneraProxy.Accounts.User
require Ash.Query

# Get user email from command line argument or use default
{email, key_name} =
  case System.argv() do
    [user_email] ->
      {user_email, nil}

    [user_email, name] ->
      {user_email, name}

    _ ->
      IO.puts("Usage: mix run create_mcp_api_key.exs <email> [key_name]")
      IO.puts("Example: mix run create_mcp_api_key.exs user@example.com 'Production Server'")
      System.halt(1)
  end

IO.puts("🔑 Creating API key for user: #{email}")
if key_name, do: IO.puts("   Key name: #{key_name}")

# Find the user
users =
  User
  |> Ash.Query.new()
  |> Ash.Query.filter(email: email)
  |> Ash.read!(authorize?: false)

user =
  case users do
    [] ->
      IO.puts("❌ User not found: #{email}")
      IO.puts("Please ensure the user exists or register first.")
      System.halt(1)

    [existing_user | _] ->
      IO.puts("✅ Found user: #{existing_user.email}")
      existing_user
  end

# Create the API key using the proper action - it will generate the key automatically
# Set expiry to 1 year from now
expires_at = DateTime.utc_now() |> DateTime.add(365 * 24 * 60 * 60, :second)

# Build attributes
attrs = %{
  user_id: user.id,
  expires_at: expires_at
}

# Add name if provided
attrs =
  if key_name && String.trim(key_name) != "" do
    Map.put(attrs, :name, String.trim(key_name))
  else
    attrs
  end

changeset =
  AlterneraProxy.Accounts.ApiKey
  |> Ash.Changeset.for_create(:create, attrs)

# Create the API key - it returns the key in metadata
api_key_result = changeset |> Ash.create!(authorize?: false)

# The API key is returned in the metadata with a different key name
full_key = api_key_result.__metadata__.plaintext_api_key

IO.puts("\n" <> String.duplicate("=", 80))
IO.puts("🎉 API Key created successfully!")
IO.puts(String.duplicate("=", 80))
IO.puts("\n📋 API Key Details:")
IO.puts("   User: #{user.email}")
if api_key_result.name, do: IO.puts("   Name: #{api_key_result.name}")
IO.puts("   Key ID: #{api_key_result.id}")
IO.puts("   Expires: #{api_key_result.expires_at}")
IO.puts("\n🔑 Full API Key (save this, it won't be shown again):")
IO.puts("\n   #{full_key}\n")
IO.puts(String.duplicate("=", 80))

IO.puts("\n📖 Usage examples:\n")

IO.puts("1. Test with curl:")

IO.puts(~s"""
curl -X POST http://localhost:4000/mcp \\
  -H "Content-Type: application/json" \\
  -H "Authorization: Bearer #{full_key}" \\
  -d '{"jsonrpc": "2.0", "method": "tools/list", "id": 1}' | jq .
""")

IO.puts("\n2. Test tool call:")

IO.puts(~s"""
curl -X POST http://localhost:4000/mcp \\
  -H "Content-Type: application/json" \\
  -H "Authorization: Bearer #{full_key}" \\
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/call",
    "params": {
      "name": "get_proxy_requests",
      "arguments": {
        "input": {"limit": 2}
      }
    },
    "id": 2
  }' | jq .
""")

IO.puts("\n3. Export as environment variable:")
IO.puts("   export MCP_API_KEY=\"#{full_key}\"")

# Save to file for easy access
File.write!("mcp_api_key.txt", full_key)
IO.puts("\n💾 Key saved to: mcp_api_key.txt")

IO.puts("\n" <> String.duplicate("=", 80))
