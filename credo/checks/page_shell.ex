defmodule Alternera.Credo.Check.PageShell do
  use Credo.Check,
    id: "ALT0002",
    base_priority: :high,
    category: :design,
    param_defaults: [
      files: [~r{^lib/alternera_web/live/}],
      excluded: [
        # Outside the frame: a guest's pages, and what is shown before a
        # person is signed in or let on.
        ~r{^lib/alternera_web/live/guest_live},
        ~r{^lib/alternera_web/live/(sign_in|sign_in_link|setup|welcome|change_password)_live\.ex$},
        # An article of the user guide carries its own title.
        ~r{^lib/alternera_web/live/docs_live\.ex$}
      ]
    ],
    explanations: [
      check: """
      A page leaves its name, the way back and its width to the frame.

      `Layouts.app` draws every signed-in page. The page's name and what it
      belongs to go in its `:heading` slot with `<.page_heading title=…
      crumbs=…>` (`AlterneraWeb.Components.PageHeading`), the opening
      sentence in `:lede`, tabs in `:sections`, buttons in `:actions`. So a page
      has no `<h1>`, no breadcrumb of its own and no "Back to …" link, and
      it does not narrow itself with `max-w-6xl` or `max-w-7xl`.

      A template is read with the module that renders it: `x.html.heex` with
      `x.ex`, and one without a module of its own with its folder's.
      """,
      params: [
        files: "The sources the rule holds for, as regular expressions on the path.",
        excluded: "Sources among them that are left out, with their templates."
      ]
    ]

  @moduledoc false

  @rules [
    {~r/<h1\b/, "a page's name goes in the :heading slot, with <.page_heading>"},
    {~r/aria-label="Breadcrumb"/, "what a page belongs to is <.page_heading>'s crumbs"},
    {~r/^\s*((←|‹|&larr;)\s*)?Back to (all )?[A-Z]\w+\s*$/,
     "the way back is <.page_heading>'s crumbs"},
    {~r/\bmax-w-[67]xl\b/, "the frame sets a page's width"}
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

  # Credo reads no HEEx file, so each is read with its module.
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
