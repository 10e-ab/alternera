defmodule AlterneraWeb.ProxyMonitor.Shared.Offline do
  @moduledoc """
  The monitor's tabs while the database is away, with the installation's
  Database offline mode on: the rows that come on the live stream are shown,
  and nothing is read.

  A tab's load goes through `load/5`. While the database is away the load is
  not run, and the rows on screen stay, unless the filters were changed: then
  the list starts over empty, with what passes from now on. Turning the page is
  refused. What a tab reads beside its list (statistics, the details of a row)
  asks `away?/0` itself.

  When the database is back the LiveView has the tab on screen read its page
  again (`ProxyMonitorLive.database_health_changed/1`).
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_event: 3, put_private: 3, stream: 4]

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.NotificationHelpers

  @typedoc """
  What a tab calls its list: the `stream`, the assign that holds its `page`, and
  what other assigns are when the list is `empty`.
  """
  @type rows :: %{stream: atom(), page: atom(), empty: keyword()}

  @doc "Whether the database is not to be asked now."
  @spec away?() :: boolean()
  def away?, do: SignInCopy.loaded?() and not DatabaseHealth.readable?()

  @doc """
  `read.(socket)`, or the tab as it is without a read. `filters` and `page` are
  what the load is for. The assign `:left_out` says which of them it was.
  """
  @spec load(socket, rows(), term(), pos_integer(), (socket -> socket)) :: socket
        when socket: Phoenix.LiveView.Socket.t()
  def load(socket, list, filters, page, read) do
    if away?() do
      leave_out(socket, list, filters, page)
    else
      socket |> reads(filters, page) |> read.()
    end
  end

  @doc "Notes what the tab reads, for a read that does not go through `load/5`."
  @spec reads(socket, term(), pos_integer()) :: socket when socket: Phoenix.LiveView.Socket.t()
  def reads(socket, filters, page),
    do: socket |> put_private(:offline_list, {filters, page}) |> assign(:left_out, false)

  defp leave_out(socket, list, filters, page) do
    socket = assign(socket, loading: false, left_out: true)

    case socket.private[:offline_list] do
      {^filters, ^page} ->
        socket

      {^filters, shown} ->
        socket |> assign(list.page, shown) |> refuse("Other pages wait")

      nil ->
        start_over(socket, list, filters)

      _other_filters ->
        socket |> start_over(list, filters) |> stream(list.stream, [], reset: true)
    end
  end

  defp start_over(socket, list, filters) do
    socket
    |> put_private(:offline_list, {filters, 1})
    |> assign(list.page, 1)
    |> assign(:has_next_page, false)
    |> assign(list.empty)
  end

  @doc "The answer to a row that is opened, when its details have to be read."
  @spec refuse_details(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def refuse_details(socket, row_id) do
    socket
    |> refuse("The details wait")
    |> push_event("mark_row_expand_queued", %{id: row_id, queued: false})
  end

  defp refuse(socket, what),
    do: NotificationHelpers.notify_info(socket, "#{what} until the database is back.")

  @doc "How many rows the line above a list names: nil, for none, when it was not read."
  @spec count(map(), non_neg_integer()) :: non_neg_integer() | nil
  def count(assigns, count), do: if(assigns[:left_out] && count == 0, do: nil, else: count)

  @doc "Whether the statistics are still `nothing`, because they were never read."
  @spec statistics_wait?(map(), map(), map()) :: boolean()
  def statistics_wait?(assigns, statistics, nothing),
    do: assigns[:left_out] == true and statistics == nothing

  @doc "What an empty list says: `otherwise`, when it has been read."
  @spec empty_message(map(), String.t()) :: String.t()
  def empty_message(assigns, otherwise) do
    if assigns[:left_out],
      do: "Nothing has passed since you opened this. What passed earlier waits for the database.",
      else: otherwise
  end
end
