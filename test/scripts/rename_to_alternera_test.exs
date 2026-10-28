defmodule AlterneraProxy.Scripts.RenameToAlterneraTest do
  @moduledoc """
  `scripts/rename_to_alternera.sh`, run against a scratch git repository:
  it moves the paths carrying the old name and rewrites every form of it,
  the HTTP header names in all three casings included, and leaves alone
  what has to keep it: lines under a `rename:keep` marker or between
  `rename:keep-begin` and `rename:keep-end`, and the `rp_` names in `lib`
  that are not the prefix. A second run changes nothing, which is what
  lets it rewrite each commit of a stale branch.

  The old names are assembled from pieces so the script, run over this
  repository, does not rewrite this file's fixtures.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("../../scripts/rename_to_alternera.sh", __DIR__)

  @mod "Reactive" <> "Proxy"
  @app "reactive" <> "_proxy"
  @dash "reactive" <> "-proxy"
  @env "REACTIVE" <> "_PROXY"
  @title "Reactive" <> " Proxy"
  @title_dash "Reactive" <> "-Proxy"
  @rp "r" <> "p"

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

    write!(dir, "lib/#{@app}/proxy/headers.ex", """
    defmodule #{@mod}.Proxy.Headers do
      @test_id "#{@dash}-test-id"
      @scenario "#{String.upcase(@dash)}-SCENARIO-EXECUTION-ID"
      @depth "x-#{@dash}-depth"
      @control_prefix "#{@dash}-"
      @report "#{@title_dash}-Test-Report"
      @logo "/images/#{@dash}-logo.svg"
      @handler "#{@dash}-leaf-mint"
      def port, do: System.get_env("#{@env}_PORT")
      def app, do: Application.get_env(:#{@app}, :web_endpoint)
      def title, do: "#{@title}"
      def class, do: "#{@rp}-btn #{@rp}-pill-gray"
      def assigns(socket), do: socket.assigns.#{@rp}_enabled
      # rename:keep (the old prefix)
      @legacy "#{@env}_"
    end
    """)

    write!(dir, "docs/history.md", """
    # #{@mod}

    <!-- rename:keep-begin -->
    #{@mod} was the name until the rename.
    <!-- rename:keep-end -->

    #{@mod} after the block.
    """)

    write!(dir, "assets/css/app.css", ".#{@rp}-card { color: var(--#{@rp}-ink); }\n")
    write!(dir, "docker-compose.yml", "services:\n  db:\n    container_name: #{@rp}_db\n")

    git!(dir, ["add", "."])
    :ok
  end

  test "moves the paths and rewrites every form of the name", %{tmp_dir: dir} do
    run!(dir)

    refute File.exists?(Path.join(dir, "lib/#{@app}"))
    source = File.read!(Path.join(dir, "lib/alternera_proxy/proxy/headers.ex"))

    assert source =~ "defmodule AlterneraProxy.Proxy.Headers do"
    assert source =~ ~s|System.get_env("ALTERNERA_PROXY_PORT")|
    assert source =~ "Application.get_env(:alternera_proxy, :web_endpoint)"
    assert source =~ ~s|"Alternera Proxy"|
    assert source =~ ~s|"ap-btn ap-pill-gray"|
    assert source =~ "/images/alternera-proxy-logo.svg"
    assert source =~ ~s|"alternera-proxy-leaf-mint"|
    assert source =~ ~s|@test_id "alternera-proxy-test-id"|
    assert source =~ ~s|@scenario "ALTERNERA-PROXY-SCENARIO-EXECUTION-ID"|
    assert source =~ ~s|@depth "x-alternera-proxy-depth"|
    assert source =~ ~s|@control_prefix "alternera-proxy-"|
    assert source =~ ~s|@report "Alternera-Proxy-Test-Report"|

    assert File.read!(Path.join(dir, "assets/css/app.css")) ==
             ".ap-card { color: var(--ap-ink); }\n"

    assert File.read!(Path.join(dir, "docker-compose.yml")) =~ "container_name: ap_db"
  end

  test "keeps the marked lines and the rp_ variables", %{tmp_dir: dir} do
    run!(dir)

    source = File.read!(Path.join(dir, "lib/alternera_proxy/proxy/headers.ex"))

    assert source =~ ~s|@legacy "#{@env}_"|
    assert source =~ "socket.assigns.#{@rp}_enabled"

    assert File.read!(Path.join(dir, "docs/history.md")) == """
           # AlterneraProxy

           <!-- rename:keep-begin -->
           #{@mod} was the name until the rename.
           <!-- rename:keep-end -->

           AlterneraProxy after the block.
           """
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
