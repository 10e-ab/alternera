defmodule AlterneraWeb.DocumentController do
  @moduledoc """
  Downloads a document of a request, a system or a person (plan 072 phase
  4): an uploaded file as it was kept, a page or a generated document as
  Markdown.

  Session authenticated (`:browser_authenticated`). The tenant is the
  `tenant_id` parameter or the user's current one; the document is read as
  the user under its own policy, so one the user cannot read is a 404, as
  one that does not exist. A file is always sent as an attachment with
  `x-content-type-options: nosniff`, so an uploaded page is never shown in
  the product's origin.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Conversations.Threads

  def download(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user
    tenant_id = present(params["tenant_id"]) || user.current_tenant_id

    with {:ok, %{} = document} <- tenant_id && Threads.get_document(tenant_id, user, id),
         {:ok, filename, type, body} <- content(document, tenant_id, user) do
      conn
      |> put_resp_content_type(type, nil)
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe(filename)}"))
      |> send_resp(200, body)
    else
      {:error, error} ->
        Logger.error("Documents: download of #{id} failed for user #{user.id}: #{inspect(error)}")
        conn |> put_status(:internal_server_error) |> text("The file could not be read.")

      _none ->
        Logger.warning("Documents: download of #{inspect(id)} found nothing for user #{user.id}")
        conn |> put_status(:not_found) |> text("No such file.")
    end
  end

  defp content(%{kind: :file} = document, tenant_id, user) do
    case Threads.get_document_data(tenant_id, user, document.id) do
      {:ok, %{data: data}} when is_binary(data) ->
        {:ok, document.name, document.media_type || "application/octet-stream", data}

      {:ok, _none} ->
        {:error, :no_data}

      {:error, error} ->
        {:error, error}
    end
  end

  defp content(document, _tenant_id, user) do
    with {:ok, text} <- Threads.text(document, user) do
      {:ok, ensure_md(document.name), "text/markdown", text}
    end
  end

  defp ensure_md(name), do: if(String.ends_with?(name, ".md"), do: name, else: name <> ".md")

  # A file name for a header: no quotes, backslashes or line breaks.
  defp safe(name), do: String.replace(name, ~r/["\\\r\n]/, "_")

  defp present(""), do: nil
  defp present(value), do: value
end
