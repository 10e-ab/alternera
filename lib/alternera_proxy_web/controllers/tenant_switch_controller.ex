defmodule AlterneraProxyWeb.TenantSwitchController do
  use AlterneraProxyWeb, :controller
  require Logger

  def switch(conn, %{"tenant_id" => tenant_id}) do
    current_user = conn.assigns[:current_user]

    cond do
      is_nil(current_user) ->
        conn
        |> put_flash(:error, "You must be logged in to switch tenants")
        |> redirect(to: ~p"/sign-in")

      not AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) and
          tenant_id != current_user.current_tenant_id ->
        conn
        |> put_flash(:error, "Tenant switching requires a PRO license")
        |> redirect(to: ~p"/")

      true ->
        do_switch_tenant(conn, current_user, tenant_id)
    end
  end

  defp do_switch_tenant(conn, current_user, tenant_id) do
    user_id = current_user.id

    # A disabled membership must not be switchable into — the API and MCP
    # surfaces already refuse it, and the switcher never lists it.
    query =
      AlterneraProxy.Accounts.UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
        user_id: user_id,
        tenant_id: tenant_id
      })

    case Ash.read(query, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, [_membership | _]} ->
        if tenant_disabled?(tenant_id) do
          Logger.warning(
            "User #{current_user.id} attempted to switch to disabled tenant #{tenant_id}"
          )

          conn
          |> put_flash(:error, "That tenant is disabled")
          |> redirect(to: get_return_path(conn))
        else
          set_current_tenant(conn, current_user, tenant_id)
        end

      {:ok, []} ->
        conn
        |> put_flash(:error, "You don't have access to this tenant")
        |> redirect(to: get_return_path(conn))

      {:error, error} ->
        # The membership question was never answered, but the user is told "no
        # access" — the same flash a genuine refusal gets, so the two are
        # indistinguishable from the outside. Refusing is the right call (an
        # unreadable membership is not an enabled one); this log is what
        # separates the two on the inside.
        Logger.error(
          "Failed to check membership of #{user_id} in tenant #{tenant_id} for switch: #{inspect(error)}"
        )

        conn
        |> put_flash(:error, "You don't have access to this tenant")
        |> redirect(to: get_return_path(conn))
    end
  end

  defp tenant_disabled?(tenant_id) do
    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id,
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, tenant} ->
        tenant.disabled

      {:error, error} ->
        Logger.error("Failed to load tenant #{tenant_id} for switch: #{inspect(error)}")
        # Fail closed: if we can't tell, don't switch into it.
        true
    end
  end

  defp set_current_tenant(conn, current_user, tenant_id) do
    case Ash.update(
           current_user,
           %{current_tenant_id: tenant_id},
           action: :set_current_tenant,
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, _updated_user} ->
        conn
        |> put_flash(:info, "Default tenant updated")
        |> redirect(to: get_return_path(conn))

      {:error, error} ->
        Logger.error(
          "Failed to switch tenant for user #{current_user.id} to tenant #{tenant_id}: #{inspect(error)}"
        )

        conn
        |> put_flash(:error, "Failed to switch tenant")
        |> redirect(to: get_return_path(conn))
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
        host_header = List.first(get_req_header(conn, "host"))

        is_same_origin =
          uri.host == nil or
            (host_header != nil and uri.host == List.first(String.split(host_header, ":")))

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
