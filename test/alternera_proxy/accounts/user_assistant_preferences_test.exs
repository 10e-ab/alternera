defmodule AlterneraProxy.Accounts.UserAssistantPreferencesTest do
  @moduledoc """
  `User.update_assistant_preferences` (spec 057): the sidebar flag and the
  backend a user's new conversations start on, which only the user themself
  may write. The coding agent's folders are the installation's
  (`Assistant.Folders`), not a user's.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_user: 1]

  alias AlterneraProxy.Accounts.User
  alias Ash.Resource.Info

  setup do
    %{user: create_user(%{is_super_admin: true})}
  end

  defp save(user, params, actor \\ nil) do
    user
    |> Ash.Changeset.for_update(:update_assistant_preferences, params, actor: actor || user)
    |> Ash.update()
  end

  test "defaults: sidebar closed, no backend chosen", %{user: user} do
    assert user.assistant_sidebar_open == false
    assert user.assistant_backend == nil
  end

  test "the folders are no longer a user's" do
    refute Info.attribute(User, :assistant_working_dir)
    refute Info.attribute(User, :assistant_extra_dirs)
  end

  test "a backend is one of the three", %{user: user} do
    assert {:ok, %{assistant_backend: "anthropic_api"}} =
             save(user, %{assistant_backend: "anthropic_api"})

    assert {:error, %Ash.Error.Invalid{}} = save(user, %{assistant_backend: "gpt"})
  end

  test "another user cannot update it", %{user: user} do
    other = create_user(%{})

    assert {:error, %Ash.Error.Forbidden{}} =
             save(user, %{assistant_sidebar_open: true}, other)
  end

  test "the sidebar flag toggles", %{user: user} do
    assert {:ok, %{assistant_sidebar_open: true} = open} =
             save(user, %{assistant_sidebar_open: true})

    assert {:ok, %{assistant_sidebar_open: false}} =
             save(open, %{assistant_sidebar_open: false})
  end
end
