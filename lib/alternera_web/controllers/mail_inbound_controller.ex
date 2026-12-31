defmodule AlterneraWeb.MailInboundController do
  @moduledoc """
  `POST /api/mail/inbound` (plan 072 phase 8): a mail server hands on one
  raw message (RFC 5322) as the request body, with these headers:

    * `Alternera-Mail-Secret`: the installation's secret
      (`ALTERNERA_MAIL_INBOUND_SECRET`), which says the caller is the mail
      server;
    * `Alternera-Mail-Recipient`: the address or addresses of the envelope
      (`RCPT TO`) the server took the mail for, separated by commas or in
      several headers. The mail goes to the systems and requests these name
      (`Conversations.Inbound`), whatever its own To and Cc say;
    * `Alternera-Mail-Dmarc`: the server's DMARC verdict on the mail. Only
      `pass` is taken: the sender's domain vouches for the `From:` address,
      which the conversation shows as the author.

  The secret proves the server and not the mail, whose own headers are the
  sender's to write: hence the two others, which only the server can say.

  Answers 202 with what it was added to, 422 when the mail is refused (no
  DMARC pass, no recipient that names anything here, not one sender, an
  automatic reply, or it cannot be read), 429 past an hourly limit
  (`Conversations.MailLimits`: hand it on again later), 400 without a header, 401 on a
  wrong secret and 503 when no secret is set. Each refusal is logged with
  its reason. The body is read up to 25 MB, and only once the headers are
  right.
  """

  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Conversations.Inbound

  @max_bytes 25_000_000

  def create(conn, _params) do
    with {:ok, secret} <- secret(),
         :ok <- check(conn, secret),
         {:ok, recipients} <- recipients(conn),
         :ok <- authentic(conn, recipients),
         {:ok, raw, conn} <- read_all(conn, "") do
      case Inbound.receive_mail(raw, recipients) do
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

        {:error, :no_sender} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "The mail does not name one sender."})

        {:error, :automatic_reply} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Automatic replies are not taken."})

        # Not for good: the mail server keeps it and tries again.
        {:error, :too_many} ->
          conn
          |> put_status(:too_many_requests)
          |> json(%{error: "Too many mails in the last hour. Try again later."})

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

      {:error, {:no_header, name}} ->
        Logger.warning(
          "Inbound mail refused: no #{name} header from #{:inet.ntoa(conn.remote_ip)}"
        )

        conn |> put_status(:bad_request) |> json(%{error: "The header #{name} is missing."})

      {:error, {:not_authentic, verdict, recipients}} ->
        Logger.warning(
          "Inbound mail refused: its DMARC verdict is #{inspect(verdict)}, not pass " <>
            "(for #{inspect(recipients)})"
        )

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "The sender could not be verified: DMARC did not pass."})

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
        {:error, {:no_header, "Alternera-Mail-Secret"}}

      [given | _] ->
        if byte_size(given) == byte_size(secret) and Plug.Crypto.secure_compare(given, secret),
          do: :ok,
          else: {:error, :wrong_secret}
    end
  end

  defp recipients(conn) do
    conn
    |> get_req_header("alternera-mail-recipient")
    |> Enum.flat_map(&Inbound.addresses/1)
    |> Enum.map(& &1.address)
    |> Enum.uniq()
    |> case do
      [] -> {:error, {:no_header, "Alternera-Mail-Recipient"}}
      recipients -> {:ok, recipients}
    end
  end

  # Two verdicts that disagree are none.
  defp authentic(conn, recipients) do
    case get_req_header(conn, "alternera-mail-dmarc") do
      [] ->
        {:error, {:no_header, "Alternera-Mail-Dmarc"}}

      given ->
        if Enum.all?(given, &(&1 |> String.trim() |> String.downcase() == "pass")),
          do: :ok,
          else: {:error, {:not_authentic, Enum.join(given, ", "), recipients}}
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
