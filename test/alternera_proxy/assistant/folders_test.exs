defmodule AlterneraProxy.Assistant.FoldersTest do
  @moduledoc """
  The coding agent's folders (`Assistant.Folders`): installation settings,
  tidied to one "no folder" shape and checked against this machine's file
  system.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.Folders
  alias AlterneraProxy.SystemSettings

  @moduletag :tmp_dir

  test "normalize: blank is no folder, blanks and repeats are dropped" do
    assert Folders.normalize({"  ", ["", "/a", "/a ", nil]}) == {nil, ["/a"]}
    assert Folders.normalize({" /w ", nil}) == {"/w", []}
  end

  test "problem names what is wrong with a path", %{tmp_dir: dir} do
    file = Path.join(dir, "a.txt")
    File.write!(file, "x")

    assert Folders.problem(dir) == nil
    assert Folders.problem("relative/dir") == "must be an absolute path"
    assert Folders.problem(Path.join(dir, "nope")) == "does not exist"
    assert Folders.problem(file) == "is not a folder"
  end

  test "configured reads the coding agent's settings; extra folders need a working folder" do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{"claude_code" => %{"working_dir" => "/srv/api", "extra_dirs" => ["/srv/lib"]}}
    })

    assert Folders.configured() == {"/srv/api", ["/srv/lib"]}

    SystemSettings.put_test_override(:assistant, %{
      backends: %{"claude_code" => %{"extra_dirs" => ["/srv/lib"]}}
    })

    assert Folders.configured() == {nil, []}
  end
end
