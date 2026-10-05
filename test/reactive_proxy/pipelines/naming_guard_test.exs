defmodule ReactiveProxy.Pipelines.NamingGuardTest do
  @moduledoc """
  Pipelines replaced routing rules without a compatibility layer, so the old
  names have no business in the code, the config, the front end or the user
  guide. A name that comes back is either a leftover of the rename or a new
  surface that copied an old one; both read as if routing rules still
  existed.

  The allow-list names each file that may still say an old name and why.
  """
  use ExUnit.Case, async: true

  @roots ~w(lib config assets/js docs/user)
  @extensions ~w(.ex .exs .heex .js .ts .md .json .css)

  @old_names ~w(
    routing_rule RoutingRule routing-rules rule_executions rule_version
    rule_overrides compiled_rules
  )

  # path => reason. Only the import refusal names the old shape: it has to
  # recognise a `routing_rule` document and a `rules/` archive entry to
  # refuse them with a message that says why.
  @allowed %{
    "lib/reactive_proxy/export_import/importer.ex" =>
      "refuses a `routing_rule` document by its resource_type",
    "lib/reactive_proxy/export_import/archive.ex" =>
      "flags an archive with a pre-pipelines `rules/` entry for the refusal",
    "docs/user/import-export.md" => "documents that refusal"
  }

  @root Path.expand("../../..", __DIR__)

  defp files do
    for root <- @roots,
        path <- Path.wildcard(Path.join([@root, root, "**", "*"])),
        Path.extname(path) in @extensions,
        File.regular?(path),
        do: Path.relative_to(path, @root)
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
