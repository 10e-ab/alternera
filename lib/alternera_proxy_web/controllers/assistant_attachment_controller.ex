defmodule AlterneraProxyWeb.AssistantAttachmentController do
  @moduledoc """
  Serves a file a user attached to a message to the assistant
  (`AlterneraProxy.Assistant.Attachment`), for the sidebar's transcript: a
  picture shown in place, a PDF or a text file as a download.

  Session authenticated (`:browser_authenticated`); the read policy lets
  only the conversation's own user read it, so anyone else gets a 404, as
  does an id that is not one. The media type is the one
  `Assistant.Attachments` settled from the bytes, never the browser's;
  `nosniff` and a sandboxing Content-Security-Policy keep the browser from
  reading the file as anything else.
  """

  use AlterneraProxyWeb, :controller

  require Logger

  alias AlterneraProxy.Assistant.Attachment

  def show(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    case Ecto.UUID.cast(id) do
      {:ok, id} -> serve(conn, user, id)
      :error -> not_found(conn)
    end
  end

  defp serve(conn, user, id) do
    case Ash.get(Attachment, id, actor: user) do
      {:ok, attachment} ->
        conn
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
        |> put_resp_header("cache-control", "private, max-age=86400")
        |> deliver(attachment)

      {:error, error} ->
        Logger.warning(
          "[AssistantAttachmentController] attachment #{id} refused to user #{user.id}: " <>
            Exception.message(error)
        )

        not_found(conn)
    end
  end

  # The type is one `Attachments.signature/1` read from the bytes (PNG,
  # JPEG, GIF or WebP, never SVG or HTML), served with `nosniff` and a
  # sandboxing CSP.
  # sobelow_skip ["XSS.ContentType"]
  defp deliver(conn, %{kind: :image} = attachment) do
    conn
    |> put_resp_content_type(attachment.media_type, nil)
    |> put_resp_header("content-disposition", disposition("inline", attachment.name))
    |> send_resp(200, attachment.data)
  end

  defp deliver(conn, attachment) do
    content_type =
      if attachment.kind == :text, do: "text/plain; charset=utf-8", else: attachment.media_type

    send_download(conn, {:binary, attachment.data},
      filename: attachment.name,
      content_type: content_type
    )
  end

  defp disposition(type, name) do
    # The plain filename stays ASCII; filename* carries the real one.
    ascii = String.replace(name, ~r/[^A-Za-z0-9._\- ]/u, "_")

    ~s(#{type}; filename="#{ascii}"; filename*=UTF-8''#{URI.encode(name, &URI.char_unreserved?/1)})
  end

  defp not_found(conn), do: conn |> put_status(:not_found) |> text("No such attachment.")
end
