defmodule AlterneraWeb.Live.Shared.ExchangeDetail do
  @moduledoc """
  An HTTP exchange as its details show it (`HttpExchangeComponents.http_exchange_details/1`):
  bodies, headers and the calculations the details read, under the viewer
  (`actor`) and the tenant, with the proxy user's name, the usage plan's
  (`RecordedCaller.put_plan_name/2`) and what the pipelines changed (`ExchangePipelineChanges.put/3`). Masking is the
  components' at render.

  Read by the monitor's HTTP tab for an expanded row (which adds the call
  count and the trace on top) and for a member opened in the trace modal,
  and by the Workbench's trace item (`AlterneraWeb.Workbench.TraceItem`)
  for a member opened there.
  """

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedCaller
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Live.Shared.ExchangePipelineChanges

  @loads [
    :proxy_user,
    :request_text_body,
    :request_binary_body,
    :response_text_body,
    :response_binary_body,
    :request_headers,
    :response_headers,
    :query_params,
    # Calculations the detail reads (derived from stored columns)
    :user_agent,
    :pipelines_applied,
    :test_executed
  ]

  @doc """
  Reads exchange `exchange_id` as `current_user` in `tenant_id`:
  `{:ok, exchange}`, or the read's `{:error, error}` for the caller to log.
  """
  @spec load(String.t(), term(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def load(exchange_id, current_user, tenant_id) do
    with {:ok, db_exchange} <-
           Ash.get(HttpExchange, exchange_id, actor: current_user, tenant: tenant_id),
         {:ok, loaded_exchange} <-
           Ash.load(db_exchange, @loads, actor: current_user, tenant: tenant_id) do
      {:ok,
       loaded_exchange
       |> Map.put(:proxy_user_name, proxy_user_name(loaded_exchange))
       |> RecordedCaller.put_plan_name(tenant_id)
       |> EnvironmentTag.put_environment(tenant_id)
       |> ExchangePipelineChanges.put(current_user, tenant_id)
       |> BlockedAddressNote.put_reverse_site_upstream(current_user, tenant_id)}
    end
  end

  @doc "The name of the exchange's proxy user, when one is loaded and named."
  @spec proxy_user_name(map()) :: String.t() | nil
  def proxy_user_name(%{proxy_user: %{name: name}}) when not is_nil(name), do: name
  def proxy_user_name(_exchange), do: nil
end
