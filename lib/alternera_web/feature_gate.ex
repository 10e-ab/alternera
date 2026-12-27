defmodule AlterneraWeb.FeatureGate do
  @moduledoc """
  Closes the pages of a feature the tenant turned off
  (`Alternera.TenantFeatures`): an `on_mount` hook of the router's
  `:authenticated_routes` whose `:handle_params` stage sends such a page to
  `/turned-off/<feature>` (`AlterneraWeb.TurnedOffLive`), which says so.

  A page open while a tenant admin switches a feature follows: one of the
  feature goes to that page, and any other draws its header again. The
  header (`Layouts.app`) reads the switches itself; it is drawn again
  because `current_user`, which every page passes it, is stamped with them.
  A page that holds rows of a feature reads them again in its own
  `tenant_features_changed/1`, called then when it has one.
  The assistant has no page of its own: its switch adds or drops its button
  and sidebar (`Live.Hooks.AssistantHook` answers them).

  Like `AlterneraWeb.AlertsCount`, this names no LiveView: the router
  depends on it at compile time.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Alternera.Assistant.TenantConfig
  alias Alternera.TenantFeatures

  # A switch made on another node reaches this node's settings cache by the
  # same broadcast as it reaches the page, so the page looks a moment later.
  @settle_ms 300

  # The Workbench, drawn beside the page (`Layouts.workbench/1`) in the same
  # session: it has no address of its own, and refuses an off feature's
  # tab as it loads it.
  def on_mount(:default, _params, _session, %{router: nil} = socket), do: {:cont, socket}

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: TenantFeatures.subscribe()

    {:cont,
     socket
     |> attach_hook(:feature_gate, :handle_params, &gate/3)
     |> attach_hook(:feature_gate_changed, :handle_info, &changed/2)}
  end

  defp gate(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)
    socket = Phoenix.LiveView.put_private(socket, :feature_gate_uri, {path, query})

    case TenantFeatures.page_off(tenant_id(socket), path || "/", query) do
      nil -> {:cont, socket}
      feature -> {:halt, push_navigate(socket, to: turned_off_path(feature, query))}
    end
  end

  defp changed({:tenant_features_changed, tenant_id, id, _on?}, socket) do
    if tenant_id == tenant_id(socket) do
      # Its settings are cached per node, and dropped only where they were
      # saved.
      if id == :assistant, do: TenantConfig.invalidate(tenant_id)
      Process.send_after(self(), {__MODULE__, :look_again}, @settle_ms)
    end

    {:halt, socket}
  end

  defp changed({__MODULE__, :look_again}, socket) do
    {path, query} = socket.private[:feature_gate_uri] || {"/", nil}
    tenant_id = tenant_id(socket)

    case turned_on(tenant_id, path) || TenantFeatures.page_off(tenant_id, path || "/", query) do
      nil -> {:halt, socket |> stamp(tenant_id) |> reload()}
      {:on, feature} -> {:halt, push_navigate(socket, to: home_path(feature, query))}
      feature -> {:halt, push_navigate(socket, to: turned_off_path(feature, query))}
    end
  end

  defp changed(_message, socket), do: {:cont, socket}

  defp stamp(%{assigns: %{current_user: %{__metadata__: _} = user}} = socket, tenant_id) do
    switches = {TenantFeatures.off(tenant_id), TenantConfig.get(tenant_id).enabled}
    assign(socket, :current_user, Ash.Resource.put_metadata(user, :features_off, switches))
  end

  defp stamp(socket, _tenant_id), do: socket

  defp reload(%{view: view} = socket) do
    if function_exported?(view, :tenant_features_changed, 1),
      do: view.tenant_features_changed(socket),
      else: socket
  end

  # The page that says a feature is off, once it is on again.
  defp turned_on(tenant_id, "/turned-off/" <> id) do
    case TenantFeatures.get(id) do
      %{id: feature} -> if TenantFeatures.off?(tenant_id, feature), do: nil, else: {:on, feature}
      nil -> nil
    end
  end

  defp turned_on(_tenant_id, _path), do: nil

  defp turned_off_path(feature, query), do: "/turned-off/#{feature}" <> tenant_query(query)

  defp home_path(feature, query),
    do: feature |> TenantFeatures.home_path() |> TenantFeatures.with_query(tenant_query(query))

  # The tab's tenant (`?tenant_id=`) goes along.
  defp tenant_query(query) do
    case URI.decode_query(query || "") do
      %{"tenant_id" => tenant_id} -> "?tenant_id=#{URI.encode_www_form(tenant_id)}"
      _ -> ""
    end
  end

  # `LiveUserAuth` has the tab's tenant by now: the hooks run after mount.
  defp tenant_id(socket) do
    socket.assigns[:current_tenant_id] ||
      case socket.assigns[:current_user] do
        %{current_tenant_id: tenant_id} -> tenant_id
        _ -> nil
      end
  end
end
