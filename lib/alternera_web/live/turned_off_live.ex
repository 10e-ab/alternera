defmodule AlterneraWeb.TurnedOffLive do
  @moduledoc """
  What a page of a feature the tenant turned off shows
  (`AlterneraWeb.FeatureGate`), at `/turned-off/:feature`. When the feature
  is turned on again the page goes to it.
  """

  use AlterneraWeb, :live_view

  alias Alternera.TenantFeatures
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"feature" => id}, _session, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns[:current_tenant_id] || user.current_tenant_id
    feature = TenantFeatures.get(id)

    query =
      if socket.assigns[:tenant_from_url] && tenant_id,
        do: "?tenant_id=#{tenant_id}",
        else: ""

    cond do
      feature == nil or tenant_id == nil ->
        {:ok, push_navigate(socket, to: "/" <> query)}

      not TenantFeatures.off?(tenant_id, feature.id) ->
        {:ok, push_navigate(socket, to: home(feature.id, query))}

      true ->
        {:ok,
         socket
         |> assign(:page_title, "#{feature.name} is turned off")
         |> assign(:current_scope, user)
         |> assign(:feature, feature)
         |> assign(:tenant_id, tenant_id)
         |> assign(:query, query)
         |> assign(
           :can_admin,
           SystemsComponents.can_admin?(user, tenant_id, socket.assigns[:mount_memberships])
         )}
    end
  end

  @impl true
  def handle_params(_params, uri, socket) do
    socket = assign(socket, :current_uri, uri)
    %{tenant_id: tenant_id, feature: feature, query: query} = socket.assigns

    if TenantFeatures.off?(tenant_id, feature.id),
      do: {:noreply, socket},
      else: {:noreply, push_navigate(socket, to: home(feature.id, query))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:list}
      flash={@flash}
      current_user={@current_user}
      current_scope={@current_scope}
      current_uri={@current_uri}
      user_tenants={assigns[:user_tenants]}
      default_tenant_id={assigns[:default_tenant_id]}
      alerts_count={assigns[:alerts_count]}
    >
      <:heading><.page_heading title={@feature.name} /></:heading>
      <div id="feature-turned-off" class="alternera-card p-8 text-center max-w-2xl mx-auto mt-12">
        <.icon name="hero-no-symbol" class="w-8 h-8 text-gray-400 dark:text-gray-500" />
        <h2 class="mt-3 text-lg font-medium text-gray-900 dark:text-white">
          {@feature.name} is turned off for {tenant_name(@current_user)}
        </h2>
        <p class="mt-2 text-sm text-gray-600 dark:text-gray-300">
          Nothing has been deleted. A tenant admin can turn it on under Admin, Features.
        </p>
        <.link
          :if={@can_admin}
          id="feature-turned-off-settings"
          navigate={"/tenants/#{@tenant_id}?tenants_tab=features"}
          class="alternera-btn alternera-btn-primary mt-5"
        >
          Open Features
        </.link>
      </div>
    </Layouts.app>
    """
  end

  defp home(id, query), do: id |> TenantFeatures.home_path() |> TenantFeatures.with_query(query)

  defp tenant_name(%{current_tenant: %{name: name}}) when is_binary(name), do: name
  defp tenant_name(_user), do: "this tenant"
end
