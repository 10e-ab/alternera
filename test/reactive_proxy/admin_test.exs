defmodule ReactiveProxy.AdminTest do
  # async: false — reads the global :pro flag when printing.
  use ReactiveProxy.DataCase, async: false

  import ExUnit.CaptureIO
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.User

  @password "password123"

  defp sign_in(identity, password) do
    User
    |> Ash.Query.for_read(:sign_in_with_password, %{email: identity, password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
  end

  test "resets the super admin password and prints the new one" do
    admin = create_user(%{is_super_admin: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{}} = ReactiveProxy.Admin.reset_admin_password()
      end)

    assert output =~ "Admin password reset!"
    [_, new_password] = Regex.run(~r/Password: (\S+)/, output)

    assert {:ok, %User{} = user} = sign_in(to_string(admin.email), new_password)
    assert user.id == admin.id
    assert {:error, _} = sign_in(to_string(admin.email), @password)

    # The printed password is temporary (forced change at next sign-in), and
    # a reset closes any unclaimed first-run setup window.
    assert user.must_change_password
    refute user.setup_pending
  end

  test "picks the oldest enabled super admin" do
    first = create_user(%{is_super_admin: true})
    _second = create_user(%{is_super_admin: true})

    assert {:ok, %User{} = user} = ReactiveProxy.Admin.super_admin()
    assert user.id == first.id
  end

  test "skips disabled super admins even when older" do
    _disabled = create_user(%{is_super_admin: true, disabled: true})
    enabled = create_user(%{is_super_admin: true})

    assert {:ok, %User{} = user} = ReactiveProxy.Admin.super_admin()
    assert user.id == enabled.id
  end

  test "re-enables and resets a disabled sole super admin (lockout escape hatch)" do
    disabled = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{disabled: false}} = ReactiveProxy.Admin.reset_admin_password()
      end)

    assert output =~ "was disabled; it has been re-enabled"
    [_, new_password] = Regex.run(~r/Password: (\S+)/, output)

    assert {:ok, %User{} = user} = sign_in(to_string(disabled.email), new_password)
    assert user.id == disabled.id
  end

  test "console_reset_password refuses invocations that carry an actor" do
    admin = create_user(%{is_super_admin: true})

    assert {:error, error} =
             admin
             |> Ash.Changeset.for_update(:console_reset_password, %{password: "newpassword123"},
               actor: admin,
               authorize?: false
             )
             |> Ash.update()

    assert inspect(error) =~ "server console"
  end

  test "errors when no super admin exists" do
    _regular_user = create_user(%{})

    output =
      capture_io(fn ->
        assert {:error, :no_super_admin} = ReactiveProxy.Admin.reset_admin_password()
      end)

    assert output =~ "No super-admin user exists"
  end
end
