defmodule ReactiveProxyWeb.UserDocsAppLinksTest do
  @moduledoc """
  Every `app:` link in the user guide points at a screen that exists.

  A page links into the application with `[text](app:/monitor?monitor_tab=http)`
  (see `docs/user/README.md`); the builder turns it into an in-app link and
  this test resolves each one against the router and the tab ids the target
  page accepts, the way `UserDocs.Help` checks help topics at compile time.
  A renamed route, a renamed tab or a link to a surface the guide
  deliberately leaves out (`UserDocs.Coverage.undocumented/0`) fails here.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.UserDocs
  alias ReactiveProxyWeb.UserDocs.{Builder, Coverage}

  @web "lib/reactive_proxy_web/live/"
  @router ReactiveProxyWeb.Router
  @tenant_id Ecto.UUID.generate()

  # The query parameter(s) that select a tab on each LiveView, and where
  # their ids come from: the `<:tab id="…">` literals of the page's template
  # (as the coverage test reads them), `SettingsLive.tabs/0`, or the two
  # modes `SearchLive` reads from `search_tab`. A page with more than one
  # selector (Search: the traffic type strip and the Simple/Advanced mode)
  # lists them all; a link may carry any of them.
  @tab_params %{
    ReactiveProxyWeb.ProxyMonitorLive =>
      {"monitor_tab", {:template, "proxy_monitor_live.html.heex"}},
    ReactiveProxyWeb.AdminLive => {"admin_tab", {:template, "admin_live.html.heex"}},
    ReactiveProxyWeb.TenantShowLive => {"tenants_tab", {:template, "tenant_show_live.html.heex"}},
    ReactiveProxyWeb.TestsLive => {"tests_tab", {:template, "tests_live.html.heex"}},
    ReactiveProxyWeb.RoutingRulesLive.Index =>
      {"rules_tab", {:template, "routing_rules_live/index.html.heex"}},
    ReactiveProxyWeb.SettingsLive => {"settings_tab", {:settings, nil}},
    ReactiveProxyWeb.SearchLive => [
      {"search_tab", {:ids, ~w(simple advanced)}},
      {"search_type", {:template, "search_live.html.heex"}}
    ]
  }

  # The app links of a compiled page, as the builder emits them.
  defp app_links(page) do
    for [_, href] <- Regex.scan(~r/<a href="([^"]*)" data-phx-link="redirect"/, page.html),
        do: String.replace(href, "&amp;", "&")
  end

  defp tab_ids({:template, template}) do
    source = File.read!(@web <> template)
    for [_, id] <- Regex.scan(~r/<:tab\b[^>]*?\bid="([a-z_]+)"/s, source), do: id
  end

  defp tab_ids({:settings, _}), do: Enum.map(ReactiveProxyWeb.SettingsLive.tabs(), & &1.id)
  defp tab_ids({:ids, ids}), do: ids

  defp undocumented_pages, do: for({{:page, module}, _} <- Coverage.undocumented(), do: module)

  defp undocumented_tabs do
    for {{:tab, bar, id}, _} <- Coverage.undocumented(), do: {Path.basename(bar), id}
  end

  # Everything wrong with one app link, as messages; [] when it is fine.
  defp problems(href) do
    uri = URI.parse(href)
    path = String.replace(uri.path || "", Builder.tenant_placeholder(), @tenant_id)
    query = if uri.query, do: URI.query_decoder(uri.query) |> Enum.to_list(), else: []

    case Phoenix.Router.route_info(@router, "GET", path, "localhost") do
      %{phoenix_live_view: live} when is_tuple(live) ->
        module = elem(live, 0)

        if module in undocumented_pages(),
          do: ["#{path} is #{inspect(module)}, which the guide deliberately leaves out"],
          else: query_problems(module, query)

      %{} ->
        ["#{path} is not a LiveView route"]

      :error ->
        ["#{path} is not a route"]
    end
  end

  defp query_problems(module, query) do
    case Map.fetch(@tab_params, module) do
      {:ok, selectors} ->
        selectors = List.wrap(selectors)
        params = Enum.map(selectors, fn {param, _source} -> param end)

        Enum.flat_map(query, fn {key, value} ->
          case List.keyfind(selectors, key, 0) do
            {^key, source} ->
              ids = tab_ids(source)
              bar = template_basename(source)

              cond do
                value not in ids ->
                  ["#{inspect(module)} has no tab #{inspect(value)} (has #{inspect(ids)})"]

                {bar, value} in undocumented_tabs() ->
                  ["tab #{inspect(value)} of #{inspect(module)} is deliberately undocumented"]

                true ->
                  []
              end

            nil ->
              ["#{inspect(module)} selects its tab with #{Enum.join(params, " or ")}, not #{key}"]
          end
        end)

      :error ->
        for {key, _} <- query, do: "#{inspect(module)} takes no #{key} parameter from a link"
    end
  end

  defp template_basename({:template, template}), do: Path.basename(template)
  defp template_basename(_), do: nil

  test "the checker accepts a real screen and rejects a wrong path, tab or parameter" do
    assert problems("/monitor?monitor_tab=http") == []
    assert problems("/tenants/{tenant}?tenants_tab=proxy") == []
    assert problems("/settings?settings_tab=api") == []
    assert problems("/routing-rules/new") == []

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

      in_links =
        page
        |> app_links()
        |> Enum.count(&String.contains?(&1, "/tenants/" <> Builder.tenant_placeholder()))

      assert placeholders == in_links,
             "#{page.slug}: {tenant} outside a tenant app link (#{placeholders} vs #{in_links})"
    end
  end

  test "every written page links into the application" do
    # The reference pages are generated from the code and describe no screen.
    unlinked =
      for page <- UserDocs.all(), not page.generated, app_links(page) == [], do: page.slug

    assert unlinked == [], "pages without an app: link: #{inspect(unlinked)}"
  end
end
