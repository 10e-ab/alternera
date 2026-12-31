defmodule AlterneraWeb.Workbench.SearchItem do
  @moduledoc """
  A search as a Workbench item (`AlterneraWeb.Workbench.Item`): the Search
  page's own LiveView in a tab (`AlterneraWeb.SearchTabLive`), with its
  filters, columns, sorting and the rows it found.

  `new_key/3` is what Search's Open in Workbench asks for,
  `"search:new?<query>"`: the query of the page's address, `from`, the
  browser tab whose results it copies (`Search.ResultCache`, the user's own
  whatever `from` says), and `run` when the page's search is still running.
  Every request is a tab of its own, `"search:<uuid>"`, and the uuid is also
  where its results are cached while it is open.

  A reload or a named Workbench asks for the query and the tab's uuid, `as`
  (`storage_key/1`), so the tab has the key it had, which the Workbench knows
  its selected tabs by. The filters are kept, the rows are not, and nothing is
  searched until the user says so.

  The tab's state is `%{id, user_id, query, running?, dialog?}`; the nested
  view tells it its query, whether it searches and whether a dialog is open in
  it as they change. A tab drawn again, or in
  another pane, mounts that view again from the state, and a search cut
  short by it runs again.

  In a split, what is opened from a search goes to another pane
  (`WorkbenchLive`), and its row says so: `shown` is the keys the other
  panes draw.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  alias AlterneraWeb.Search.ResultCache
  alias AlterneraWeb.Search.Summary
  alias AlterneraWeb.Search.Targets
  alias AlterneraWeb.SearchTabLive
  alias AlterneraWeb.Workbench
  alias Plug.Conn.Query

  # Longer than any address a browser carries whole.
  @max_id_bytes 16_000

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "search"

  @doc """
  The key for the search at `uri` (`/search?…`), with the results browser tab
  `tab_id` holds for it; `running?` searches at once.
  """
  @spec new_key(String.t(), String.t() | nil, boolean()) :: String.t()
  def new_key(uri, tab_id, running?) do
    own =
      Enum.reject([{"from", tab_id}, {"run", running? && "true"}], fn {_key, value} ->
        value in [nil, false]
      end)

    query = uri |> URI.parse() |> Map.fetch!(:query) |> Summary.kept_query()

    "search:new?" <>
      Enum.join(Enum.reject([URI.encode_query(own), query], &(&1 == "")), "&")
  end

  @impl AlterneraWeb.Workbench.Item
  def valid_id?("new"), do: true
  def valid_id?("new?" <> _query = id), do: byte_size(id) <= @max_id_bytes
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  # Without a Workbench a search is its page.
  @impl AlterneraWeb.Workbench.Item
  def path("new?" <> query),
    do: {"/search", query |> Summary.kept_query() |> without_own() |> pairs()}

  def path(_id), do: {"/search", []}

  @impl AlterneraWeb.Workbench.Item
  def load("new" <> rest, %{current_user: user, tenant_id: tenant_id}) do
    asked = rest |> String.trim_leading("?") |> Summary.decode()
    query = rest |> String.trim_leading("?") |> Summary.kept_query() |> without_own()
    running? = asked["run"] == "true"

    id =
      case Ecto.UUID.cast(asked["as"]) do
        {:ok, kept} ->
          user |> ResultCache.key(tenant_id, kept) |> ResultCache.drop()
          kept

        :error ->
          Ecto.UUID.generate()
      end

    if not running?, do: copy_results(user, tenant_id, asked["from"], id, asked["search_type"])

    {:ok, %{id: id, user_id: user.id, query: query, running?: running?, dialog?: false}}
  end

  # An open tab, read again (an assistant wrote): `carry_over/2` keeps it.
  def load(id, %{current_user: user}),
    do: {:ok, %{id: id, user_id: user.id, query: "", running?: false, dialog?: false}}

  @impl AlterneraWeb.Workbench.Item
  def carry_over(state, _fresh), do: state

  @impl AlterneraWeb.Workbench.Item
  def key(%{id: id}), do: "search:" <> id

  @impl AlterneraWeb.Workbench.Item
  def storage_key(%{id: id, query: query}),
    do: "search:new?" <> Enum.join(Enum.reject(["as=" <> id, query], &(&1 == "")), "&")

  @impl AlterneraWeb.Workbench.Item
  def title(%{query: query}), do: Summary.title(query)

  @doc "The frame's heading: the kind of traffic; the filters are in the line under it."
  @impl AlterneraWeb.Workbench.Item
  def heading(%{query: query}), do: Summary.heading(query)

  @impl AlterneraWeb.Workbench.Item
  def handle_info({:search, query, running?, dialog?}, %{state: state}, _ctx) do
    effects = if query == state.query, do: [], else: [:persist]
    {:ok, %{state | query: query, running?: running?, dialog?: dialog?}, effects}
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  # A closed tab's rows go with it; one only out of sight keeps them.
  @impl AlterneraWeb.Workbench.Item
  def deactivate(%{key: key, state: state, tenant_id: tenant_id}, tabs) do
    if not Enum.any?(tabs, &(&1.key == key)),
      do: ResultCache.drop(ResultCache.key(%{id: state.user_id}, tenant_id, state.id))

    state
  end

  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @doc "The footer: the same search on the Search page."
  @impl AlterneraWeb.Workbench.Item
  def actions(assigns) do
    ~H"""
    <button
      type="button"
      id={Workbench.pane_id("workbench-search-show-on-page", @pane)}
      phx-click="show_on_search_page"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-magnifying-glass" class="w-4 h-4 mr-1.5" /> Show on Search page
    </button>
    """
  end

  defp copy_results(user, tenant_id, from, id, type) do
    type = type || Targets.default().id()

    with %{snapshots: %{^type => snapshot}} <-
           user |> ResultCache.key(tenant_id, from) |> ResultCache.fetch(),
         do: user |> ResultCache.key(tenant_id, id) |> ResultCache.put(type, snapshot)

    :ok
  end

  defp without_own(query), do: query |> Summary.decode() |> Map.drop(["from", "as"]) |> encode()

  defp encode(params), do: Query.encode(params)

  # A list filter is one pair per value, which a map would not hold.
  defp pairs(query), do: query |> URI.query_decoder() |> Enum.to_list()

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, pane: pane} = assigns

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:state, tab.state)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:shown, Enum.filter(assigns[:shown] || [], &(&1 =~ ~r/\A[\w:-]+\z/)))

    # Once per pane: a new session would be a new view, and the query changes
    # with every filter.
    if socket.assigns[:pane] == pane,
      do: {:ok, socket},
      else: {:ok, socket |> assign(:pane, pane) |> assign_view()}
  end

  defp assign_view(%{assigns: %{pane: pane, key: key, state: state} = assigns} = socket) do
    socket
    |> assign(:view_id, Workbench.dom_prefix(pane) <> "search-view-" <> state.id)
    |> assign(:session, %{
      "key" => key,
      "tenant_id" => assigns.tenant_id,
      "query" => state.query,
      "run" => state.running?,
      "cache_tab_id" => state.id,
      "dom_prefix" => Workbench.dom_prefix(pane)
    })
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div
      id={Workbench.item_dom_id(@key, @pane)}
      data-workbench-item={@key}
      data-place-private
      class="text-sm"
    >
      <%!-- The rows are a stream in a view of their own, which is not told
           what the other panes show: a rule turns their Open into Shown
           (`Search.RowOpen`). --%>
      <style :if={@shown != []}>
        <%= for key <- @shown do %>
          #<%= Workbench.item_dom_id(@key, @pane) %> [data-row-open="<%= key %>"] { --row-open: none; --row-shown: inline; }
        <% end %>
      </style>
      {live_render(@socket, SearchTabLive, id: @view_id, session: @session)}
    </div>
    """
  end

  # The page behind becomes this search, in the tab's tenant, and the
  # Workbench minimises so it shows.
  @impl Phoenix.LiveComponent
  def handle_event("show_on_search_page", _params, socket) do
    %{state: state, tenant_id: tenant_id} = socket.assigns
    query = state.query |> Summary.decode() |> Map.put("tenant_id", tenant_id) |> encode()
    {:noreply, Workbench.navigate(socket, "/search?" <> query, true)}
  end
end
