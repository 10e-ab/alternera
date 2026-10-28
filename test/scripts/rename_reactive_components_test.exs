defmodule AlterneraProxy.Scripts.RenameReactiveComponentsTest do
  @moduledoc """
  `scripts/rename_reactive_components.sh`, run against a scratch git
  repository: it moves the `reactive_*` component files to their
  `alternera_*` names, rewrites the function and module names, re-sorts the
  aliases the new names put out of order, and leaves alone the old product
  name in each of its spellings and lines under a `rename:keep` marker. A
  second run changes nothing.

  The old names are assembled from pieces so the script, run over this
  repository, does not rewrite this file's fixtures.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("../../scripts/rename_reactive_components.sh", __DIR__)

  @fun "reactive" <> "_"
  @mod "Reactive"

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp write!(dir, path, content) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp run!(dir) do
    assert {out, 0} = System.cmd("bash", [@script], cd: dir, stderr_to_stdout: true)
    out
  end

  setup %{tmp_dir: dir} do
    git!(dir, ["init", "--quiet"])

    write!(dir, "lib/app_web/components/#{@fun}button.ex", """
    defmodule AppWeb.#{@mod}Button do
      def #{@fun}button(assigns), do: assigns
    end
    """)

    write!(dir, "lib/app_web/live/page.ex", """
    defmodule AppWeb.Page do
      alias AppWeb.Layouts
      alias AppWeb.#{@mod}Button

      @dash "#{String.downcase(@mod)}-proxy"
      @legacy "#{@mod}Proxy"
      @legacy_app :#{@fun}proxy
      def render(assigns), do: ~H"<.#{@fun}button />"
      defp #{@fun}header_conditions(exchange), do: exchange
      # rename:keep (the old name)
      @kept "#{@fun}tabs"
    end
    """)

    git!(dir, ["add", "."])
    :ok
  end

  test "moves the files and renames the components", %{tmp_dir: dir} do
    run!(dir)

    refute File.exists?(Path.join(dir, "lib/app_web/components/#{@fun}button.ex"))

    assert File.read!(Path.join(dir, "lib/app_web/components/alternera_button.ex")) == """
           defmodule AppWeb.AlterneraButton do
             def alternera_button(assigns), do: assigns
           end
           """

    source = File.read!(Path.join(dir, "lib/app_web/live/page.ex"))

    assert source =~ ~s|<.alternera_button />|
    assert source =~ "defp alternera_header_conditions(exchange)"
    assert source =~ "  alias AppWeb.AlterneraButton\n  alias AppWeb.Layouts\n"
  end

  test "keeps the old product name and the marked line", %{tmp_dir: dir} do
    run!(dir)

    source = File.read!(Path.join(dir, "lib/app_web/live/page.ex"))

    assert source =~ ~s|@dash "#{String.downcase(@mod)}-proxy"|
    assert source =~ ~s|@legacy "#{@mod}Proxy"|
    assert source =~ ~s|@legacy_app :#{@fun}proxy|
    assert source =~ ~s|@kept "#{@fun}tabs"|
  end

  test "a second run changes nothing", %{tmp_dir: dir} do
    run!(dir)
    git!(dir, ["add", "-A"])
    first = git!(dir, ["write-tree"])

    run!(dir)
    git!(dir, ["add", "-A"])

    assert git!(dir, ["write-tree"]) == first
  end
end
