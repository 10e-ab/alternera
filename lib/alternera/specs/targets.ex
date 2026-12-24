defmodule Alternera.Specs.Targets do
  @moduledoc """
  The objects a spec points at (`Specs.Link`): which of a set of ids still
  exist in the tenant and under what name today.

  Reads here run without a policy within the tenant, as
  `Intakes.Links` reads what a request links to: they answer only "does
  this object of the tenant exist, and what is it called", which the
  spec's reader may know from the link itself; the object's own screen
  still applies its own rules.
  """

  require Ash.Query
  require Logger

  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline

  @sources %{system: ExternalSystem, pipeline: Pipeline, api_definition: ApiDefinition}
  @words %{system: "system", pipeline: "pipeline", api_definition: "API definition"}

  @doc "A kind in words."
  @spec word(atom()) :: String.t()
  def word(kind), do: Map.fetch!(@words, kind)

  @doc "A kind named in text or as an atom, or nil."
  @spec parse_kind(term()) :: :system | :pipeline | :api_definition | nil
  def parse_kind(kind) when is_atom(kind), do: if(Map.has_key?(@sources, kind), do: kind)

  def parse_kind(kind) when is_binary(kind),
    do: Enum.find(Map.keys(@sources), &(Atom.to_string(&1) == kind))

  def parse_kind(_kind), do: nil

  @doc """
  The current names of the objects of `kind` among `ids` that exist in the
  tenant, `%{id => name}`; an id that is gone is missing from the map.
  `{:error, _}` when the read failed (logged).
  """
  @spec names(String.t(), atom(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def names(_tenant_id, _kind, []), do: {:ok, %{}}

  def names(tenant_id, kind, ids) do
    ids = ids |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1))) |> Enum.uniq()

    @sources
    |> Map.fetch!(kind)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{&1.id, to_string(&1.name)})}

      {:error, error} ->
        Logger.error("Specs: failed to read #{kind} names in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end
end
