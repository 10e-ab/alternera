defmodule ReactiveProxyWeb.DocsLive do
  @moduledoc """
  The in-app user guide at `/docs` and `/docs/:slug`.

  Pages come pre-rendered from `ReactiveProxyWeb.UserDocs` (compiled from
  `docs/user/*.md` at build time), so this LiveView only picks the page and
  lays it out: search and section navigation on the left, the page in the
  middle, its headings on the right. `?q=` carries a search so a result
  list can be shared.
  """
  use ReactiveProxyWeb, :live_view

  require Logger

  alias ReactiveProxy.Licensing
  alias ReactiveProxyWeb.UserDocs
  alias ReactiveProxyWeb.UserDocs.Search

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:current_scope, socket.assigns[:current_user])
     |> assign(:sections, UserDocs.sections())
     |> assign(:page, nil)
     |> assign(:app_version, UserDocs.app_version())
     |> assign(:query, "")
     |> assign(:results, nil)
     |> assign(:current_uri, "/docs")}
  end

  @impl true
  def handle_params(%{"slug" => slug} = params, _url, socket) do
    case UserDocs.fetch(slug) do
      {:ok, page} ->
        {:noreply,
         socket
         |> show_page(page, ~p"/docs/#{page.slug}")
         |> run_search(params["q"])}

      :error ->
        Logger.warning("Documentation page not found: #{inspect(slug)}")

        {:noreply,
         socket
         |> put_flash(:error, "No documentation page named #{inspect(slug)}")
         |> push_navigate(to: ~p"/docs")}
    end
  end

  def handle_params(params, _url, socket) do
    case UserDocs.first() do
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
    case Search.search(query, limit: 1) do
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
        query -> Search.search(query)
      end

    assign(socket, query: query, results: results)
  end

  defp show_page(socket, page, path) do
    socket
    |> assign(:page, page)
    |> assign(:page_title, page.title)
    |> assign(:feature_enabled, page.licensed == nil or Licensing.feature_enabled?(page.licensed))
    |> assign(:current_uri, path)
  end

  @doc "The in-app path of a search result."
  @spec result_path(Search.result()) :: String.t()
  def result_path(%{slug: slug, anchor: nil}), do: ~p"/docs/#{slug}"
  def result_path(%{slug: slug, anchor: anchor}), do: ~p"/docs/#{slug}" <> "#" <> anchor
end
