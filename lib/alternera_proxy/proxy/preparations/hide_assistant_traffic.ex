defmodule AlterneraProxy.Proxy.Preparations.HideAssistantTraffic do
  @moduledoc """
  Leaves the assistant's own model calls (`AlterneraProxy.AssistantTraffic`)
  out of every exchange read made with the assistant's conversation key: an
  `Accounts.ApiKey` with a `conversation_id`, which is the actor of every MCP
  tool call a conversation makes.

  Installed in `HttpExchange`'s `preparations` block, so it covers every
  read action, a by-id `Ash.get` and the queries a count or the traffic
  timeline builds (`Ash.data_layer_query/1`). An exchange is the
  assistant's when its recorded request headers carry the marker; a row
  with no headers recorded is kept.

  A person, any other API key and the system actor read them as any other
  exchange: the monitor shows them.
  """

  use Ash.Resource.Preparation

  require Ash.Query
  require Logger

  alias AlterneraProxy.AssistantTraffic
  alias AlterneraProxy.Checks.ActorRoles
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemActor

  @impl true
  def prepare(query, _opts, context) do
    if conversation_key?(context.actor) do
      header = AssistantTraffic.header()

      # `jsonb_exists/2` rather than the `?` operator, which Ecto takes for
      # a parameter.
      Ash.Query.filter(
        query,
        fragment("coalesce(jsonb_exists(?, ?), false) = false", request_headers, ^header)
      )
    else
      query
    end
  end

  @doc """
  Whether `exchange_id` names one of the assistant's own model calls in
  `tenant_id`. False for an id that is not a UUID or names no exchange.
  A read error is logged and answers false: the tool call goes ahead and
  its own read, made with the conversation key, still leaves the exchange
  out (`prepare/3`), so the assistant is never told that an ordinary
  exchange is its own model call.
  """
  @spec assistant_exchange?(String.t() | nil, term()) :: boolean()
  def assistant_exchange?(tenant_id, exchange_id) when is_binary(exchange_id) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, id} ->
        HttpExchange
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.select([:id, :request_headers])
        |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
        |> case do
          {:ok, exchange} ->
            AssistantTraffic.exchange?(exchange)

          {:error, error} ->
            Logger.error(
              "[HideAssistantTraffic] could not read exchange #{id} of tenant " <>
                "#{inspect(tenant_id)}: #{inspect(error)}"
            )

            false
        end

      :error ->
        false
    end
  end

  def assistant_exchange?(_tenant_id, _exchange_id), do: false

  @doc "Whether `actor` reads with the assistant's conversation key."
  @spec conversation_key?(term()) :: boolean()
  def conversation_key?(actor) do
    case ActorRoles.api_key(actor) do
      %{conversation_id: id} when is_binary(id) -> true
      _other -> false
    end
  end
end
