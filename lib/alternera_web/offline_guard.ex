defmodule AlterneraWeb.OfflineGuard do
  @moduledoc """
  What a page does while the database is away, with the installation's
  Database offline mode on (`Alternera.DatabaseOfflineMode`): none hangs,
  none crashes, and what was typed in an open one stays.

  `AlterneraWeb.OfflineWrap` puts it around the callbacks of every LiveView
  and LiveComponent, and the router's `on_mount` lists name it first.

  ## A page that is opened

  While the copy in memory answers (`SignInCopy.away?/0`) the page's own
  `mount/3` is not run. `AlterneraWeb.OfflineNotice` draws a notice in its
  place, in the page's frame, and the page is loaded again at the same address
  when the database is back. A page with `@works_offline true` is mounted as
  ever, and so is loaded again then, for what it left out. The same notice
  takes the place of a page whose `mount/3` or first `handle_params/3` fails
  because the database has just gone.

  A LiveView inside another has no address. It shows a small notice and ends
  its process when the database is back, which makes the browser join it again.

  ## A page that is open

  It stays. `current_user`, which every page hands to its layout, is stamped
  with the health, so that the banner is drawn and taken away, and a page that
  shows the health has a `database_health_changed/1`. When a callback
  fails while the database is away, the failure is logged and the socket is
  kept as it was:

    * an event or a result: the user is told that nothing was changed. Also
      while the database answers and cannot save, which fails whatever the event
      would save.
    * new parameters, as of another tab: the user is told that no data could be
      read, and the page goes there when the database is back.
    * a message: it is sent again after five seconds, and after that only when
      the database answers, so a timer that sets itself again goes on.
    * a component's `update/2`: done again when the database answers. One that
      has drawn nothing yet, or was about to read its first page
      (`initial_load`), shows the small notice.

  A callback that logs the error of a read and goes on with nothing would show
  an empty list, and say that there is none. So one that asked the database
  while it was offline (`Repo.asked_in_vain?/0`) counts as failed. What it asked
  in a task is not seen: whoever starts one calls `needs_database!/0` first. A page with `@works_offline true` answers for its
  own callbacks, though not for its components'.

  While the database answers, and always with the mode off, a failure is raised
  again as it was. Nothing is asked before a callback is run.

  Names no LiveView: the router depends on it at compile time.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  require Logger

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Repo
  alias AlterneraWeb.NotificationHelpers

  @retry_ms 5_000
  # Different messages of one page that wait to be tried again.
  @retries 100

  @read_only "The database is read-only. Nothing was changed."
  @nothing_changed "The database is offline. Nothing was changed."
  @nothing_read "The database is offline. No data could be read."
  @needed {__MODULE__, :needed}

  @doc "What a refused or failed change is answered while the database is away."
  @spec nothing_changed() :: String.t()
  def nothing_changed, do: @nothing_changed

  @doc "What stands in place of a list that could not be read."
  @spec nothing_read() :: String.t()
  def nothing_read, do: @nothing_read

  @doc """
  Fails as a query would while the database is away, for a callback that is about
  to read in a task, whose failure would look like nothing found.
  """
  @spec needs_database!() :: :ok
  def needs_database! do
    if SignInCopy.loaded?() and not DatabaseHealth.readable?() do
      # The callback may rescue it and say something of its own.
      Process.put(@needed, true)
      raise DBConnection.ConnectionError, @nothing_read
    else
      :ok
    end
  end

  # -- opening -----------------------------------------------------------------

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: DatabaseHealth.subscribe_local()

    socket =
      socket
      |> put_private(:offline_guard, true)
      |> attach_hook(:offline_guard, :handle_info, &heard/2)
      |> follow_address()

    cond do
      not SignInCopy.away?() -> {:cont, socket}
      works_offline?(socket.view) -> {:cont, look_later(socket)}
      true -> {:cont, notice(socket)}
    end
  end

  defp follow_address(%{router: nil} = socket), do: socket

  defp follow_address(socket) do
    attach_hook(socket, :offline_guard_address, :handle_params, fn _params, uri, socket ->
      %URI{path: path, query: query} = URI.parse(uri)
      address = if query, do: "#{path}?#{query}", else: path || "/"
      {:cont, put_private(socket, :offline_address, address)}
    end)
  end

  defp works_offline?(view),
    do: function_exported?(view, :__works_offline__, 0) and view.__works_offline__()

  defp notice(socket) do
    socket
    |> assign(:offline_notice, true)
    |> assign(:page_title, "Database offline")
    |> look_later()
  end

  # The health check says when the database answers, and nobody when what was
  # decided meanwhile is written, so the page looks for itself.
  defp look_later(%{private: %{offline_looks: true}} = socket), do: socket

  defp look_later(socket) do
    if connected?(socket), do: Process.send_after(self(), {__MODULE__, :look}, @retry_ms)
    put_private(socket, :offline_looks, true)
  end

  defp heard({:database_health, status}, socket) do
    if DatabaseHealth.readable?() and socket.private[:offline_retries],
      do: {:halt, socket |> put_private(:offline_retries, %{}) |> told(status)},
      else: {:halt, told(socket, status)}
  end

  defp heard({__MODULE__, :look}, socket) do
    {:halt, socket |> put_private(:offline_looks, false) |> open_when_back()}
  end

  defp heard(_message, socket), do: {:cont, socket}

  defp told(%{view: view} = socket, status) do
    socket = stamp(socket, status)

    socket =
      if not notice?(socket) and function_exported?(view, :database_health_changed, 1),
        do: view.database_health_changed(socket),
        else: socket

    socket |> go_on() |> open_when_back()
  end

  # To the tab that could not be opened meanwhile.
  defp go_on(%{private: %{offline_unread: true}} = socket) do
    if DatabaseHealth.readable?() and not opened_offline?(socket) do
      socket |> put_private(:offline_unread, false) |> push_patch(to: address(socket))
    else
      socket
    end
  end

  defp go_on(socket), do: socket

  defp address(socket), do: socket.private[:offline_address]

  defp open_when_back(socket) do
    cond do
      not opened_offline?(socket) -> socket
      SignInCopy.away?() and not retry_offline?(socket) -> look_later(socket)
      address = socket.private[:offline_address] -> redirect(socket, to: address)
      # No address: the browser joins again a LiveView whose process is gone.
      true -> exit({:shutdown, :database_back})
    end
  end

  defp opened_offline?(%{private: private}), do: is_boolean(private[:offline_looks])

  # A page that works offline and was caught by the outage as it opened.
  defp retry_offline?(socket),
    do: socket.private[:offline_caught] == true and DatabaseHealth.offline?()

  defp stamp(%{assigns: %{current_user: %{__metadata__: _} = user}} = socket, status),
    do: assign(socket, :current_user, Ash.Resource.put_metadata(user, :database_health, status))

  defp stamp(socket, _status), do: socket

  @doc false
  def mount(socket, fun) do
    if notice?(socket) do
      {:ok, socket}
    else
      try do
        fun.()
      catch
        kind, reason ->
          if guarded?(socket) and lost?(reason) do
            {:ok, caught(socket, kind, reason, __STACKTRACE__)}
          else
            :erlang.raise(kind, reason, __STACKTRACE__)
          end
      end
    end
  end

  @doc false
  def params(socket, fun) do
    cond do
      notice?(socket) ->
        {:noreply, socket}

      socket.private[:offline_opened] ->
        go(socket, fun)

      true ->
        try do
          opened(fun.())
        catch
          kind, reason ->
            if guarded?(socket) and lost?(reason) do
              {:noreply, caught(socket, kind, reason, __STACKTRACE__)}
            else
              :erlang.raise(kind, reason, __STACKTRACE__)
            end
        end
    end
  end

  defp go(socket, fun) do
    case attempt(socket, fun) do
      {:ok, {:noreply, gone}} ->
        {:noreply, put_private(gone, :offline_unread, false)}

      {:ok, other} ->
        other

      {:failed, kind, reason, stacktrace} ->
        log(socket, "No data could be read", kind, reason, stacktrace)
        socket = put_private(socket, :offline_unread, address(socket) != nil)
        {:noreply, NotificationHelpers.notify_error(socket, @nothing_read)}
    end
  end

  # `fun.()`, and whether it failed for want of the database, which it may have
  # kept to itself.
  defp attempt(socket, fun) do
    swallowed()
    result = fun.()
    reason = swallowed()

    if reason && not DatabaseHealth.readable?() && not answers_itself?(socket),
      do: {:failed, :error, reason, []},
      else: {:ok, result}
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      reraise_when_readable(kind, reason, stacktrace)
      {:failed, kind, reason, stacktrace}
  end

  defp swallowed do
    asked? = Repo.asked_in_vain?()

    cond do
      Process.delete(@needed) -> %DBConnection.ConnectionError{message: @nothing_read}
      asked? -> %DBConnection.ConnectionError{message: "a query failed, and it went on"}
      true -> nil
    end
  end

  defp answers_itself?(%{assigns: %{myself: _component}}), do: false
  defp answers_itself?(socket), do: works_offline?(socket.view)

  defp opened({:noreply, socket}), do: {:noreply, put_private(socket, :offline_opened, true)}
  defp opened(other), do: other

  defp caught(socket, kind, reason, stacktrace) do
    log(socket, "The page could not be opened", kind, reason, stacktrace)
    again? = works_offline?(socket.view) and not DatabaseHealth.offline?()
    socket |> put_private(:offline_caught, again?) |> notice()
  end

  defp notice?(%{assigns: assigns}), do: assigns[:offline_notice] == true
  defp guarded?(%{private: private}), do: private[:offline_guard] == true

  @doc """
  Whether `reason`, an error that was raised or answered, is for want of the
  database. The health check asks every two seconds, so what reads just after
  the database went away fails before anybody has noticed.
  """
  @spec lost?(term()) :: boolean()
  def lost?(reason) do
    SignInCopy.loaded?() and (not DatabaseHealth.readable?() or no_connection?(reason))
  end

  defp no_connection?(%DBConnection.ConnectionError{}), do: true
  defp no_connection?(%AlterneraWeb.AccessUnreadableError{}), do: true
  defp no_connection?(%{errors: [_ | _] = errors}), do: Enum.any?(errors, &no_connection?/1)
  # Ash keeps an error it does not know as its text.
  defp no_connection?(%{error: text}) when is_binary(text), do: text =~ "DBConnection"
  defp no_connection?(%{error: error}), do: no_connection?(error)
  defp no_connection?({reason, {DBConnection.Holder, _, _}}) when reason != nil, do: true
  defp no_connection?(_reason), do: false

  # -- an open page ------------------------------------------------------------

  @doc false
  def event(socket, fun) do
    if notice?(socket) do
      {:noreply, socket}
    else
      try do
        attempt(socket, fun)
      catch
        kind, reason ->
          stacktrace = __STACKTRACE__
          unless DatabaseHealth.cannot_save?(), do: :erlang.raise(kind, reason, stacktrace)
          {:noreply, unchanged(socket, @read_only, {kind, reason, stacktrace})}
      else
        {:ok, result} ->
          result

        {:failed, kind, reason, stacktrace} ->
          said = if nothing_read?(reason), do: @nothing_read, else: @nothing_changed
          {:noreply, unchanged(socket, said, {kind, reason, stacktrace})}
      end
    end
  end

  defp nothing_read?(%DBConnection.ConnectionError{message: @nothing_read}), do: true
  defp nothing_read?(_reason), do: false

  defp unchanged(socket, said, {kind, reason, stacktrace}) do
    log(socket, "Nothing was changed", kind, reason, stacktrace)
    NotificationHelpers.notify_error(socket, said)
  end

  @doc """
  `fun.()`, which answers a socket, or `socket` when it fails while the database
  is away. For what a page runs outside its callbacks, in a hook of its own.
  """
  @spec keep(socket, (-> socket)) :: socket when socket: Phoenix.LiveView.Socket.t()
  def keep(socket, fun) do
    fun.()
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      reraise_when_readable(kind, reason, stacktrace)
      log(socket, "A hook was left undone", kind, reason, stacktrace)
      socket
  end

  @doc false
  def info(message, socket, fun) do
    cond do
      notice?(socket) -> {:noreply, socket}
      waits?(socket, message) -> {:noreply, try_later(socket, message)}
      true -> do_info(message, socket, fun)
    end
  end

  defp do_info(message, socket, fun) do
    case attempt(socket, fun) do
      {:ok, result} ->
        result

      {:failed, kind, reason, stacktrace} ->
        log(socket, "A message is tried again later", kind, reason, stacktrace)
        {:noreply, try_later(socket, message)}
    end
  end

  # It has failed in this outage, and would again.
  defp waits?(%{private: %{offline_retries: retries}}, message),
    do: is_map_key(retries, message) and not DatabaseHealth.readable?()

  defp waits?(_socket, _message), do: false

  # One message waits once, however often it comes.
  defp try_later(socket, message) do
    now = System.monotonic_time(:millisecond)
    # Long past its time: tried and done.
    waiting =
      (socket.private[:offline_retries] || %{})
      |> Map.filter(fn {_message, due} -> due > now - @retry_ms end)

    cond do
      Map.get(waiting, message, now) > now ->
        put_private(socket, :offline_retries, waiting)

      map_size(waiting) >= @retries and not is_map_key(waiting, message) ->
        Logger.error("[OfflineGuard] #{inspect(socket.view)} has too many messages to try again")
        socket

      true ->
        Process.send_after(self(), message, @retry_ms)
        put_private(socket, :offline_retries, Map.put(waiting, message, now + @retry_ms))
    end
  end

  # -- a component's update ----------------------------------------------------

  @doc false
  def update(%{offline_retry: true}, socket, fun) do
    waiting = socket.private[:offline_updates] || []

    cond do
      waiting == [] ->
        {:ok, socket}

      DatabaseHealth.readable?() ->
        socket = put_private(socket, :offline_updates, [])

        Enum.reduce(waiting, {:ok, socket}, fn new_assigns, result ->
          update(new_assigns, elem(result, 1), fun)
        end)

      true ->
        update_later(socket)
        {:ok, socket}
    end
  end

  def update(new_assigns, socket, fun) do
    case attempt(socket, fn -> fun.(new_assigns, socket) end) do
      {:ok, result} ->
        updated(result)

      {:failed, kind, reason, stacktrace} ->
        log(socket, "A part of the page is drawn again later", kind, reason, stacktrace)
        {:ok, wait_with(socket, new_assigns)}
    end
  end

  defp updated(result) do
    case elem(result, 1) do
      # It still has nothing to show.
      %{private: %{offline_updates: [_ | _]}, assigns: %{offline_notice: true}} ->
        result

      %{assigns: %{offline_notice: true}} = socket ->
        put_elem(result, 1, assign(socket, :offline_notice, false))

      %{private: %{offline_updated: true}} ->
        result

      socket ->
        put_elem(result, 1, put_private(socket, :offline_updated, true))
    end
  end

  # An update says something of its own by the names it has, so a later one
  # with the same names takes its place.
  defp wait_with(socket, new_assigns) do
    waiting = socket.private[:offline_updates] || []
    if waiting == [], do: update_later(socket)
    names = Map.keys(new_assigns)
    waiting = Enum.reject(waiting, &(Map.keys(&1) == names)) ++ [new_assigns]
    socket = put_private(socket, :offline_updates, waiting)

    if socket.private[:offline_updated] && not is_map_key(new_assigns, :initial_load),
      do: socket,
      else: assign(socket, :offline_notice, true)
  end

  defp update_later(socket),
    do: send_update_after(socket.assigns.myself, %{offline_retry: true}, @retry_ms)

  # -- failures ----------------------------------------------------------------

  # What is raised before the health check has missed an answer counts too.
  defp reraise_when_readable(kind, reason, stacktrace) do
    if DatabaseHealth.readable?() and not lost?(reason),
      do: :erlang.raise(kind, reason, stacktrace)
  end

  defp log(socket, what, kind, reason, stacktrace) do
    Logger.error(
      "[OfflineGuard] #{what}, the database is away: #{inspect(socket.view)}: " <>
        Exception.format(kind, reason, Enum.take(stacktrace, 8))
    )
  end
end
