defmodule AlterneraProxyWeb.ResourceExportController do
  @moduledoc """
  **Export CSV** on the Resources page (spec 069, T035): a resource's
  records of a tenant as a CSV download, `Resources.Records.export_csv/2`.

  Session authenticated (`:browser_authenticated`). The tenant is the
  `tenant_id` parameter (the page's per-tab tenant) or the user's current
  one; the download needs the `:resources` licence and the read role in
  that tenant (`Resources.Host.role_allows?/3`, or the system actor). An
  unknown resource is a 404, a refusal a 403.
  """

  use AlterneraProxyWeb, :controller

  require Logger

  alias AlterneraProxy.Resources.Host
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry

  def export(conn, %{"resource" => name} = params) do
    user = conn.assigns.current_user
    tenant_id = present(params["tenant_id"]) || user.current_tenant_id

    with {:entry, %{} = entry} <- {:entry, Registry.get(name)},
         :ok <- licensed(),
         :ok <- may_read(user, tenant_id),
         {:ok, csv} <- Records.export_csv(entry, %{tenant_id: tenant_id, actor: user}) do
      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{entry.name}.csv"))
      |> send_resp(200, csv)
    else
      {:entry, nil} ->
        Logger.warning(
          "Resource export refused for user #{user.id}: unknown resource #{inspect(name)}"
        )

        conn |> put_status(:not_found) |> text("No such resource.")

      {:error, reason} when reason in [:unlicensed, :forbidden] ->
        Logger.warning(
          "Resource export of #{name} refused for user #{user.id} in tenant " <>
            "#{inspect(tenant_id)}: #{reason}"
        )

        conn |> put_status(:forbidden) |> text(refusal(reason))

      {:error, error} ->
        Logger.error(
          "Resource export of #{name} failed for tenant #{inspect(tenant_id)}: #{inspect(error)}"
        )

        conn |> put_status(:internal_server_error) |> text("The records could not be exported.")
    end
  end

  defp licensed,
    do: if(AlterneraProxy.Resources.available?(), do: :ok, else: {:error, :unlicensed})

  defp may_read(_user, nil), do: {:error, :forbidden}

  defp may_read(user, tenant_id) do
    if match?({:ok, _}, Ecto.UUID.cast(tenant_id)) and
         (Host.system_actor?(user) or Host.role_allows?(user, tenant_id, :read)),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp refusal(:unlicensed), do: "Licensing does not cover resources for this installation."
  defp refusal(:forbidden), do: "You may not read this tenant's resources."

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil
end
