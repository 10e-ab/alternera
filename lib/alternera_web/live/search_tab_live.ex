defmodule AlterneraWeb.SearchTabLive do
  @moduledoc """
  A search in a tab of the Workbench: `AlterneraWeb.SearchLive` itself,
  nested in the item that draws the tab (`AlterneraWeb.Workbench.SearchItem`).

  Every callback is `SearchLive`'s. What differs is the address. A page
  keeps its search in the URL and reads it back in `handle_params/3`; a
  nested LiveView has neither, so `SearchLive.patch_url/2` leaves the
  address it would have gone to in `:pending_patch`, and `settle/1` hands it
  to `SearchLive.handle_params/3` once the callback is done, as LiveView
  does after a patch. The Workbench is told the new query
  (`{:workbench_item, key, {:search, query, running?, dialog?}}`), which names
  the tab and is what a reload keeps, and whether a dialog is open here, which
  then has Escape to itself.

  The results are the browser tab's `Search.ResultCache` entries under the
  item's own id, so a tab selected again shows its rows without a new
  search. Nothing runs by itself: only `run`, for a search that was running
  when it was opened or left.

  The template draws the filters as one line in a tab
  (`Search.TabComponents.tab_summary/1`), with the form behind Change filters
  (`:filters_open?`).
  """

  use AlterneraWeb, :live_view

  require Logger

  alias AlterneraWeb.Live.Hooks.SaveExecutionTestHook
  alias AlterneraWeb.LiveUserAuth
  alias AlterneraWeb.Search.Summary
  alias AlterneraWeb.SearchLive

  # A patch may ask for another (a search with a derived range does); more
  # than this many in a row is a loop.
  @max_patches 20

  on_mount {AlterneraWeb.LiveSessionAuth, :default}

  # What the page's frame (`Layouts.app`) takes and a tab has no use for.
  @frame_assigns [
    user_tenants: [],
    default_tenant_id: nil,
    static_changed?: false,
    persistent_notifications: []
  ]

  @impl true
  def mount(_params, session, socket) do
    user = socket.assigns[:current_user]

    with %{} <- user,
         {:ok, tenant} <-
           LiveUserAuth.resolve_tenant_from_params(%{"tenant_id" => session["tenant_id"]}, user) do
      params = Summary.decode(session["query"])
      params = if session["run"], do: Map.put(params, "run", "true"), else: params

      socket =
        socket
        |> assign(@frame_assigns)
        |> assign(
          ready?: true,
          in_tab?: true,
          dom_prefix: session["dom_prefix"],
          item_key: session["key"],
          browser_tab_id: session["cache_tab_id"],
          filters_open?: false,
          pending_patch: nil,
          reported: nil,
          current_tenant: tenant,
          current_user: %{user | current_tenant: tenant, current_tenant_id: tenant.id}
        )
        |> SaveExecutionTestHook.attach()

      {:ok, socket} = SearchLive.mount(params, session, socket)
      {:noreply, socket} = params |> SearchLive.handle_params("/search", socket) |> settle()
      {:ok, socket, layout: false}
    else
      refused ->
        Logger.warning("[SearchTabLive] Not searching in a tab: #{inspect(refused)}")
        {:ok, assign(socket, :ready?, false), layout: false}
    end
  end

  @impl true
  def render(%{ready?: false} = assigns) do
    ~H"""
    <.callout kind={:error} title="This search cannot be shown">
      You are signed out, or no longer have access to its tenant.
    </.callout>
    """
  end

  def render(assigns), do: SearchLive.render(assigns)

  @impl true
  def handle_event("toggle_tab_filters", _params, socket),
    do: {:noreply, update(socket, :filters_open?, &(not &1))}

  def handle_event("search_tab", _params, socket) do
    message =
      if socket.assigns.search_mode == "advanced", do: :advanced_search, else: :simple_search

    handle_info(message, socket)
  end

  def handle_event(event, params, socket),
    do: event |> SearchLive.handle_event(params, socket) |> settle()

  # The form's own header folds it away on the page; here that is Hide filters.
  @impl true
  def handle_info(message, socket)
      when message in [:toggle_simple_search, :toggle_advanced_search],
      do: {:noreply, assign(socket, :filters_open?, false)}

  # Searching hides the form: the results are what was asked for. It stays
  # while a filter is wrong, with the error on it.
  def handle_info(message, socket) when message in [:simple_search, :advanced_search] do
    socket = assign(socket, :filters_open?, socket.assigns.filter_errors != %{})
    message |> SearchLive.handle_info(socket) |> settle()
  end

  def handle_info(message, socket),
    do: message |> SearchLive.handle_info(socket) |> settle()

  @impl true
  def terminate(reason, %{assigns: %{ready?: true}} = socket),
    do: SearchLive.terminate(reason, socket)

  def terminate(_reason, _socket), do: :ok

  defp settle({:noreply, socket}), do: {:noreply, socket |> follow_patches(0) |> report()}

  defp follow_patches(%{assigns: %{pending_patch: nil}} = socket, _count), do: socket

  defp follow_patches(socket, @max_patches) do
    Logger.error(
      "[SearchTabLive] Stopped after #{@max_patches} patches in a row, at " <>
        inspect(socket.assigns.pending_patch)
    )

    assign(socket, :pending_patch, nil)
  end

  defp follow_patches(%{assigns: %{pending_patch: to}} = socket, count) do
    {:noreply, socket} =
      to
      |> URI.parse()
      |> Map.fetch!(:query)
      |> Summary.decode()
      |> SearchLive.handle_params(to, assign(socket, :pending_patch, nil))

    follow_patches(socket, count + 1)
  end

  # Save Search and Load Search are drawn in the advanced form.
  defp dialog?(assigns) do
    form? = assigns.filters_open? and assigns.search_mode == "advanced"

    assigns.show_columns_modal or assigns.pipeline_test_owner_choice != nil or
      (form? and (assigns.show_save_dialog or assigns.show_load_dialog))
  end

  defp report(socket) do
    %{current_uri: uri, search_loading: searching?, timeline_loading: counting?} = socket.assigns
    query = uri |> URI.parse() |> Map.fetch!(:query) |> Summary.kept_query()
    report = {:search, query, searching? or counting?, dialog?(socket.assigns)}

    if report == socket.assigns.reported do
      socket
    else
      send(socket.parent_pid, {:workbench_item, socket.assigns.item_key, report})
      assign(socket, :reported, report)
    end
  end
end
