defmodule AlterneraWeb.MailInboundController do
  @moduledoc """
  `POST /api/mail/inbound` (plan 072 phase 8): a mail server hands on one
  raw message (RFC 5322) as the request body, with the header
  `Alternera-Mail-Secret` set to the installation's secret
  (`ALTERNERA_MAIL_INBOUND_SECRET`). The mail goes to the systems and
  requests its recipients name (`Conversations.Inbound`).

  Answers 202 with what it was added to, 422 when no recipient names
  anything here or the mail cannot be read, 400 without the header, 401 on
  a wrong secret and 503 when no secret is set. The body is read up to 25 MB.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Conversations.Inbound

  @max_bytes 25_000_000

  def create(conn, _params) do
    with {:ok, secret} <- secret(),
         :ok <- check(conn, secret),
         {:ok, raw, conn} <- read_all(conn, "") do
      case Inbound.receive_mail(raw) do
        {:ok, added} ->
          conn
          |> put_status(:accepted)
          |> json(%{
            added_to: Enum.map(added, fn %{subject: {kind, id}} -> %{kind: kind, id: id} end)
          })

        {:error, :no_recipient} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "No recipient names a system or a request here."})

        {:error, :unreadable} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "The mail could not be read."})
      end
    else
      {:error, :no_secret} ->
        Logger.error("Inbound mail refused: ALTERNERA_MAIL_INBOUND_SECRET is not set")

        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "Receiving mail is not set up."})

      {:error, :no_header} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "The header Alternera-Mail-Secret is missing."})

      {:error, :wrong_secret} ->
        Logger.warning(
          "Inbound mail refused: wrong Alternera-Mail-Secret from #{:inet.ntoa(conn.remote_ip)}"
        )

        conn |> put_status(:unauthorized) |> json(%{error: "Wrong secret."})

      {:error, :too_large} ->
        conn |> put_status(:request_entity_too_large) |> json(%{error: "The mail is over 25 MB."})

      {:error, reason} ->
        Logger.error("Inbound mail: reading the body failed: #{inspect(reason)}")
        conn |> put_status(:bad_request) |> json(%{error: "The body could not be read."})
    end
  end

  defp secret do
    case Application.get_env(:alternera, __MODULE__, [])[:secret] do
      secret when is_binary(secret) and secret != "" -> {:ok, secret}
      _ -> {:error, :no_secret}
    end
  end

  defp check(conn, secret) do
    case get_req_header(conn, "alternera-mail-secret") do
      [] ->
        {:error, :no_header}

      [given | _] ->
        if byte_size(given) == byte_size(secret) and Plug.Crypto.secure_compare(given, secret),
          do: :ok,
          else: {:error, :wrong_secret}
    end
  end

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn, length: 1_000_000) do
      {:ok, body, conn} ->
        all = acc <> body
        if byte_size(all) > @max_bytes, do: {:error, :too_large}, else: {:ok, all, conn}

      {:more, body, conn} ->
        all = acc <> body
        if byte_size(all) > @max_bytes, do: {:error, :too_large}, else: read_all(conn, all)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
