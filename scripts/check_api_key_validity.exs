# Check API key validity
alias ReactiveProxy.Accounts.{User, ApiKey}
require Ash.Query

# Check the API key expiration
key =
  ApiKey
  |> Ash.Query.filter(id == "70aef468-a295-40e1-9dc1-8498589d793d")
  |> Ash.read_one!(authorize?: false)

if key do
  IO.puts("API Key expires at: #{key.expires_at}")
  IO.puts("Current time: #{DateTime.utc_now()}")
  IO.puts("Is expired? #{DateTime.compare(key.expires_at, DateTime.utc_now()) == :lt}")

  # Load the calculation
  key_with_calc =
    ApiKey
    |> Ash.Query.filter(id == "70aef468-a295-40e1-9dc1-8498589d793d")
    |> Ash.Query.load(:valid)
    |> Ash.read_one!(authorize?: false)

  IO.puts("Valid calculation: #{key_with_calc.valid}")

  # Check the user relationship
  user =
    User
    |> Ash.Query.filter(id == ^key.user_id)
    |> Ash.Query.load(:valid_api_keys)
    |> Ash.read_one!(authorize?: false)

  IO.puts("\nUser: #{user.email}")
  IO.puts("Valid API keys count: #{length(user.valid_api_keys)}")

  # Now let's check why sign_in_with_api_key is failing
  IO.puts("\n" <> String.duplicate("-", 50))
  IO.puts("Debugging sign_in_with_api_key...")

  # The sign_in action uses AshAuthentication.Strategy.ApiKey.SignInPreparation
  # This preparation expects the api_key to match using bcrypt

  test_token = "aliveproxy_k0UP3HXPKOT95K5YfLBYqqTgrOY4AMYAEtAUP-G9fkg"

  # Let's check if it's a bcrypt issue
  IO.puts("\nChecking hash comparison...")
  sha_hash = :crypto.hash(:sha256, test_token)
  IO.puts("SHA256 hash matches database? #{sha_hash == key.api_key_hash}")

  # The issue might be that AshAuthentication expects bcrypt
  # but we stored SHA256

  IO.puts("\nThe problem: AshAuthentication.Strategy.ApiKey expects")
  IO.puts("the api_key_hash to be a bcrypt hash, not SHA256!")
  IO.puts("\nWe need to create the API key using bcrypt hashing.")
else
  IO.puts("API key not found")
end
