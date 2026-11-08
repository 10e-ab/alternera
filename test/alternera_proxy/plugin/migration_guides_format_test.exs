defmodule AlterneraProxy.Plugin.MigrationGuidesFormatTest do
  @moduledoc """
  The migration guides file format of the SDK
  (`AlterneraProxy.Plugin.MigrationGuides`): a `#####` section per guide,
  its first paragraph a description with `platform:` and `words:` lines
  that the text a model reads leaves out, and `problems/1`, which `use
  AlterneraProxy.Plugin` and the contract kit check a declared file with.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.MigrationGuides

  @file_text """
  How to use these.

  ##### From Acme Edge

  An Acme Edge rule set, mapped onto pipelines.
  platform: Acme Edge
  words: edge rule, origin pool

  ###### Concept map

  ```yaml
  words: kept inside a fence
  ```

  ##### From Other

  Another one.
  platform: Other

  ###### No equivalent

  - Everything.
  """

  test "reads each guide with its platform, vocabulary and description" do
    assert [acme, other] = MigrationGuides.parse(@file_text)

    assert %{
             slug: "from_acme_edge",
             title: "From Acme Edge",
             platform: "Acme Edge",
             words: ["edge rule", "origin pool"],
             description: "An Acme Edge rule set, mapped onto pipelines."
           } = acme

    refute acme.text =~ "platform: Acme Edge"
    refute acme.text =~ "words: edge rule"
    # Only outside a code fence.
    assert acme.text =~ "words: kept inside a fence"
    assert %{platform: "Other", words: []} = other
  end

  test "problems names what the proxy could not index" do
    assert MigrationGuides.problems(@file_text) == []
    assert MigrationGuides.problems("no guide") == ["the file holds no ##### migration guide"]
    assert MigrationGuides.problems(:nope) == ["the migration guides are not text"]

    assert MigrationGuides.problems("##### A\n\nDescription.\n\nBody.\n") ==
             ["a: no platform: line"]

    assert MigrationGuides.problems("##### A\n\nplatform: P\n\nBody.\n") == ["a: no description"]

    assert MigrationGuides.problems("##### A\n\nDescription.\nplatform: P\n") ==
             ["a: nothing after the description"]

    twice = "##### A\n\nD.\nplatform: P\n\nBody.\n\n##### A\n\nD.\nplatform: P\n\nBody.\n"
    assert MigrationGuides.problems(twice) == ["two guides share the slug a"]
  end

  test "use AlterneraProxy.Plugin refuses a file the proxy could not index" do
    path = Path.join(System.tmp_dir!(), "bad_guides_#{System.unique_integer([:positive])}.md")
    File.write!(path, "##### A\n\nD.\n\nBody.\n")
    on_exit(fn -> File.rm(path) end)

    assert_raise ArgumentError, ~r/migration_guides: .*a: no platform: line/, fn ->
      AlterneraProxy.Plugin.read_file!(path, :migration_guides)
    end
  end
end
