defmodule Mix.Tasks.Alternera.PluginTest do
  @moduledoc """
  `mix alternera.plugin` and the two plugin list files: what the task writes
  reads back as the same deps, and config/plugin_packages.exs names packages
  the lock holds at versions its requirements take.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Alternera.Plugin, as: Task

  @root Path.expand("../../..", __DIR__)

  test "a dep is written as mix.exs writes it, and reads back the same" do
    for dep <- [
          {:acme, "~> 1.2.0"},
          {:acme, path: "examples/acme"},
          {:acme, git: "https://example.com/acme.git", tag: "v0.3.0"},
          {:acme, "~> 1.0", override: true}
        ] do
      text = Task.dep_text(dep)
      assert {^dep, _binding} = Code.eval_string(text)
      refute text =~ "[", "#{text} is not written as a tuple"
    end
  end

  test "the newest release Hex lists, passing over a pre-release" do
    output = """
    Some package.

    Config: {:acme, "~> 1.3"}
    Releases: 1.4.0-rc.1, 1.3.2, 1.3.1, 1.2.0
    """

    assert Task.newest_release(output) == "1.3.2"
    assert Task.newest_release("Nothing here") == nil
  end

  test "config/plugin_packages.exs: Hex requirements the lock meets, checkouts by env var" do
    {%{deps: deps}, _binding} = Code.eval_file(Path.join(@root, "config/plugin_packages.exs"))
    {lock, _binding} = Code.eval_file(Path.join(@root, "mix.lock"))

    for {app, requirement, opts} <- deps do
      assert {:hex, ^app, version, _hash, _tools, _deps, _repo, _outer} = Map.fetch!(lock, app)
      assert Version.match?(version, requirement), "#{app} #{version} vs #{requirement}"

      assert match?(env when is_binary(env), opts[:checkout]) or
               match?({env, :subdir} when is_binary(env), opts[:checkout]),
             "#{app} names the env var of its checkout"

      assert Keyword.keys(opts) -- [:checkout, :override] == []
    end
  end
end
