# Test bcrypt comparison directly
alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

token = "aliveproxy_qXTTirhQWTtHLn7RFQTKmTf4CvhV32p66pwPxxslNEg"

# Get the API key we just created
key =
  ApiKey
  |> Ash.Query.filter(id == "0e442958-c58d-4e9d-a7c7-5ea2a3b928de")
  |> Ash.read_one!(authorize?: false)

if key do
  IO.puts("Found API key")
  IO.puts("Stored hash: #{String.slice(key.api_key_hash, 0..20)}...")

  # Test bcrypt verification
  is_valid = Bcrypt.verify_pass(token, key.api_key_hash)
  IO.puts("Bcrypt verification: #{is_valid}")

  if is_valid do
    IO.puts("✅ Bcrypt hash is valid!")

    # The issue must be in the query/filter
    # Let's manually check what sign_in_with_api_key should find

    # Get all valid API keys for the user
    user =
      User
      |> Ash.Query.filter(id == ^key.user_id)
      |> Ash.Query.load(:valid_api_keys)
      |> Ash.read_one!(authorize?: false)

    IO.puts("\nUser: #{user.email}")
    IO.puts("Has valid API keys: #{length(user.valid_api_keys) > 0}")

    # Check if our key is in the valid list
    our_key_valid = Enum.any?(user.valid_api_keys, fn k -> k.id == key.id end)
    IO.puts("Our key is in valid list: #{our_key_valid}")

    # The sign_in_with_api_key action should:
    # 1. Find all users with valid_api_keys
    # 2. Check each key's hash against the provided token
    # 3. Return the user if a match is found

    IO.puts("\nThe issue might be that sign_in_with_api_key")
    IO.puts("needs the has_many relationship to be properly configured.")
    IO.puts("\nLet's check the relationship directly...")

    # Check if the key is actually valid
    key_with_valid =
      ApiKey
      |> Ash.Query.filter(id == ^key.id)
      |> Ash.Query.load(:valid)
      |> Ash.read_one!(authorize?: false)

    IO.puts("Key valid calculation: #{key_with_valid.valid}")
  else
    IO.puts("❌ Bcrypt verification failed")
    IO.puts("Something is wrong with the hash storage")
  end
else
  IO.puts("API key not found")
end
