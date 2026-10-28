defmodule AlterneraProxy.Accounts.SignInThrottleTest do
  @moduledoc """
  Web sign-in throttling (issue #72): per-address blocks and per-account
  backoff on `:sign_in_with_password`.

  The throttle's table is node-wide, so every test here uses its own
  addresses and accounts, and switches the throttle on for its own process
  tree only (it is off in config/test.exs).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Errors.SignInThrottled
  alias AlterneraProxy.Accounts.{SignInThrottle, User}
  alias AlterneraProxy.ScopedEnv

  @password "password123"

  @config [
    enabled: true,
    ip_max_failures: 3,
    ip_window_ms: 60_000,
    ip_block_ms: 60_000,
    account_free_failures: 2,
    account_base_delay_ms: 60_000,
    account_max_delay_ms: 300_000,
    account_reset_ms: 3_600_000
  ]

  defp unique_ip do
    n = System.unique_integer([:positive])
    {10, rem(div(n, 65_536), 256), rem(div(n, 256), 256), rem(n, 256)}
  end

  defp unique_identity, do: "nobody#{System.unique_integer([:positive])}@test.com"

  describe "counters" do
    test "an address is blocked after ip_max_failures failures" do
      ip = unique_ip()

      for _ <- 1..2 do
        SignInThrottle.record_failure(ip, unique_identity(), @config)
        assert SignInThrottle.check(ip, nil, @config) == :ok
      end

      SignInThrottle.record_failure(ip, unique_identity(), @config)

      assert {:throttled, wait} = SignInThrottle.check(ip, unique_identity(), @config)
      assert wait > 59_000
      assert SignInThrottle.check(unique_ip(), nil, @config) == :ok
    end

    test "an account waits after account_free_failures failures, from any address" do
      identity = unique_identity()

      SignInThrottle.record_failure(unique_ip(), identity, @config)
      assert SignInThrottle.check(unique_ip(), identity, @config) == :ok

      SignInThrottle.record_failure(unique_ip(), identity, @config)
      assert {:throttled, _wait} = SignInThrottle.check(unique_ip(), identity, @config)

      # The key is the identity lower-cased and trimmed.
      assert {:throttled, _wait} =
               SignInThrottle.check(nil, "  " <> String.upcase(identity), @config)
    end

    test "a success forgets the account but not the address" do
      ip = unique_ip()
      identity = unique_identity()

      for _ <- 1..3, do: SignInThrottle.record_failure(ip, identity, @config)
      SignInThrottle.record_success(identity)

      assert SignInThrottle.check(nil, identity, @config) == :ok
      assert {:throttled, _wait} = SignInThrottle.check(ip, nil, @config)
    end

    test "the account delay doubles and is capped" do
      delays = for n <- 1..8, do: SignInThrottle.account_delay(n, @config)

      assert delays == [0, 60_000, 120_000, 240_000, 300_000, 300_000, 300_000, 300_000]
    end
  end

  # A reset request is unauthenticated and mails the account, so without a
  # limit anyone who knew an address could have the installation mail it as
  # often as they liked.
  describe "password reset requests" do
    test "an account gets one per cooldown, counted whether or not it exists" do
      config = Keyword.put(@config, :reset_cooldown_ms, 60_000)
      identity = unique_identity()

      assert SignInThrottle.reset_request(identity, config) == :ok
      assert SignInThrottle.reset_request(identity, config) == :throttled
      assert SignInThrottle.reset_request(String.upcase(identity), config) == :throttled
      assert SignInThrottle.reset_request(unique_identity(), config) == :ok
    end

    test "nothing is held back while the throttle is off" do
      config = @config |> Keyword.put(:reset_cooldown_ms, 60_000) |> Keyword.put(:enabled, false)
      identity = unique_identity()

      assert SignInThrottle.reset_request(identity, config) == :ok
      assert SignInThrottle.reset_request(identity, config) == :ok
    end
  end

  describe "the sign-in action" do
    setup do
      ScopedEnv.put_test_override(:sign_in_throttle, @config)
      %{user: create_user(%{email: unique_identity()})}
    end

    defp sign_in(email, password, ip) do
      User
      |> Ash.Query.for_read(:sign_in_with_password, %{email: email, password: password},
        context: %{private: %{ash_authentication?: true}, sign_in_client_ip: ip}
      )
      |> Ash.read_one(authorize?: false)
    end

    test "a throttled account refuses even the right password, without checking it",
         %{user: user} do
      email = to_string(user.email)

      for _ <- 1..2, do: assert({:error, _} = sign_in(email, "wrong", unique_ip()))

      assert {:error, error} = sign_in(email, @password, unique_ip())
      assert SignInThrottled.throttled?(error)
      assert Exception.message(error) =~ "Too many sign-in attempts"
    end

    test "a throttled attempt is not counted", %{user: user} do
      email = to_string(user.email)
      ip = unique_ip()

      for _ <- 1..2, do: sign_in(email, "wrong", ip)
      assert {:error, _throttled} = sign_in(email, "wrong", ip)

      # Two failures reached the password check, the third was refused
      # before it: the address (limit 3) is not blocked.
      assert SignInThrottle.check(ip, nil, @config) == :ok
    end

    test "an unknown account is delayed exactly like a real one" do
      email = unique_identity()

      for _ <- 1..2, do: assert({:error, _} = sign_in(email, "wrong", unique_ip()))

      assert {:error, error} = sign_in(email, "wrong", unique_ip())
      assert SignInThrottled.throttled?(error)
    end

    test "a blocked address cannot sign in to any account", %{user: user} do
      ip = unique_ip()

      for _ <- 1..3, do: sign_in(unique_identity(), "wrong", ip)

      assert {:error, error} = sign_in(to_string(user.email), @password, ip)
      assert SignInThrottled.throttled?(error)
      assert {:ok, %User{}} = sign_in(to_string(user.email), @password, unique_ip())
    end

    test "a successful sign-in clears the account's failures", %{user: user} do
      email = to_string(user.email)

      sign_in(email, "wrong", unique_ip())
      assert {:ok, %User{}} = sign_in(email, @password, unique_ip())
      sign_in(email, "wrong", unique_ip())

      # One failure since the success, under the limit of two.
      assert SignInThrottle.check(nil, email, @config) == :ok
    end

    test "nothing is throttled when the throttle is off", %{user: user} do
      ScopedEnv.put_test_override(:sign_in_throttle, Keyword.put(@config, :enabled, false))
      email = to_string(user.email)

      for _ <- 1..4, do: sign_in(email, "wrong", unique_ip())

      assert {:ok, %User{}} = sign_in(email, @password, unique_ip())
    end
  end
end
