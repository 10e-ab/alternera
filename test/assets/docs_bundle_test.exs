defmodule AlterneraProxy.Assets.DocsBundleTest do
  @moduledoc """
  The user guide's diagram bundle: the gzip size guard
  (`scripts/check_docs_bundle_size.sh`) and the hook that loads the ESM entry.
  The guard is exercised against a fixture directory — CI does not build
  assets before `mix test`. Contract: `specs/039-user-guide-full/contracts/diagram-bundle.md`.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/check_docs_bundle_size.sh")
  @hook Path.join(@root, "assets/js/hooks/mermaid_diagram.js")

  # A bundle shaped like esbuild's output: the entry, one named chunk per
  # diagram root, and a shared chunk the roots import statically.
  defp fixture(dir, opts \\ []) do
    entry_bytes = Keyword.get(opts, :entry_bytes, 100)
    shared_bytes = Keyword.get(opts, :shared_bytes, 100)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "docs.js"), :crypto.strong_rand_bytes(entry_bytes))
    File.write!(Path.join(dir, "chunk-SHARED.js"), :crypto.strong_rand_bytes(shared_bytes))
    File.write!(Path.join(dir, "chunk-UNUSED.js"), :crypto.strong_rand_bytes(shared_bytes))

    for root <-
          ~w(sequenceDiagram-AAA flowDiagram-BBB stateDiagram-CCC stateDiagram-v2-DDD dagre-EEE) do
      File.write!(Path.join(dir, "#{root}.js"), ~s(import {x} from "./chunk-SHARED.js";\n))
    end

    dir
  end

  defp run(dir, args) do
    System.cmd(@script, args, env: [{"DOCS_BUNDLE_DIR", dir}], stderr_to_stdout: true)
  end

  test "--help exits 0" do
    assert {out, 0} = System.cmd(@script, ["--help"], stderr_to_stdout: true)
    assert out =~ "--dry-run"
  end

  test "--dry-run lists the entry and the chunks the diagram roots need, and exits 0",
       %{tmp_dir: tmp} do
    dir = fixture(Path.join(tmp, "bundle"))
    assert {out, 0} = run(dir, ["--dry-run"])

    assert out =~ "docs.js"
    assert out =~ "sequenceDiagram-AAA.js"
    assert out =~ "chunk-SHARED.js"
    refute out =~ "chunk-UNUSED.js"
    assert out =~ ~r/gzip total: \d+ bytes/
  end

  test "fails when the sum passes the total budget, unless --dry-run", %{tmp_dir: tmp} do
    dir = fixture(Path.join(tmp, "big"), shared_bytes: 1_100_000)
    assert {out, 1} = run(dir, [])
    assert out =~ "total budget"
    assert {_out, 0} = run(dir, ["--dry-run"])
  end

  test "fails when the entry alone passes its budget", %{tmp_dir: tmp} do
    dir = fixture(Path.join(tmp, "entry"), entry_bytes: 150_000)
    assert {out, 1} = run(dir, [])
    assert out =~ "entry budget"
  end

  test "fails when a diagram root chunk is missing", %{tmp_dir: tmp} do
    dir = fixture(Path.join(tmp, "missing"))
    File.rm!(Path.join(dir, "flowDiagram-BBB.js"))
    assert {out, 1} = run(dir, ["--dry-run"])
    assert out =~ "flowDiagram-"
  end

  test "the hook loads the bundle as an ES module" do
    source = File.read!(@hook)
    assert source =~ ~r/type\s*=\s*"module"/
  end
end
