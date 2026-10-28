defmodule AlterneraProxyWeb.StaticVersion do
  @moduledoc """
  Gets open tabs onto the JavaScript and CSS of a new deploy.

  A deploy restarts the app, every open tab's LiveView socket drops and
  reconnects to the new server — which renders with the new code while the tab
  keeps running the old `app.js`, until someone reloads. The root layout marks
  both files `phx-track-static`, so each join reports the digested paths the tab
  loaded and `Phoenix.LiveView.static_changed?/1` compares them with the
  server's manifest.

  What to do about a mismatch is `action/3`:

    * **A reconnect** (`_mounts` above 0) shows a banner with a Reload button and
      nothing else. Reloading under the operator would lose what is on screen —
      a half-edited pipeline, an expanded row, a search in progress.
    * **A live navigation** (a first join that carries `_live_referer`) becomes
      a full page load of the same URL. The operator is leaving the page anyway,
      so nothing is lost, and the new page arrives with the new files.
    * **A first page load** that still mismatches — a page served by the old
      instance during the swap, its socket answered by the new one — shows the
      banner too. Reloading there could loop for as long as the swap lasts.

  The client sends `_live_referer` on every rejoin of a view it navigated to,
  not only the first; `_mounts == 0` is what tells the navigation apart from a
  later reconnect of that same view.

  The banner reaches the page through `Layouts.app`'s `static_changed?`
  attribute, which every page passes from the `:static_changed?` assign set
  here. The pages without that layout, `ChangePasswordLive`, `SetupLive` and
  `SignInLive` (whose `sign_in_route` lists this hook itself), render
  `Layouts.new_version_strip/1` themselves.

  Dev and test have no cache manifest, so `static_changed?/1` is always false
  there and none of this shows.
  """

  import Phoenix.Component
  import Phoenix.LiveView

  def on_mount(:default, _params, _session, socket) do
    socket = assign(socket, :static_changed?, false)

    if connected?(socket) do
      params = get_connect_params(socket) || %{}

      case action(static_changed?(socket), params["_mounts"], params["_live_referer"]) do
        :none ->
          {:cont, socket}

        :banner ->
          {:cont, assign(socket, :static_changed?, true)}

        :reload ->
          {:cont, attach_hook(socket, :static_version_reload, :handle_params, &reload/3)}
      end
    else
      {:cont, socket}
    end
  end

  @doc """
  What a join should do about the tab's static files: `:none` when they are
  current, `:reload` on the first join after a live navigation, `:banner`
  otherwise. See the module doc for why.
  """
  def action(false = _static_changed?, _mounts, _live_referer), do: :none
  def action(true, 0, referer) when is_binary(referer) and referer != "", do: :reload
  def action(true, _mounts, _live_referer), do: :banner

  # A plain redirect, not a live one: only a full page load fetches new files.
  defp reload(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)
    {:halt, redirect(socket, to: if(query, do: "#{path}?#{query}", else: path))}
  end
end
