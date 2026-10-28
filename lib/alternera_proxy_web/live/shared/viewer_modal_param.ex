defmodule AlterneraProxyWeb.Live.Shared.ViewerModalParam do
  @moduledoc """
  A viewer modal's URL parameter (spec 066, `AlterneraProxyWeb.ViewerModals`),
  for the two sides that handle it.

  **The side that shows the modal**, a LiveComponent or the page itself:

    * `init/1` in mount.
    * `sync/4` with the parameter's value on every render (a component gets
      it from its page) or every `handle_params` (a page). It acts only when
      the value differs from the one it last saw: a page can render between
      a click and the patch that click asks for, and that render still
      carries the old value, which must neither close a modal just opened
      nor reopen one just closed. Acting calls the caller's function with
      the new value: `nil` closes the modal, an id opens it on that id (or
      leaves it as it is when it already shows that id).
    * `opened/3` when a click opens the modal: the page adds the parameter
      with a new history entry, so Back closes the modal.
    * `closed/2` when the modal's own controls close it. One a click opened
      goes back in the browser's history (`push_event("history:back")`,
      `assets/js/app.js`), removing the entry the click added, so Back after
      closing lands where the user was before opening rather than on a
      second copy of the same view. That entry is the current one only
      while the URL still names the id the click put there: once the URL
      moves to another value (a link, Forward), the click's entry is no
      longer the one on top, and closing replaces the current entry instead,
      as for a modal opened from the URL.
    * `dismissed/2` when the modal closes because the page is going
      somewhere else (a filter, another exchange): the parameter leaves the
      URL by replacing the entry, before the patches that follow.
    * `refused/4` when a value from the URL opens nothing: logged, and the
      parameter leaves the URL. What the page shows does not say why.

  The messages reach the page as `{:viewer_modal, param, outcome}`, outcome
  `{:opened, id}`, `:closed` or `:refused`, sent to the LiveView process.

  **The page that owns the URL** turns each message into a patch with
  `next_params/3` and `replace?/1`, using its own URL builder.
  """

  require Logger

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3]

  @doc "The assigns the showing side keeps; call in mount."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(:viewer_params_seen, %{})
    # The id each click put in the URL, by parameter (`opened/3`).
    |> assign(:viewer_params_pushed, %{})
  end

  @doc """
  Brings the modal of `param` in line with `value`, calling `apply` with the
  socket and the value (`nil` for none) when it changed; see the moduledoc.
  Only once connected: the disconnected render would read it all a second
  time.
  """
  @spec sync(Phoenix.LiveView.Socket.t(), String.t(), term(), (Phoenix.LiveView.Socket.t(),
                                                               String.t()
                                                               | nil ->
                                                                 Phoenix.LiveView.Socket.t())) ::
          Phoenix.LiveView.Socket.t()
  def sync(socket, param, value, apply) do
    value = if value in [nil, ""], do: nil, else: value
    seen = socket.assigns.viewer_params_seen

    cond do
      not connected?(socket) ->
        socket

      Map.get(seen, param) == value ->
        socket

      true ->
        socket =
          socket
          |> assign(:viewer_params_seen, Map.put(seen, param, value))
          |> forget_push_unless(param, value)

        apply.(socket, value)
    end
  end

  @doc "A click opened the modal of `param` on `id`: the page adds it with a new history entry."
  @spec opened(Phoenix.LiveView.Socket.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def opened(socket, param, id) do
    send(self(), {:viewer_modal, param, {:opened, id}})
    assign(socket, :viewer_params_pushed, Map.put(socket.assigns.viewer_params_pushed, param, id))
  end

  @doc "The modal's own controls closed it; see the moduledoc."
  @spec closed(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def closed(socket, param) do
    if Map.has_key?(socket.assigns.viewer_params_pushed, param) do
      socket |> forget_push(param) |> push_event("history:back", %{})
    else
      send(self(), {:viewer_modal, param, :closed})
      socket
    end
  end

  @doc "The modal closed because the page goes somewhere else; the parameter leaves the URL."
  @spec dismissed(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def dismissed(socket, param) do
    send(self(), {:viewer_modal, param, :closed})
    forget_push(socket, param)
  end

  @doc """
  `value` of `param` from the URL opens nothing (`reason` says why, for the
  log only): logged at warning level and taken out of the URL.
  """
  @spec refused(Phoenix.LiveView.Socket.t(), String.t(), term(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def refused(socket, param, value, reason) do
    Logger.warning("[ViewerModal] #{param}=#{inspect(value)} in the URL: #{reason}; not opened")
    send(self(), {:viewer_modal, param, :refused})
    forget_push(socket, param)
  end

  @doc "The URL parameters after `outcome` for `param`."
  @spec next_params(map(), String.t(), {:opened, String.t()} | :closed | :refused) :: map()
  def next_params(params, param, {:opened, id}), do: Map.put(params, param, id)
  def next_params(params, param, _closed_or_refused), do: Map.delete(params, param)

  @doc "Whether the patch for `outcome` replaces the history entry: all but an opening."
  @spec replace?({:opened, String.t()} | :closed | :refused) :: boolean()
  def replace?({:opened, _id}), do: false
  def replace?(_closed_or_refused), do: true

  defp forget_push(socket, param),
    do:
      assign(
        socket,
        :viewer_params_pushed,
        Map.delete(socket.assigns.viewer_params_pushed, param)
      )

  # The URL moved to `value`. The click's history entry is still the current
  # one only when `value` is the id that click pushed (the patch it asked
  # for arriving); any other value, none included, came from somewhere else.
  defp forget_push_unless(socket, param, value) do
    case Map.fetch(socket.assigns.viewer_params_pushed, param) do
      {:ok, ^value} -> socket
      _other -> forget_push(socket, param)
    end
  end
end
