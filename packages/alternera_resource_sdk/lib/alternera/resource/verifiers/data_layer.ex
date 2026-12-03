defmodule Alternera.Resource.Verifiers.DataLayer do
  @moduledoc """
  Rule 2: AshPostgres on `Alternera.Resource.Repo`, in the package's
  schema `resources_<package id>`.
  """

  alias Alternera.Resource.Verifiers
  alias AshPostgres.DataLayer.Info, as: PostgresInfo

  @rule "2 (data layer)"

  @doc false
  def check(_dsl, nil) do
    {:error,
     Verifiers.message(
       @rule,
       "the resource must `use Alternera.Resource`, which sets its data layer"
     )}
  end

  def check(dsl, %{schema: schema}) do
    data_layer = Ash.DataLayer.data_layer(dsl)

    {repo, actual_schema} =
      if data_layer == AshPostgres.DataLayer,
        do: {PostgresInfo.repo(dsl, :mutate), PostgresInfo.schema(dsl)},
        else: {nil, nil}

    if data_layer == AshPostgres.DataLayer and repo == Alternera.Resource.Repo and
         actual_schema == schema do
      :ok
    else
      {:error,
       Verifiers.message(
         @rule,
         "the resource must use AshPostgres on Alternera.Resource.Repo in schema " <>
           "#{inspect(schema)} (found #{inspect(data_layer)}, repo #{inspect(repo)}, " <>
           "schema #{inspect(actual_schema)})"
       )}
    end
  end
end
