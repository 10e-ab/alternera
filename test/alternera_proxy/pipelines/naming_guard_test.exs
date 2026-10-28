defmodule AlterneraProxy.Pipelines.NamingGuardTest do
  @moduledoc """
  Pipelines replaced routing rules without a compatibility layer, so the old
  names have no business in the code, the config, the front end or the user
  guide, nor in the tests and system tests that exercise them. A name that
  comes back is either a leftover of the rename or a new surface that copied
  an old one; both read as if routing rules still existed.

  The allow-list names each file that may still say an old name and why.
  """
  use ExUnit.Case, async: true

  @roots ~w(lib config assets/js docs/user test system_test)
  @extensions ~w(.ex .exs .heex .js .ts .md .json .css)

  # Generated, git-ignored run output: what a past run printed, not code.
  @skipped_dirs ~w(system_test/reports)

  @old_names ~w(
    routing_rule RoutingRule routing-rules rule_executions rule_version
    rule_overrides compiled_rules
  )

  # path => reason. In the application only the import refusal names the old
  # shape: it has to recognise a `routing_rule` document and a `rules/`
  # archive entry to refuse them with a message that says why. The tests on
  # the list assert that an old name is refused or gone.
  @allowed %{
    "lib/alternera_proxy/export_import/importer.ex" =>
      "refuses a `routing_rule` document by its resource_type",
    "lib/alternera_proxy/export_import/archive.ex" =>
      "flags an archive with a pre-pipelines `rules/` entry for the refusal",
    "docs/user/import-export.md" => "documents that refusal",
    "test/alternera_proxy/pipelines/naming_guard_test.exs" => "lists the old names it looks for",
    "test/alternera_proxy/export_import/old_shape_refusal_test.exs" =>
      "feeds the importer a `routing_rule` document and a `rules/` archive to see them refused",
    "test/alternera_proxy/licensing_test.exs" =>
      "asserts the retired `compiled_rules` and `rule_overrides` feature keys grant nothing",
    "test/unit/mcp/pipelines_tools_test.exs" =>
      "asserts the retired rule tools (`list_rule_executions`, ...) are not registered",
    "system_test/PLAN.md" => "historical plan log naming a function as it was then"
  }

  @root Path.expand("../../..", __DIR__)

  defp files do
    for root <- @roots,
        path <- Path.wildcard(Path.join([@root, root, "**", "*"])),
        Path.extname(path) in @extensions,
        File.regular?(path),
        relative = Path.relative_to(path, @root),
        not Enum.any?(@skipped_dirs, &String.starts_with?(relative, &1 <> "/")),
        do: relative
  end

  test "no old routing-rule name is left outside the allow-list" do
    pattern = ~r/#{Enum.map_join(@old_names, "|", &Regex.escape/1)}/

    hits =
      for path <- files(),
          not Map.has_key?(@allowed, path),
          {line, number} <-
            @root |> Path.join(path) |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(pattern, line),
          do: "#{path}:#{number}: #{String.trim(line)}"

    assert hits == [], "old routing-rule names found:\n" <> Enum.join(hits, "\n")
  end

  test "every allow-listed file still exists and still needs its entry" do
    pattern = ~r/#{Enum.map_join(@old_names, "|", &Regex.escape/1)}/

    for {path, reason} <- @allowed do
      full = Path.join(@root, path)
      assert File.regular?(full), "#{path} is allow-listed (#{reason}) but does not exist"

      assert Regex.match?(pattern, File.read!(full)),
             "#{path} is allow-listed (#{reason}) but no longer says an old name; remove the entry"
    end
  end
end
