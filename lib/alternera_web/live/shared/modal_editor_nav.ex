defmodule AlterneraWeb.Live.Shared.ModalEditorNav do
  @moduledoc """
  Moving between editors shown in one LiveView's modal (the pipeline editor
  on `PipelinesLive.Index`, the test editor on `TestsLive`) without leaving
  that LiveView.

  ## Patch where the route allows it

  Every page with a stacked modal lives in one `live_session`, so a live
  navigation between two of them tears the LiveView down and mounts the next
  one: the page behind the modal changes, the loading bar runs and the modal
  is built again. A URL served by the *same* LiveView can be reached with a
  live patch instead, which only runs `handle_params/3` and swaps what the
  modal shows.

    * `live_paths/1` lists the route patterns a LiveView serves
      (`"/tests/:id/edit"`); `alternera_modal`'s `stack_patch` renders
      them for the `ModalStack` hook, which patches a strip switch whose URL
      matches one and navigates otherwise.
    * `push_return/2` is a close or save going back to its `return_to`:
      a patch when that URL is this LiveView's, a navigation otherwise.

  ## Leaving an editor's editing session

  An editor component joins an editing session
  (`Alternera.Editing.Session`) when it mounts. A live component has no
  unmount callback, and the session drops a participant only when it leaves or its
  process (the LiveView) dies, so after a patch to another editor or to the
  list the old editor's participant would stay joined: its presence chip lingers
  in that draft and the session never idles. The editor tells the page which
  session it joined (`{:editor_session, editor_id, pid, participant_id}`, sent by
  the editor under its own message name); the page keeps it with
  `track_session/5` and calls `release_session/2` after every
  `handle_params/3`, which leaves the session once the editor shown is
  another one, or none.
  """

  require Logger

  alias Alternera.Editing.Session
  alias AlterneraWeb.SafeParams

  @router AlterneraWeb.Router

  @doc """
  The route patterns `view` serves, such as
  `["/tests", "/tests/new", "/tests/:id/edit"]`. Read from the
  router once per view and kept in `:persistent_term`.
  """
  @spec live_paths(module()) :: [String.t()]
  def live_paths(view) do
    key = {__MODULE__, :live_paths, view}

    case :persistent_term.get(key, nil) do
      nil ->
        paths =
          for %{path: path, metadata: %{phoenix_live_view: {^view, _, _, _}}} <-
                Phoenix.Router.routes(@router),
              do: path

        :persistent_term.put(key, paths)
        paths

      paths ->
        paths
    end
  end

  @doc "Whether the path of `to` (query left out) is a route `view` serves."
  @spec same_live_view?(module(), String.t()) :: boolean()
  def same_live_view?(view, to) when is_binary(to) do
    case URI.parse(to) do
      %URI{scheme: nil, host: nil, path: "/" <> _ = path} ->
        match?(
          %{phoenix_live_view: {^view, _, _, _}},
          Phoenix.Router.route_info(@router, "GET", path, nil)
        )

      _ ->
        false
    end
  end

  def same_live_view?(_view, _to), do: false

  @doc """
  The URL of the editor at `editor_path` opened from the page at
  `page_path` whose query is `page_params`, for a patch link on that page
  (the test editor from the Tests page's execution modal or Executions
  tab).

  The page's params stay in the editor's URL, so the page behind the editor
  keeps its tab, filters and pause; `modal_params` (the parameter of the
  modal the link is in) and the modal's own `return_to` are left out, so
  that modal closes while the editor is open. The editor's `return_to` is
  the page as it is, those included, so Close comes back to it, the modal
  open again on the `return_to` it had. A link marked
  `data-return-to-current` gets the same `return_to` from the browser at
  click time.
  """
  @spec editor_path(String.t(), String.t(), map(), [String.t()]) :: String.t()
  def editor_path(editor_path, page_path, page_params, modal_params \\ []) do
    page =
      (page_params || %{})
      |> Map.delete("id")
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    return_to =
      if page == %{}, do: page_path, else: page_path <> "?" <> SafeParams.encode_query(page)

    query =
      page
      |> Map.drop(["return_to" | modal_params])
      |> Map.put("return_to", return_to)

    editor_path <> "?" <> SafeParams.encode_query(query)
  end

  @doc """
  Goes to `to`: a live patch when the socket's own LiveView serves it, a
  live navigation otherwise.
  """
  @spec push_return(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def push_return(socket, to) do
    if same_live_view?(socket.view, to),
      do: Phoenix.LiveView.push_patch(socket, to: to),
      else: Phoenix.LiveView.push_navigate(socket, to: to)
  end

  @doc """
  Keeps the editing session the editor `editor_id` joined, when that editor
  is the one shown (`current`); a report from an editor that is no longer
  shown (it joined just before the page moved on) leaves at once.
  """
  @spec track_session(Phoenix.LiveView.Socket.t(), term(), pid(), String.t(), term()) ::
          Phoenix.LiveView.Socket.t()
  def track_session(socket, editor_id, pid, participant_id, current) do
    session = %{editor_id: editor_id, pid: pid, participant_id: participant_id}

    if not is_nil(current) and editor_id == current do
      case socket.assigns[:editor_session] do
        %{pid: ^pid, participant_id: ^participant_id} ->
          :ok

        # The same editor joined another session (another tenant's): the
        # old one is left behind with it.
        %{} = previous when previous.pid != pid ->
          leave(previous)

        _ ->
          :ok
      end

      Phoenix.Component.assign(socket, :editor_session, session)
    else
      leave(session)
      socket
    end
  end

  @doc """
  Leaves the kept session when its editor is not the one shown now
  (`current`, nil when no editor is), so a patch to another editor or to
  the list does not leave this page's participant in it. A patch that stays on
  the same editor keeps it.
  """
  @spec release_session(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def release_session(socket, current) do
    case socket.assigns[:editor_session] do
      %{editor_id: ^current} when not is_nil(current) ->
        socket

      %{} = session ->
        leave(session)
        Phoenix.Component.assign(socket, :editor_session, nil)

      _ ->
        socket
    end
  end

  @doc """
  Leaves a session kept as `track_session/5` keeps it (`%{editor_id, pid,
  participant_id}`): for a host that tracks its editors' sessions itself (the
  Workbench's test tab). A session that is gone (it stopped, or the call
  timed out) has nothing to leave; that is logged and the host goes on.
  """
  @spec leave(%{editor_id: term(), pid: pid(), participant_id: String.t()}) :: :ok
  def leave(%{pid: pid, participant_id: participant_id, editor_id: editor_id}) do
    Session.leave(pid, participant_id)
  catch
    :exit, reason ->
      Logger.warning(
        "Could not leave the editing session of editor #{inspect(editor_id)}: #{inspect(reason)}"
      )

      :ok
  end
end
