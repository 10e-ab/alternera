defmodule ReactiveProxyWeb.TenantSwitchController do
  use ReactiveProxyWeb, :controller
  require Ash.Query
  require Logger

  def switch(conn, %{"tenant_id" => tenant_id}) do
    current_user = conn.assigns[:current_user]

    if current_user do
      # Verify user has access to this tenant
      user_id = current_user.id

      query =
        ReactiveProxy.Accounts.UserTenantMembership
        |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id)

      case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
        {:ok, [_membership | _]} ->
          # Update user's current tenant
          case Ash.update(
                 current_user,
                 %{current_tenant_id: tenant_id},
                 action: :set_current_tenant,
                 actor: ReactiveProxy.SystemActor.new()
               ) do
            {:ok, _updated_user} ->
              conn
              |> put_flash(:info, "Switched tenant successfully")
              |> redirect(to: get_return_path(conn))

            {:error, error} ->
              Logger.error(
                "Failed to switch tenant for user #{current_user.id} to tenant #{tenant_id}: #{inspect(error)}"
              )

              conn
              |> put_flash(:error, "Failed to switch tenant")
              |> redirect(to: get_return_path(conn))
          end

        _ ->
          conn
          |> put_flash(:error, "You don't have access to this tenant")
          |> redirect(to: get_return_path(conn))
      end
    else
      conn
      |> put_flash(:error, "You must be logged in to switch tenants")
      |> redirect(to: ~p"/sign-in")
    end
  end

  defp get_return_path(conn) do
    # Return to the referring page with query params if available, otherwise go to root
    # SECURITY: Only allow redirects to same-origin paths to prevent open redirect attacks
    case get_req_header(conn, "referer") do
      [referer | _] ->
        uri = URI.parse(referer)

        # Only redirect if:
        # 1. The referer has no host (relative URL) OR host matches our host
        # 2. The path is not the switch-tenant page itself
        # 3. The path starts with "/" (is a valid path)
        host_header = get_req_header(conn, "host") |> List.first()

        is_same_origin =
          uri.host == nil or
            (host_header != nil and uri.host == String.split(host_header, ":") |> List.first())

        if is_same_origin && uri.path && uri.path != "/switch-tenant" &&
             String.starts_with?(uri.path, "/") do
          # Preserve query params when switching tenant
          if uri.query do
            uri.path <> "?" <> uri.query
          else
            uri.path
          end
        else
          "/"
        end

      _ ->
        "/"
    end
  end
end
