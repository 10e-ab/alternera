defmodule AlterneraProxy.Resource.Transformers.AddCacheChange do
  @moduledoc """
  For a resource with `cache` on, adds `AlterneraProxy.Resource.Changes.NotifyHost`
  to every create, update and destroy, so a committed write drops the record
  from the proxy's lookup cache on every node. A resource without the cache
  reads the database on every lookup and needs no notice.
  """

  use Spark.Dsl.Transformer

  alias AlterneraProxy.Resource.Changes.NotifyHost
  alias AlterneraProxy.Resource.Info
  alias Spark.Dsl.Transformer

  @impl true
  def before?(Ash.Resource.Transformers.ValidationsAndChangesForType), do: true
  def before?(_), do: false

  @impl true
  def transform(dsl) do
    case Info.cache(dsl) do
      nil ->
        {:ok, dsl}

      _cache ->
        entity =
          Transformer.build_entity!(Ash.Resource.Dsl, [:changes], :change,
            change: NotifyHost,
            on: [:create, :update, :destroy]
          )

        {:ok, Transformer.add_entity(dsl, [:changes], entity, type: :append)}
    end
  end
end
