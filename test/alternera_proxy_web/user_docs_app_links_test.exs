defmodule AlterneraProxyWeb.UserDocsAppLinksTest do
  @moduledoc """
  Every `app:` link in the user guide points at a screen that exists.

  A page links into the application with `[text](app:/monitor?monitor_tab=http)`
  (see `docs/user/README.md`); the builder turns it into an in-app link and
  this test resolves each one against the router and the tab ids the target
  page accepts, the way `UserDocs.Help` checks help topics at compile time.
  A renamed route, a renamed tab or a link to a surface the guide
  deliberately leaves out (`UserDocs.Coverage.undocumented/0`) fails here.
  The route-and-tab table is `AlterneraProxyWeb.Assistant.AppLinks`, which
  also checks the links the assistant writes.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Assistant.AppLinks
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.{Builder, Coverage}

  @tenant_id Ecto.UUID.generate()

  # The app links of a compiled page, as the builder emits them.
  defp app_links(page) do
    for [_, href] <- Regex.scan(~r/<a href="([^"]*)" data-phx-link="redirect"/, page.html),
        do: String.replace(href, "&amp;", "&")
  end

  defp undocumented_pages, do: for({{:page, module}, _} <- Coverage.undocumented(), do: module)

  defp undocumented_tabs do
    for {{:tab, bar, id}, _} <- Coverage.undocumented(), do: {Path.basename(bar), id}
  end

  # Everything wrong with one app link, as messages; [] when it is fine. The
  # route and tab table is `AppLinks`, shared with the assistant's links; the
  # guide links to screens only, so no parameter beyond a tab's is allowed.
  defp problems(href) do
    case AppLinks.resolve(href, tenant_id: @tenant_id) do
      {:ok, %{module: module, query: query}} ->
        if module in undocumented_pages(),
          do: ["#{href} is #{inspect(module)}, which the guide deliberately leaves out"],
          else: AppLinks.query_problems(module, query) ++ undocumented_tab_problems(module, query)

      {:error, message} ->
        [message]
    end
  end

  defp undocumented_tab_problems(module, query) do
    for {bar, value} <- AppLinks.tab_selections(module, query),
        {bar, value} in undocumented_tabs(),
        do: "tab #{inspect(value)} of #{inspect(module)} is deliberately undocumented"
  end

  test "the checker accepts a real screen and rejects a wrong path, tab or parameter" do
    assert problems("/monitor?monitor_tab=http") == []
    assert problems("/tenants/{tenant}?tenants_tab=proxy") == []
    assert problems("/settings?settings_tab=api") == []
    assert problems("/pipelines/new/flow") == []

    assert [_] = problems("/nowhere")
    assert [_] = problems("/monitor?monitor_tab=htp")
    assert [_] = problems("/monitor?tab=http")
    assert [_] = problems("/import?monitor_tab=http")
    assert [_] = problems("/observatory")
    assert [_] = problems("/tests?tests_tab=probes")
    assert [_] = problems("/api/certificates/endpoint/download")
  end

  test "every app link in every page resolves to a documented screen and tab" do
    links = for page <- UserDocs.all(), href <- app_links(page), do: {page.slug, href}
    assert links != [], "the guide has no app: links at all"

    bad =
      for {slug, href} <- links, problem <- problems(href), do: "#{slug}: #{href} — #{problem}"

    assert bad == [], "broken app links:\n  " <> Enum.join(bad, "\n  ")
  end

  test "the tenant placeholder appears only where DocsLive resolves it" do
    for page <- UserDocs.all() do
      placeholders = length(String.split(page.html, Builder.tenant_placeholder())) - 1

      # `DocsLive.resolve_app_links/3` fills every `/tenants/{tenant}` in the
      # page, in links and in code alike (a resource page's REST paths), so
      # that is where the placeholder may stand.
      resolved =
        length(String.split(page.html, "/tenants/" <> Builder.tenant_placeholder())) - 1

      assert placeholders == resolved,
             "#{page.slug}: {tenant} outside a /tenants/ path (#{placeholders} vs #{resolved})"
    end
  end

  test "every written page links into the application" do
    # The reference pages are generated from the code and describe no screen.
    unlinked =
      for page <- UserDocs.all(), not page.generated, app_links(page) == [], do: page.slug

    assert unlinked == [], "pages without an app: link: #{inspect(unlinked)}"
  end
end
