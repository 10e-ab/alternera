defmodule AlterneraProxy.PluginWasmFramework.PortCacheDirTest do
  @moduledoc """
  The port runtime's cache directory (`Compiler.make_dir_in/1`): made
  fresh with mode 0700, and the stale directories of earlier nodes
  removed, never a link or what it points at. Needs no host program.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Compiler

  @moduletag :tmp_dir

  test "a new directory with mode 0700", %{tmp_dir: root} do
    assert {:ok, dir} = Compiler.make_dir_in(root)
    assert {:ok, %File.Stat{type: :directory, mode: mode}} = File.lstat(dir)
    assert Bitwise.band(mode, 0o777) == 0o700
  end

  test "removes a dead node's directory and an earlier one under this pid, never a link",
       %{tmp_dir: root} do
    dead = Enum.find(99_000..99_990, &(not Compiler.alive_pid?(&1)))
    gone = Path.join(root, "alternera_wasm_cache-#{dead}-1")
    reused = Path.join(root, "alternera_wasm_cache-#{System.pid()}-1")
    target = Path.join(root, "elsewhere")
    link = Path.join(root, "alternera_wasm_cache-#{dead}-2")

    for path <- [gone, reused, target], do: File.mkdir_p!(path)
    File.write!(Path.join(target, "keep"), "x")
    File.ln_s!(target, link)

    assert {:ok, dir} = Compiler.make_dir_in(root)
    refute File.exists?(gone)
    refute File.exists?(reused)
    assert File.dir?(dir)
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    assert File.read!(Path.join(target, "keep")) == "x"
  end
end
