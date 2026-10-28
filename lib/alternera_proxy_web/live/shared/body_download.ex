defmodule AlterneraProxyWeb.Live.Shared.BodyDownload do
  @moduledoc """
  The file-stored body of an HTTP exchange, prepared for the "Download"
  button of the monitor and the search page.

  A download is a body leaving the server whole, so it passes the tenant's
  masking like a body shown on screen (`AlterneraProxy.BodyEgress`):

    * A viewer `AlterneraProxy.MaskingAccess.unmasked?/2` allows gets the
      stored bytes. This follows the permission and not the page's reveal
      toggle: a download is a deliberate act.
    * Anyone else gets the body decompressed when it is compressed at rest
      and masked by the tenant's `mask_body_patterns`. A compressed body
      that cannot be decompressed while patterns apply is refused. A binary
      body cannot be masked and passes as stored.

  Every failure is logged here, once; the caller shows the message.
  """

  require Logger

  alias AlterneraProxy.BodyEgress
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Proxy.HttpExchange

  @type payload :: %{String.t() => String.t()}

  @doc """
  The `download` push-event payload for the `type` body (`"probe"` is the
  request, `"response"` the response) of exchange `record_id`, read as
  `actor` in `tenant_id`.

  Returns `:ignore` for a record the actor cannot read (nothing is shown,
  as before), and `{:error, message}` with the text for the page's error
  notification otherwise.
  """
  @spec prepare(String.t(), String.t(), term(), String.t() | nil) ::
          {:ok, payload()} | {:error, String.t()} | :ignore
  def prepare(record_id, type, actor, tenant_id) do
    with {:ok, body_type} <- body_type(type),
         {:ok, exchange} <- read_exchange(record_id, actor, tenant_id) do
      prepare_body(exchange, body_type, MaskingAccess.scope(actor, tenant_id))
    end
  end

  defp body_type("probe"), do: {:ok, :request}
  defp body_type("request"), do: {:ok, :request}
  defp body_type("response"), do: {:ok, :response}

  defp body_type(other) do
    Logger.warning("[BodyDownload] Ignoring download of unknown body type #{inspect(other)}")
    :ignore
  end

  defp read_exchange(_record_id, nil, _tenant_id) do
    Logger.warning("[BodyDownload] Refused body download: no signed-in user")
    :ignore
  end

  defp read_exchange(_record_id, _actor, nil) do
    Logger.warning("[BodyDownload] Refused body download: no tenant selected")
    :ignore
  end

  defp read_exchange(record_id, actor, tenant_id) do
    case Ash.get(HttpExchange, record_id, actor: actor, tenant: tenant_id) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Logger.warning(
          "[BodyDownload] Exchange #{inspect(record_id)} not readable for download: " <>
            inspect(error)
        )

        :ignore
    end
  end

  defp prepare_body(exchange, body_type, scope) do
    fields = BodyEgress.body_fields(exchange, body_type)

    case fields do
      %{storage_type: :file, storage_file_path: path} when is_binary(path) ->
        download_file(path, fields, scope, exchange.id)

      %{storage_type: storage_type} when storage_type in [:inline_text, :inline_binary] ->
        Logger.warning(
          "[BodyDownload] Download requested for the inline #{body_type} body of exchange " <>
            "#{exchange.id}"
        )

        {:error, "Download not available for inline content"}

      _other ->
        Logger.warning(
          "[BodyDownload] Exchange #{exchange.id} has no downloadable #{body_type} body"
        )

        {:error, "Cannot download body content"}
    end
  end

  defp download_file(path, fields, scope, exchange_id) do
    with {:ok, stored} <- retrieve(path, exchange_id),
         {:ok, content} <- egress(stored, fields, scope, exchange_id) do
      {:ok,
       %{
         "content" => Base.encode64(content),
         "filename" => Path.basename(path),
         "content_type" => fields.content_type || "application/octet-stream"
       }}
    end
  end

  defp retrieve(path, exchange_id) do
    case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      {:ok, content} ->
        {:ok, content}

      {:error, reason} ->
        Logger.error(
          "[BodyDownload] Failed to read the body file of exchange #{exchange_id} " <>
            "(#{path}): #{inspect(reason)}"
        )

        {:error, "Failed to read body file from disk"}
    end
  end

  # The stored bytes for a viewer who may see them; decompressed, then
  # masked, for everyone else.
  defp egress(stored, _fields, :unmasked, _exchange_id), do: {:ok, stored}

  defp egress(stored, fields, scope, exchange_id) do
    case BodyEgress.decompress(stored, fields, scope) do
      {:ok, content, _decompressed?} ->
        {masked, _masked?} = BodyEgress.mask_text(content, fields, scope)
        {:ok, masked}

      {:error, message} ->
        Logger.error(
          "[BodyDownload] Refused the body download of exchange #{exchange_id}: #{message}"
        )

        {:error, message}
    end
  end
end
