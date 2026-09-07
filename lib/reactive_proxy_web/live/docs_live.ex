defmodule ReactiveProxyWeb.DocsLive do
  @moduledoc """
  The in-app user guide at `/docs` and `/docs/:slug`.

  Pages come pre-rendered from `ReactiveProxyWeb.UserDocs` (compiled from
  `docs/user/*.md` at build time), so this LiveView only picks the page and
  lays it out: section navigation on the left, the page in the middle, its
  headings on the right.
  """
  use ReactiveProxyWeb, :live_view

  require Logger

  alias ReactiveProxyWeb.UserDocs

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:current_scope, socket.assigns[:current_user])
     |> assign(:sections, UserDocs.sections())
     |> assign(:page, nil)
     |> assign(:current_uri, "/docs")}
  end

  @impl true
  def handle_params(%{"slug" => slug}, _url, socket) do
    case UserDocs.fetch(slug) do
      {:ok, page} ->
        {:noreply, show_page(socket, page, ~p"/docs/#{page.slug}")}

      :error ->
        Logger.warning("Documentation page not found: #{inspect(slug)}")

        {:noreply,
         socket
         |> put_flash(:error, "No documentation page named #{inspect(slug)}")
         |> push_navigate(to: ~p"/docs")}
    end
  end

  def handle_params(_params, _url, socket) do
    case UserDocs.first() do
      # Only possible with an empty docs/user/; the template shows an empty state.
      nil -> {:noreply, assign(socket, page: nil, page_title: "Docs")}
      page -> {:noreply, show_page(socket, page, ~p"/docs")}
    end
  end

  defp show_page(socket, page, path) do
    socket
    |> assign(:page, page)
    |> assign(:page_title, page.title)
    |> assign(:current_uri, path)
  end
end
