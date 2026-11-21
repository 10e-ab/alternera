defmodule AlterneraProxyWeb.Components.SaveAsExample do
  @moduledoc """
  An exchange's **Save as example** (the Actions menu of the Monitor's and
  Search's rows): the recorded request with its response opens a new
  example's tab of the operation it is for, filled in from it
  (`Workbench.ExampleItem.open_from/4`, which finds the definition and the
  operation and masks as the tenant does).

  A body the recording cut is not taken (`ApiExamples.SaveAs.request_of/1`).
  A refusal
  (no definition covers the host, no operation, the exchange is gone, no
  Workbench) is shown as an error notice and logged.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiExamples.SaveAs
  alias AlterneraProxy.Pipelines.Preview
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
         :ok <- ExampleItem.open_from(socket, tenant_id, user, SaveAs.request_of(exchange)) do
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
end
