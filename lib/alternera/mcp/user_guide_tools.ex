defmodule Alternera.Mcp.UserGuideTools do
  @moduledoc """
  The in-app user guide over MCP: `list_user_docs`, `get_user_doc` and
  `search_user_docs`, so an MCP client, and the assistant in the sidebar,
  can answer "how do I…" from the guide instead of guessing.

  The guide is `AlterneraWeb.UserDocs`, compiled from `docs/user/*.md`
  and the generated reference pages, read through `Alternera.UserGuide`. These tools return what `/docs` shows
  this installation (`UserDocs.edition/0`): in the licensable edition every
  page and section, with the gated ones marked (`licensed` on a page,
  `gated` on a section); in the Free edition the gated pages and sections
  are not there at all, and a slug or section of one is answered as
  unknown, as `/docs` answers it.

  A page comes back as its Markdown (`AlterneraWeb.UserDocs.Page.chunks/2`),
  as written, with two kinds of link:

    * `[text](other-page.md#anchor)` — another page of the guide: read it
      with `get_user_doc` (slug `other-page`, section `anchor`).
    * `[text](app:/monitor?monitor_tab=http)` — a screen of the
      application; the assistant sidebar turns such a link into a live
      link where it allows that screen (`AlterneraWeb.Assistant.AppLinks`).
      The `{tenant}` placeholder is filled with the caller's tenant.

  A long page (the Pipelines page is ~170 KB) is cut at `@page_chars`, a
  section asked for at `@max_chars`: whole
  sections are returned while they fit, and `omitted_sections` names the
  rest to ask for one by one. A first section longer than that on its own
  is clipped: `clipped` says which and where the rest starts, and the
  `offset` argument reads on from there.

  "Group" is a part of the guide ("Traffic control", the `section:` of a
  page's front matter); "section" is always a heading and what follows it.

  Nothing here reads tenant data, so every tenant role may call the tools
  and `Alternera.Assistant.ToolScope` offers them at every data-access
  level.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Mcp.ErrorLog
  alias Alternera.UserGuide

  # About 10k tokens: the largest h2 of the Pipelines page is 42 KB, so
  # asking for one h2 mostly fits, and a whole long page never floods the
  # caller's context.
  @max_chars 40_000
  # A whole page is asked for to see what it holds: its introduction and the
  # first sections, then the anchors of the rest. A page read whole was
  # mostly text the question did not need.
  @page_chars 8_000
  @separator "\n\n"
  @clip_marker "\n\n…"
  @default_search_limit 10
  @max_search_limit 30

  actions do
    action :list_user_docs, :map do
      description """
      List the pages of the user guide: slug, title, guide group and a one-line summary.
      """

      argument :group, :string,
        description:
          "Only the pages of this guide group, e.g. \"Traffic control\" (case does not matter)."

      run fn input, _context -> list(input.arguments[:group]) end
    end

    action :get_user_doc, :map do
      description """
      Read one page of the user guide as Markdown, or one heading's section of it.
      """

      argument :slug, :string,
        allow_nil?: false,
        description: "The page's slug, from list_user_docs or search_user_docs."

      argument :section, :string,
        description:
          "One heading's section only: its anchor (\"streaming-the-body\") or its text. " <>
            "An h2 includes the h3s under it."

      argument :offset, :integer,
        default: 0,
        constraints: [min: 0],
        description:
          "Start this many characters into the first section of the answer (the section asked " <>
            "for, or the page's introduction): clipped.next_offset of the previous answer."

      run fn input, context ->
        get(
          input.arguments.slug,
          input.arguments[:section],
          input.arguments[:offset] || 0,
          context.tenant
        )
      end
    end

    action :search_user_docs, :map do
      description """
      Search the user guide: the pages and headings that best match the query, with a snippet.
      """

      argument :query, :string,
        allow_nil?: false,
        description: "Words to look for; a word also matches longer words it starts."

      argument :limit, :integer,
        default: @default_search_limit,
        constraints: [min: 1, max: @max_search_limit],
        description: "At most this many results (default #{@default_search_limit})."

      run fn input, _context ->
        search(input.arguments.query, input.arguments[:limit] || @default_search_limit)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The guide is the same for everyone in the installation: any role.
    policy always() do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # ── list ────────────────────────────────────────────────────────────

  # `UserDocs.sections/1` calls the groups sections, as the front matter does.
  defp list(group) do
    edition = UserGuide.edition()
    groups = UserGuide.sections(edition)
    names = Enum.map(groups, &elem(&1, 0))

    selected =
      case group do
        nil -> {:ok, groups}
        name -> find_group(groups, name)
      end

    case selected do
      {:ok, selected} ->
        pages = for {_name, pages} <- selected, page <- pages, do: page_summary(page)
        {:ok, %{edition: to_string(edition), groups: names, pages: pages}}

      :error ->
        message =
          "the user guide has no group #{inspect(group)}; its groups are " <>
            Enum.map_join(names, ", ", &inspect/1)

        ErrorLog.log("list user docs", message)
        {:error, message}
    end
  end

  defp find_group(groups, name) do
    wanted = name |> String.trim() |> String.downcase()

    case Enum.filter(groups, fn {group, _pages} -> String.downcase(group) == wanted end) do
      [] -> :error
      found -> {:ok, found}
    end
  end

  defp page_summary(%{slug: _} = page) do
    %{
      slug: page.slug,
      title: page.title,
      group: page.section,
      summary: page.summary,
      licensed: page.licensed && to_string(page.licensed),
      generated: page.generated,
      url: "/docs/#{page.slug}"
    }
  end

  # ── get ─────────────────────────────────────────────────────────────

  defp get(slug, section, offset, tenant_id) do
    edition = UserGuide.edition()

    with {:ok, page} <- fetch_page(slug, edition),
         chunks = UserGuide.chunks(page, edition),
         {:ok, scope} <- scope(page, chunks, section),
         # Filled in before the cut, so the cap and the offsets count the
         # text that is returned; an empty introduction is no chunk at all.
         filled =
           for(
             chunk <- scope,
             chunk.markdown != "",
             do: %{chunk | markdown: fill_tenant(chunk.markdown, tenant_id)}
           ),
         {:ok, fitted} <- fit(filled, offset, if(section, do: @max_chars, else: @page_chars)) do
      {:ok,
       page
       |> page_summary()
       |> Map.merge(%{
         section_anchor: section && hd(scope).anchor,
         headings: Enum.map(headed(scope), &heading/1),
         markdown: Enum.map_join(fitted.included, @separator, & &1.markdown),
         truncated: fitted.clipped != nil or fitted.omitted != [],
         clipped: fitted.clipped,
         omitted_sections: Enum.map(headed(fitted.omitted), & &1.anchor)
       })}
    else
      {:error, message} ->
        ErrorLog.log("get user doc #{inspect(slug)}", message)
        {:error, message}
    end
  end

  defp fetch_page(slug, edition) do
    with {:ok, page} <- UserGuide.fetch(slug),
         true <- UserGuide.visible?(page, edition) do
      {:ok, page}
    else
      _ -> {:error, "the user guide has no page #{inspect(slug)}; list_user_docs lists them"}
    end
  end

  # The whole page, or the chunk whose anchor the section names plus the
  # deeper chunks under it (an h2 takes its h3s).
  defp scope(_page, chunks, nil), do: {:ok, chunks}

  # The section as an anchor, or as heading text: copied from the Markdown
  # it may still carry the `##` and the ` [pro]` marker, which the anchor
  # leaves out.
  defp scope(page, chunks, section) do
    anchor =
      section
      |> String.trim()
      |> String.trim_leading("#")
      |> String.replace(~r/\s*\[pro\]\s*\z/i, "")
      |> UserGuide.slugify()

    case Enum.split_while(chunks, &(&1.anchor != anchor)) do
      {_before, [%{level: level} = first | rest]} ->
        {:ok, [first | Enum.take_while(rest, &(&1.level > level))]}

      {_all, []} ->
        {:error,
         "page #{inspect(page.slug)} has no section #{inspect(section)}; " <>
           "get_user_doc without a section lists its headings"}
    end
  end

  @doc false
  # Whole chunks while the answer, separators and clip marker included,
  # stays within `max` characters. The first chunk starts `offset`
  # characters in, and is clipped when what is left of it does not fit on
  # its own, so an answer is never empty: `clipped` then names it, how much
  # was left out and the offset that reads on. Only the first chunk is ever
  # clipped; a later one that does not fit is omitted whole, and asking for
  # it makes it the first.
  @spec fit([UserGuide.chunk()], non_neg_integer(), pos_integer()) ::
          {:ok,
           %{included: [UserGuide.chunk()], omitted: [UserGuide.chunk()], clipped: map() | nil}}
          | {:error, String.t()}
  def fit(chunks, offset, max \\ @max_chars)

  def fit([], 0, _max), do: {:ok, %{included: [], omitted: [], clipped: nil}}
  def fit([], offset, _max), do: {:error, "offset #{offset} is past the end of the page"}

  def fit([first | rest], offset, max) do
    length = String.length(first.markdown)
    room = max - String.length(@clip_marker)

    cond do
      offset > 0 and offset >= length ->
        {:error, "offset #{offset} is past the end of #{describe(first)} (#{length} characters)"}

      length - offset > max ->
        clipped = %{
          anchor: first.anchor,
          offset: offset,
          omitted_chars: length - offset - room,
          next_offset: offset + room
        }

        text = String.slice(first.markdown, offset, room) <> @clip_marker
        {:ok, %{included: [%{first | markdown: text}], omitted: rest, clipped: clipped}}

      true ->
        first = %{first | markdown: String.slice(first.markdown, offset, length)}
        {included, omitted} = fit_whole(first, rest, max)
        {:ok, %{included: included, omitted: omitted, clipped: nil}}
    end
  end

  defp fit_whole(first, rest, max) do
    {included, omitted, _size} =
      Enum.reduce(rest, {[first], [], String.length(first.markdown)}, fn
        chunk, {included, [], size} ->
          size = size + String.length(@separator) + String.length(chunk.markdown)

          if size <= max,
            do: {[chunk | included], [], size},
            else: {included, [chunk], size}

        chunk, {included, omitted, size} ->
          {included, [chunk | omitted], size}
      end)

    {Enum.reverse(included), Enum.reverse(omitted)}
  end

  defp describe(%{anchor: nil}), do: "the page's introduction"
  defp describe(%{anchor: anchor}), do: "section " <> inspect(anchor)

  defp headed(chunks), do: Enum.reject(chunks, &is_nil(&1.anchor))

  defp heading(chunk),
    do: %{anchor: chunk.anchor, heading: chunk.heading, level: chunk.level, gated: chunk.gated?}

  defp fill_tenant(markdown, tenant_id) when is_binary(tenant_id),
    do:
      String.replace(
        markdown,
        "app:/tenants/" <> UserGuide.tenant_placeholder(),
        "app:/tenants/#{tenant_id}"
      )

  defp fill_tenant(markdown, _tenant_id), do: markdown

  # ── search ──────────────────────────────────────────────────────────

  defp search(query, limit) do
    index = UserGuide.search_index(UserGuide.edition())
    gated_pages = UserGuide.gated_slugs()

    results =
      for result <- UserGuide.search(query, limit: limit, index: index) do
        %{
          slug: result.slug,
          title: result.title,
          section_anchor: result.anchor,
          heading: result.heading,
          snippet: result.snippet,
          gated: result.pro? or result.slug in gated_pages
        }
      end

    {:ok, %{query: query, results: results}}
  end
end
