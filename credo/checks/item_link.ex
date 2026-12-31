defmodule Alternera.Credo.Check.ItemLink do
  use Credo.Check,
    id: "ALT0003",
    base_priority: :high,
    category: :design,
    param_defaults: [
      files: [~r{^lib/alternera_web/}],
      excluded: [
        # The component, and a page's button that opens its own item as a tab.
        ~r{^lib/alternera_web/components/item_link\.ex$},
        ~r{^lib/alternera_web/live/item_live\.ex$},
        # What `open_or_queue/3` is made of.
        ~r{^lib/alternera_web/workbench\.ex$}
      ]
    ],
    explanations: [
      check: """
      A Workbench item is opened in one way, so that where it opens is
      decided in one place.

      A link or a button is `<.item_link item={key}>`
      (`AlterneraWeb.Components.ItemLink`), which also holds the item's
      address; a link another component draws takes `ItemLink.open_attrs/1`
      and `Workbench.item_path/2`. The server opens one with
      `Workbench.open_or_queue/3`. `Workbench.open/3`, which refuses
      when no Workbench is up, is for a caller that has a message for the tab
      it opens (`Workbench.send_item/3`), and says so with a Credo comment.
      """,
      params: [
        files: "The sources the rule holds for, as regular expressions on the path.",
        excluded: "Sources among them that are left out."
      ]
    ]

  @moduledoc false

  @rules [
    {~r/data-workbench-open"?\s*[=:]/, "a link to an item is <.item_link item={key}>"},
    {~r/\bWorkbench\.open\(/, "the server opens an item with Workbench.open_or_queue/3"}
  ]

  @impl Credo.Check
  def run(%SourceFile{} = source_file, params) do
    path = Path.relative_to_cwd(source_file.filename)
    files = Params.get(params, :files, __MODULE__)
    excluded = Params.get(params, :excluded, __MODULE__)

    if Enum.any?(files, &Regex.match?(&1, path)) and
         not Enum.any?(excluded, &Regex.match?(&1, path)) do
      issue_meta = IssueMeta.for(source_file, params)

      own = issues(SourceFile.source(source_file), nil, issue_meta)
      own ++ Enum.flat_map(templates(path), &issues(File.read!(&1), &1, issue_meta))
    else
      []
    end
  end

  # Credo reads no HEEx file: `x.html.heex` is read with `x.ex`, and one
  # without a module of its own with its folder's.
  defp templates(path) do
    base = Path.rootname(path)

    in_folder =
      for template <- Path.wildcard(base <> "/*.html.heex"),
          not File.exists?(String.replace_suffix(template, ".html.heex", ".ex")),
          do: template

    Enum.filter([base <> ".html.heex"], &File.exists?/1) ++ in_folder
  end

  defp issues(text, template, issue_meta) do
    for {line, number} <- text |> String.split("\n") |> Enum.with_index(1),
        not String.starts_with?(String.trim_leading(line), ["#", "<%!--"]),
        {pattern, why} <- @rules,
        [trigger | _] <- [Regex.run(pattern, line)] do
      format_issue(issue_meta,
        message: if(template, do: "#{template}:#{number}: #{why}.", else: "#{why}."),
        trigger: if(template, do: Issue.no_trigger(), else: trigger),
        line_no: if(template, do: 1, else: number)
      )
    end
  end
end
