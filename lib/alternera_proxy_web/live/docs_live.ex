defmodule AlterneraProxyWeb.DocsLive do
  @moduledoc """
  The in-app user guide at `/docs` and `/docs/:slug`.

  Pages come pre-rendered from `AlterneraProxyWeb.UserDocs` (compiled from
  `docs/user/*.md` at build time), so this LiveView only picks the page and
  lays it out: search and section navigation on the left, the page in the
  middle, its headings on the right. `?q=` carries a search so a result
  list can be shared.

  The one thing rendered per request is the page's links into the
  application (`app:` links in the Markdown, see `UserDocs.Builder`): a
  link to the tenant page carries a `{tenant}` placeholder that is filled
  with the reader's current tenant here, or unlinked when there is none,
  and a tenant chosen for this browser tab (`?tenant_id=`) is carried into
  every app link so the target opens on the same tenant, as the navbar
  does.

  Which rendering a reader gets is `UserDocs.edition/0`, taken at mount:
  the Free edition (`ALTERNERA_PROXY_PRO` not `true`) shows the pages
  without their gated sections, leaves the gated pages out of the
  navigation and the search, and sends a direct link to one back to
  `/docs` with a flash. The edition is a boot-time setting, so nothing here
  re-reads it.
  """
  use AlterneraProxyWeb, :live_view

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.{Builder, Page, Search}

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    edition = UserDocs.edition()

    {:ok,
     socket
     |> assign(:current_scope, socket.assigns[:current_user])
     |> assign(:edition, edition)
     |> assign(:sections, UserDocs.sections(edition))
     |> assign(:page, nil)
     |> assign(:app_version, UserDocs.app_version())
     |> assign(:query, "")
     |> assign(:results, nil)
     |> assign(:current_uri, "/docs")}
  end

  @impl true
  def handle_params(%{"slug" => slug} = params, _url, socket) do
    edition = socket.assigns.edition

    case UserDocs.fetch(slug) do
      {:ok, page} ->
        if Page.visible?(page, edition) do
          {:noreply,
           socket
           |> show_page(page, ~p"/docs/#{page.slug}")
           |> run_search(params["q"])}
        else
          Logger.info("Documentation page #{inspect(slug)} is not part of the Free edition")

          {:noreply,
           socket
           |> put_flash(
             :error,
             "The page #{inspect(page.title)} describes a feature this edition does not include"
           )
           |> push_navigate(to: ~p"/docs")}
        end

      :error ->
        Logger.warning("Documentation page not found: #{inspect(slug)}")

        {:noreply,
         socket
         |> put_flash(:error, "No documentation page named #{inspect(slug)}")
         |> push_navigate(to: ~p"/docs")}
    end
  end

  def handle_params(params, _url, socket) do
    case UserDocs.first(socket.assigns.edition) do
      # Only possible with an empty docs/user/; the template shows an empty state.
      nil ->
        {:noreply, assign(socket, page: nil, page_title: "Docs")}

      page ->
        {:noreply,
         socket
         |> show_page(page, ~p"/docs")
         |> run_search(params["q"])}
    end
  end

  @impl true
  def handle_event("search", %{"q" => query}, socket) do
    {:noreply, run_search(socket, query)}
  end

  # Enter in the search box opens the first result.
  def handle_event("open_first", %{"q" => query}, socket) do
    case Search.search(query, limit: 1, index: search_index(socket)) do
      [first | _] -> {:noreply, push_navigate(socket, to: result_path(first))}
      [] -> {:noreply, run_search(socket, query)}
    end
  end

  defp run_search(socket, nil), do: assign(socket, query: "", results: nil)

  defp run_search(socket, query) do
    query = String.trim(query)

    results =
      case query do
        "" -> nil
        query -> Search.search(query, index: search_index(socket))
      end

    assign(socket, query: query, results: results)
  end

  # A compile-time literal either way; the Free edition's leaves out what
  # that edition does not show.
  defp search_index(socket), do: UserDocs.search_index(socket.assigns.edition)

  defp show_page(socket, page, path) do
    tenant_id =
      socket.assigns[:current_tenant_id] || socket.assigns.current_user.current_tenant_id

    from_url? = socket.assigns[:tenant_from_url] == true
    edition = socket.assigns.edition

    socket
    |> assign(:page, page)
    |> assign(:page_html, resolve_app_links(Page.html(page, edition), tenant_id, from_url?))
    |> assign(:toc, Page.toc(page, edition))
    |> assign(:page_title, page.title)
    |> assign(:feature_enabled, page.licensed == nil or Licensing.feature_enabled?(page.licensed))
    |> assign(:current_uri, path)
  end

  # The builder emits every app link as `<a href="…" data-phx-link="redirect"
  # …>`, in that attribute order, which is what the patterns below key on.
  @app_link ~r/<a href="([^"]*)" data-phx-link="redirect"/
  @tenant_link ~r|<a href="/tenants/\{tenant\}[^"]*" data-phx-link="redirect"[^>]*>(.*?)</a>|s

  @doc """
  Fills the `{tenant}` placeholder of the page's tenant links with
  `tenant_id`, or unlinks them (keeping their text) when it is nil, and with
  `from_url?` adds `tenant_id` to every app link's query so a per-tab tenant
  follows the reader into the application.
  """
  @spec resolve_app_links(String.t(), String.t() | nil, boolean()) :: String.t()
  def resolve_app_links(html, nil, _from_url?),
    do: Regex.replace(@tenant_link, html, "\\1")

  def resolve_app_links(html, tenant_id, from_url?) do
    html =
      String.replace(html, "/tenants/" <> Builder.tenant_placeholder(), "/tenants/#{tenant_id}")

    if from_url? do
      Regex.replace(@app_link, html, fn _, href ->
        ~s(<a href="#{with_tenant_query(href, tenant_id)}" data-phx-link="redirect")
      end)
    else
      html
    end
  end

  # `href` is attribute-escaped in the compiled HTML (`&amp;` between query
  # pairs), so it is unescaped for parsing and escaped again on the way out.
  defp with_tenant_query(href, tenant_id) do
    uri = href |> String.replace("&amp;", "&") |> URI.parse()
    query = (uri.query && URI.decode_query(uri.query)) || %{}

    %{uri | query: URI.encode_query(Map.put(query, "tenant_id", tenant_id))}
    |> URI.to_string()
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
  end

  @doc "The in-app path of a search result."
  @spec result_path(Search.result()) :: String.t()
  def result_path(%{slug: slug, anchor: nil}), do: ~p"/docs/#{slug}"
  def result_path(%{slug: slug, anchor: anchor}), do: ~p"/docs/#{slug}" <> "#" <> anchor
end
