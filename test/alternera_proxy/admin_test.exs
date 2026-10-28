defmodule AlterneraProxy.AdminTest do
  # Only *reads* the :pro flag; the modules that flip it either scope the
  # override to their own process tree or stay sync.
  #
  # async: false — `reset_admin_password/0` empties the node-wide sign-in
  # throttle table (`SignInThrottle.clear_all/0`), which erased an address
  # block an async `SignInThrottleTest` had just built up (CI on PR #348).
  # ExUnit never runs a sync module beside the async ones.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureIO
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User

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
        assert {:ok, %User{}} = AlterneraProxy.Admin.reset_admin_password()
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

    assert {:ok, %User{} = user} = AlterneraProxy.Admin.super_admin()
    assert user.id == first.id
  end

  test "skips disabled super admins even when older" do
    _disabled = create_user(%{is_super_admin: true, disabled: true})
    enabled = create_user(%{is_super_admin: true})

    assert {:ok, %User{} = user} = AlterneraProxy.Admin.super_admin()
    assert user.id == enabled.id
  end

  test "re-enables and resets a disabled sole super admin (lockout escape hatch)" do
    disabled = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{disabled: false}} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ "was disabled; it has been re-enabled"
    [_, new_password] = Regex.run(~r/Password: (\S+)/, output)

    assert {:ok, %User{} = user} = sign_in(to_string(disabled.email), new_password)
    assert user.id == disabled.id
  end

  test "refuses to guess when several super admins exist" do
    first = create_user(%{is_super_admin: true})
    second = create_user(%{is_super_admin: true})

    output =
      capture_io(fn ->
        assert {:error, :ambiguous_super_admin} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ "no safe"
    assert output =~ to_string(first.email)
    assert output =~ to_string(second.email)
    assert output =~ "No password was changed."

    # Nothing was reset: both accounts keep their original password.
    assert {:ok, %User{}} = sign_in(to_string(first.email), @password)
    assert {:ok, %User{}} = sign_in(to_string(second.email), @password)
  end

  test "resets the super admin named by email, not the one the sort picks" do
    _first = create_user(%{is_super_admin: true})
    second = create_user(%{is_super_admin: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{} = reset} =
                 AlterneraProxy.Admin.reset_admin_password(to_string(second.email))

        assert reset.id == second.id
      end)

    [_, new_password] = Regex.run(~r/Password: (\S+)/, output)
    assert {:ok, %User{id: id}} = sign_in(to_string(second.email), new_password)
    assert id == second.id
  end

  # `admin` stopped being a Free-mode-only login: it also resolves on a
  # licensed installation while the super admin is still on the seeded
  # address. The console cannot know the server's mode, but it can see the
  # address, so its wording has to distinguish the two — labelling `admin`
  # "Free mode" on a freshly licensed install would send the operator away
  # from a login that does work.
  test "the admin username is not labelled Free-mode while the address is still seeded" do
    create_user(%{is_super_admin: true, email: AlterneraProxy.Admin.seeded_email()})

    output =
      capture_io(fn ->
        assert {:ok, %User{}} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ "Username: admin"
    refute output =~ "(Free mode)"
    assert output =~ "if this installation is licensed"
  end

  test "the admin username is labelled Free-mode once the address has been changed" do
    create_user(%{is_super_admin: true, email: "operator@test.com"})

    output =
      capture_io(fn ->
        assert {:ok, %User{}} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ "Username: admin (Free mode)"
    assert output =~ "operator@test.com"
  end

  test "does not promise the Free-mode admin username for another account" do
    free_mode_admin = create_user(%{is_super_admin: true})
    other = create_user(%{is_super_admin: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{}} = AlterneraProxy.Admin.reset_admin_password(to_string(other.email))
      end)

    refute output =~ "Username: admin"
    assert output =~ to_string(free_mode_admin.email)
    assert output =~ "NOT this account"
  end

  test "email lookup is case-insensitive and tolerates surrounding whitespace" do
    admin = create_user(%{is_super_admin: true})
    identity = admin.email |> to_string() |> String.upcase()

    capture_io(fn ->
      assert {:ok, %User{id: id}} = AlterneraProxy.Admin.reset_admin_password("  #{identity}  ")
      assert id == admin.id
    end)
  end

  test "reports the known accounts when the email matches no super admin" do
    admin = create_user(%{is_super_admin: true})
    disabled = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:error, :unknown_super_admin_email} =
                 AlterneraProxy.Admin.reset_admin_password("nobody@example.com")
      end)

    assert output =~ "No super-admin account with the email nobody@example.com"
    assert output =~ to_string(admin.email)
    # The account an operator is hunting for is often the disabled one.
    assert output =~ to_string(disabled.email)
    assert output =~ "(disabled)"
    assert {:ok, %User{}} = sign_in(to_string(admin.email), @password)
  end

  test "an email naming a non-admin user is refused" do
    admin = create_user(%{is_super_admin: true})
    regular = create_user(%{})

    output =
      capture_io(fn ->
        assert {:error, :unknown_super_admin_email} =
                 AlterneraProxy.Admin.reset_admin_password(to_string(regular.email))
      end)

    assert output =~ "No super-admin account"
    assert {:ok, %User{}} = sign_in(to_string(regular.email), @password)
    assert {:ok, %User{}} = sign_in(to_string(admin.email), @password)
  end

  test "refuses to guess when every super admin is disabled" do
    first = create_user(%{is_super_admin: true, disabled: true})
    second = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:error, :ambiguous_super_admin} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ to_string(first.email)
    assert output =~ to_string(second.email)
    assert output =~ "No password was changed."

    # Neither was re-enabled behind the operator's back.
    assert {:ok, %User{disabled: true}} = Ash.get(User, first.id, authorize?: false)
    assert {:ok, %User{disabled: true}} = Ash.get(User, second.id, authorize?: false)
  end

  test "refuses to re-enable a named disabled admin while another is enabled" do
    enabled = create_user(%{is_super_admin: true})
    disabled = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:error, :super_admin_disabled} =
                 AlterneraProxy.Admin.reset_admin_password(to_string(disabled.email))
      end)

    assert output =~ "DISABLED super admin"
    assert output =~ to_string(enabled.email)

    # Still disabled, still holding its old password, and the Free-mode
    # `admin` login did not move to it.
    assert {:ok, %User{disabled: true}} = Ash.get(User, disabled.id, authorize?: false)
    assert {:ok, %User{id: id}} = AlterneraProxy.Admin.super_admin()
    assert id == enabled.id
  end

  test "re-enables a named disabled admin when it is the only one left" do
    disabled = create_user(%{is_super_admin: true, disabled: true})

    output =
      capture_io(fn ->
        assert {:ok, %User{disabled: false}} =
                 AlterneraProxy.Admin.reset_admin_password(to_string(disabled.email))
      end)

    assert output =~ "was disabled; it has been re-enabled"
    [_, new_password] = Regex.run(~r/Password: (\S+)/, output)
    assert {:ok, %User{}} = sign_in(to_string(disabled.email), new_password)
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
        assert {:error, :no_super_admin} = AlterneraProxy.Admin.reset_admin_password()
      end)

    assert output =~ "No super-admin user exists"
  end
end
