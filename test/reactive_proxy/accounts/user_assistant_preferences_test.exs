defmodule ReactiveProxy.Accounts.UserAssistantPreferencesTest do
  @moduledoc """
  `User.update_assistant_preferences` (spec 057, D3/FR-024): the folders the
  assistant works in are checked against the proxy machine's file system on
  every save, only the user themself may write them, and the sidebar flag
  rides the same action.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers, only: [create_user: 1]

  @moduletag :tmp_dir

  setup do
    %{user: create_user(%{is_super_admin: true})}
  end

  defp save(user, params, actor \\ nil) do
    user
    |> Ash.Changeset.for_update(:update_assistant_preferences, params, actor: actor || user)
    |> Ash.update()
  end

  defp messages_for({:error, %Ash.Error.Invalid{} = error}, field) do
    for %{field: ^field, message: message} <- error.errors, do: message
  end

  test "defaults: no folder, no extra folders, sidebar closed", %{user: user} do
    assert user.assistant_working_dir == nil
    assert user.assistant_extra_dirs == []
    assert user.assistant_sidebar_open == false
  end

  test "accepts an existing absolute folder and extra folders", %{user: user, tmp_dir: dir} do
    extra = Path.join(dir, "extra")
    File.mkdir_p!(extra)

    assert {:ok, updated} =
             save(user, %{assistant_working_dir: dir, assistant_extra_dirs: [extra]})

    assert updated.assistant_working_dir == dir
    assert updated.assistant_extra_dirs == [extra]
  end

  test "accepts empty values and stores them as no folder", %{user: user, tmp_dir: dir} do
    {:ok, user} = save(user, %{assistant_working_dir: dir})

    assert {:ok, cleared} =
             save(user, %{assistant_working_dir: "  ", assistant_extra_dirs: []})

    assert cleared.assistant_working_dir == nil
    assert cleared.assistant_extra_dirs == []
  end

  test "refuses a relative path, naming the path", %{user: user} do
    result = save(user, %{assistant_working_dir: "relative/dir"})

    assert [message] = messages_for(result, :assistant_working_dir)
    assert message =~ "relative/dir"
    assert message =~ "absolute"
  end

  test "refuses a missing folder", %{user: user, tmp_dir: dir} do
    missing = Path.join(dir, "nope")
    result = save(user, %{assistant_working_dir: missing})

    assert [message] = messages_for(result, :assistant_working_dir)
    assert message =~ missing
    assert message =~ "does not exist"
  end

  test "refuses a file", %{user: user, tmp_dir: dir} do
    file = Path.join(dir, "a.txt")
    File.write!(file, "x")
    result = save(user, %{assistant_working_dir: file})

    assert [message] = messages_for(result, :assistant_working_dir)
    assert message =~ file
    assert message =~ "not a folder"
  end

  test "names the extra folder that is wrong", %{user: user, tmp_dir: dir} do
    missing = Path.join(dir, "gone")
    result = save(user, %{assistant_working_dir: dir, assistant_extra_dirs: [dir, missing]})

    assert [message] = messages_for(result, :assistant_extra_dirs)
    assert message =~ missing
    assert messages_for(result, :assistant_working_dir) == []
  end

  test "another user cannot update it", %{user: user, tmp_dir: dir} do
    other = create_user(%{})

    assert {:error, %Ash.Error.Forbidden{}} =
             save(user, %{assistant_working_dir: dir}, other)
  end

  test "the sidebar flag toggles", %{user: user} do
    assert {:ok, %{assistant_sidebar_open: true} = open} =
             save(user, %{assistant_sidebar_open: true})

    assert {:ok, %{assistant_sidebar_open: false}} =
             save(open, %{assistant_sidebar_open: false})
  end
end
