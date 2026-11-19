defmodule AlterneraProxyWeb.Components.SaveAsExample do
  @moduledoc """
  An exchange's **Save as example** (the Actions menu of the Monitor's and
  Search's rows): the recorded request with its response opens a new
  example's tab of the operation it is for, filled in from it
  (`Workbench.ExampleItem.open_from/4`, which finds the definition and the
  operation and masks as the tenant does).

  A body the recording cut (`*_is_truncated`, a capture that failed) is not
  taken: an example of half a body would read as the whole one. A refusal
  (no definition covers the host, no operation, the exchange is gone, no
  Workbench) is shown as an error notice and logged.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Testing.ResponseDiffer
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.Workbench.ExampleItem

  @doc """
  Opens the example's tab for exchange `exchange_id`, read as `user` in
  `tenant_id`; `source` names the caller in the log.
  """
  @spec start(Phoenix.LiveView.Socket.t(), String.t(), term(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def start(socket, exchange_id, user, tenant_id, source) do
    with {:ok, uuid} <- cast(exchange_id),
         {:ok, exchange} <- load(uuid, user, tenant_id),
         :ok <- ExampleItem.open_from(socket, tenant_id, user, request(exchange)) do
      socket
    else
      {:error, reason} ->
        Logger.warning("#{source}: Save as example of #{exchange_id} refused: #{reason}")
        NotificationHelpers.notify_error(socket, reason)
    end
  end

  defp cast(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "#{inspect(exchange_id)} is not an exchange id"}
    end
  end

  defp load(exchange_id, user, tenant_id) do
    case Preview.load_exchange(exchange_id, user, tenant_id) do
      {:ok, exchange} -> {:ok, exchange}
      :gone -> {:error, "The exchange is no longer stored"}
      # Logged by `load_exchange/3`.
      :error -> {:error, "The exchange could not be read"}
    end
  end

  @doc false
  # The request and response `ApiExamples.SaveAs.find/3` takes, from a
  # recorded exchange.
  def request(exchange) do
    %{
      method: exchange.method,
      url: exchange.url,
      headers: pairs(exchange.request_headers),
      body: whole(exchange, :request, &ResponseDiffer.request_body/1),
      response:
        exchange.status_code &&
          %{
            status: exchange.status_code,
            headers: pairs(exchange.response_headers),
            body: whole(exchange, :response, &ResponseDiffer.response_body/1)
          }
    }
  end

  defp whole(exchange, side, read) do
    cut? =
      Map.get(exchange, :"#{side}_is_truncated") == true or
        Map.get(exchange, :"#{side}_storage_type") == :capture_failed

    if cut?, do: nil, else: read.(exchange)
  end

  # Recorded headers are a map of a name to a value or a list of values.
  defp pairs(%{} = headers) do
    for {name, values} <- headers, value <- List.wrap(values), is_binary(value), do: {name, value}
  end

  defp pairs(_headers), do: []
end
