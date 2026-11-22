defmodule AlterneraProxy.AdminMintApiKeyTest do
  @moduledoc """
  `Admin.mint_api_key/2`: the console's way to a first API key for an
  install nobody has signed in to — a super admin's key, printed once.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureIO

  require Ash.Query

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Admin

  test "mints a super admin key that expires and prints it once" do
    admin = create_user(%{is_super_admin: true})

    output =
      capture_io(fn ->
        assert {:ok, "apikey_" <> _ = key} = Admin.mint_api_key(to_string(admin.email), 7)
        send(self(), {:key, key})
      end)

    assert_received {:key, key}
    assert output =~ key

    [row] =
      ApiKey
      |> Ash.Query.filter(user_id == ^admin.id)
      |> Ash.read!(authorize?: false)

    assert row.role == :super_admin
    assert DateTime.diff(row.expires_at, DateTime.utc_now(), :day) in 6..7
  end

  test "refuses an unknown email and days out of range" do
    capture_io(fn ->
      assert {:error, :not_found} = Admin.mint_api_key("nobody@test.com")
      assert {:error, :invalid_days} = Admin.mint_api_key(nil, 0)
    end)
  end
end
