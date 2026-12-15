# `mix.exs` loads lib/mix/plugins_lock.exs only when a build has a plugins
# file, and CI's has none: load it here, before the module below is compiled
# against it.
unless Code.ensure_loaded?(Alternera.MixProject.PluginsLock),
  do: Code.require_file("../../../lib/mix/plugins_lock.exs", __DIR__)

defmodule Mix.Tasks.Alternera.PluginTest do
  @moduledoc """
  `mix alternera.plugin` and the two plugin list files: what the task writes
  reads back as the same deps, and config/plugin_packages.exs names packages
  the lock holds at versions its requirements take.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Alternera.Plugin, as: Task

  @root Path.expand("../../..", __DIR__)

  # mix.exs loads PluginsLock only when a plugins file exists. Without one
  # (CI) it is loaded here, while this file compiles, so that the calls
  # below are not warned about as undefined.
  unless Code.ensure_loaded?(Alternera.MixProject.PluginsLock),
    do: Code.require_file("lib/mix/plugins_lock.exs", @root)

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

  describe "plugins.lock against mix.lock (lib/mix/plugins_lock.exs)" do
    alias Alternera.MixProject.PluginsLock

    @ash_old {:hex, :ash, "3.39.1", "a", [:mix], [], "hexpm", "b"}
    @ash_new {:hex, :ash, "3.42.0", "c", [:mix], [], "hexpm", "d"}
    @ash_plugin {:hex, :ash, "3.43.0", "e", [:mix], [], "hexpm", "f"}
    @jason {:hex, :jason, "1.4.4", "g", [:mix], [], "hexpm", "h"}
    @acme {:hex, :acme, "1.2.0", "i", [:mix], [], "hexpm", "j"}

    test "a package mix.lock moved on since the base is named" do
      base = %{ash: @ash_old, jason: @jason}
      mix_lock = %{ash: @ash_new, jason: @jason}
      plugins_lock = %{ash: @ash_old, jason: @jason, acme: @acme}

      assert PluginsLock.drifted(mix_lock, base, plugins_lock) == [:ash]
    end

    test "a package a plugin moved on its own is not, while mix.lock keeps it" do
      base = %{ash: @ash_new, jason: @jason}
      mix_lock = %{ash: @ash_new, jason: @jason}
      plugins_lock = %{ash: @ash_plugin, jason: @jason, acme: @acme}

      assert PluginsLock.drifted(mix_lock, base, plugins_lock) == []
    end

    test "without a base every shared package that differs is named" do
      mix_lock = %{ash: @ash_new, jason: @jason}
      plugins_lock = %{ash: @ash_plugin, jason: @jason, acme: @acme}

      assert PluginsLock.drifted(mix_lock, nil, plugins_lock) == [:ash]
    end

    test "sync takes over the named entries and keeps every other line" do
      mix_text = """
      %{
        "ash": {:hex, :ash, "3.42.0", "c"},
        "jason": {:hex, :jason, "1.4.4", "g"},
      }
      """

      plugins_text = """
      %{
        "acme": {:hex, :acme, "1.2.0", "i"},
        "ash": {:hex, :ash, "3.39.1", "a"},
        "jason": {:hex, :jason, "1.4.3", "old"},
      }
      """

      assert PluginsLock.take_entries(plugins_text, mix_text, [:ash]) == """
             %{
               "acme": {:hex, :acme, "1.2.0", "i"},
               "ash": {:hex, :ash, "3.42.0", "c"},
               "jason": {:hex, :jason, "1.4.3", "old"},
             }
             """
    end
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
