defmodule Alternera.Accounts.CurrentPasswordThrottleTest do
  @moduledoc """
  The current password that `:change_password` and `:change_email` ask for is
  guessed no faster than at the sign-in page
  (`Validations.CurrentPassword`): someone holding a session, not the
  password, could otherwise try as many as they liked.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Accounts.SignInThrottle
  alias Alternera.ScopedEnv

  @password "password123"

  setup do
    ScopedEnv.put_test_override(:sign_in_throttle,
      enabled: true,
      account_free_failures: 2,
      account_base_delay_ms: 60_000,
      account_max_delay_ms: 300_000,
      account_reset_ms: 3_600_000
    )

    %{user: create_user(%{password: @password, password_confirmation: @password})}
  end

  defp change_password(user, current) do
    Ash.update(
      user,
      %{
        current_password: current,
        password: "a new password",
        password_confirmation: "a new password"
      },
      action: :change_password,
      actor: user
    )
  end

  defp change_email(user, current) do
    Ash.update(
      user,
      %{current_password: current, email: "new#{System.unique_integer([:positive])}@test.com"},
      action: :change_email,
      actor: user
    )
  end

  test "wrong current passwords are held back, the right one too while it waits", %{user: user} do
    for _ <- 1..2 do
      assert {:error, error} = change_password(user, "wrong")
      refute SignInThrottled.throttled?(error)
    end

    assert {:error, error} = change_password(user, @password)
    assert SignInThrottled.throttled?(error)
  end

  test "both actions count together", %{user: user} do
    assert {:error, _} = change_password(user, "wrong")
    assert {:error, _} = change_email(user, "wrong")

    assert {:error, error} = change_email(user, @password)
    assert SignInThrottled.throttled?(error)
  end

  test "the right password forgets the failures", %{user: user} do
    assert {:error, _} = change_email(user, "wrong")
    assert {:ok, _} = change_email(user, @password)
    assert {:error, error} = change_email(user, "wrong")
    refute SignInThrottled.throttled?(error)
    assert {:ok, _} = change_password(user, @password)
  end

  test "strangers failing sign-ins do not hold the owner back", %{user: user} do
    for _ <- 1..5, do: SignInThrottle.record_failure(nil, to_string(user.email))
    assert {:ok, _} = change_password(user, @password)
  end
end
