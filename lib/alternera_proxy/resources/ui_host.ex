defmodule AlterneraProxy.Resources.UIHost do
  @moduledoc """
  The proxy's side of `AlterneraProxy.Resource.UI.Host`: a resource
  package's components read and write records through
  `AlterneraProxy.Resources.Records`, exactly as the Resources page does
  (policies, history, cache drops, logged errors), and message each other
  over `AlterneraProxy.PubSub`, so a broadcast reaches every node.

  A component's context is reduced to the `%{tenant_id, actor}` Records
  takes; nothing else in it reaches a query.
  """

  @behaviour AlterneraProxy.Resource.UI.Host

  require Logger

  alias AlterneraProxy.Resources.Query
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry

  @impl true
  def list(ctx, module, opts) do
    with {:ok, entry} <- entry(module) do
      rctx = records_ctx(ctx)
      search_in = opts |> Keyword.get(:search_in) |> search_in(entry)
      {:ok, where} = Query.simple(entry, rctx, Keyword.get(opts, :search), search_in)

      Records.list(
        entry,
        rctx,
        opts
        |> Keyword.take([:filter, :sort, :limit, :offset])
        |> Keyword.update(:filter, %{}, &Map.new(&1, fn {k, v} -> {to_string(k), v} end))
        |> Keyword.put(:where, where)
      )
    end
  end

  defp search_in(nil, entry), do: Query.default_search_in(entry)
  defp search_in(fields, _entry), do: Enum.map(fields, &to_string/1)

  @impl true
  def get(ctx, module, ref), do: with_entry(module, &Records.get(&1, records_ctx(ctx), ref))

  @impl true
  def create(ctx, module, params),
    do: with_entry(module, &Records.create(&1, records_ctx(ctx), params))

  @impl true
  def update(ctx, module, record, params),
    do: with_entry(module, &Records.update(&1, records_ctx(ctx), record, params))

  @impl true
  def delete(ctx, module, record),
    do: with_entry(module, &Records.delete(&1, records_ctx(ctx), record))

  @impl true
  def versions(ctx, module, id),
    do: with_entry(module, &Records.versions(&1, records_ctx(ctx), id))

  @impl true
  def restore(ctx, module, version),
    do: with_entry(module, &Records.restore(&1, records_ctx(ctx), version))

  @impl true
  def field_errors(error), do: Records.field_errors(error)

  @impl true
  def broadcast(topic, message) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      topic,
      {:alternera_resource_ui_broadcast, topic, message}
    )
  end

  @doc "Subscribes the calling LiveView to a scoped topic `AlterneraProxy.Resource.UI.subscribe/2` asked for."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(topic), do: Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, topic)

  @doc "Whether the calling process already hears `topic` through `subscribe/1`."
  @spec subscribed?(String.t()) :: boolean()
  def subscribed?(topic), do: topic in Elixir.Registry.keys(AlterneraProxy.PubSub, self())

  @doc "Drops a subscription `subscribe/1` made, when the page that asked is gone."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(topic), do: Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, topic)

  defp with_entry(module, fun) do
    with {:ok, entry} <- entry(module), do: fun.(entry)
  end

  defp entry(module) do
    case Enum.find(Registry.all(), &(&1.module == module)) do
      nil ->
        Logger.error("Resource UI asked for #{inspect(module)}, which this build does not host")
        {:error, :not_hosted}

      entry ->
        {:ok, entry}
    end
  end

  defp records_ctx(ctx), do: %{tenant_id: ctx.tenant_id, actor: ctx.actor}
end
