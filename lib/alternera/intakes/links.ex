defmodule Alternera.Intakes.Links do
  @moduledoc """
  The objects an intake links to and that answers name (spec 071): what
  each kind is called, where its screen is, and which of a set of ids still
  exist and under what name today.

  Reads here run as the system actor within the tenant: they answer only
  "does this object of the tenant exist, and what is it called", which the
  intake's reader may know from the link itself; the object's screen still
  applies its own rules.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Testing.Environment

  @kind_labels %{
    pipeline: "Pipeline",
    api_definition: "API definition",
    reverse_site: "Site",
    client: "Client",
    intake: "Intake"
  }

  @doc "A link kind's name on screen."
  def kind_label(kind) when is_atom(kind), do: Map.get(@kind_labels, kind, to_string(kind))

  def kind_label(kind) when is_binary(kind),
    do:
      Enum.find_value(@kind_labels, kind, fn {k, label} -> Atom.to_string(k) == kind && label end)

  @doc "A link kind named in text, or nil."
  def parse_kind(kind) when is_atom(kind), do: if(Map.has_key?(@kind_labels, kind), do: kind)

  def parse_kind(kind) when is_binary(kind),
    do: Enum.find(Map.keys(@kind_labels), &(Atom.to_string(&1) == kind))

  def parse_kind(_kind), do: nil

  @doc "The screen of a linked object or referenced record."
  @spec href(atom() | String.t(), String.t(), String.t()) :: String.t()
  def href(kind, id, tenant_id)
  def href(:pipeline, id, _tenant_id), do: "/pipelines/#{id}/flow"

  def href(:api_definition, id, _tenant_id),
    do: "/pipelines?" <> URI.encode_query(%{"pipelines_tab" => "apis", "api_definition" => id})

  def href(:reverse_site, _id, tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=reverse_sites"
  def href(:client, _id, tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=clients"
  def href(:intake, id, _tenant_id), do: "/requests/#{id}"
  def href(:system, id, _tenant_id), do: "/systems/#{id}"
  def href(:environment, _id, tenant_id), do: "/tenants/#{tenant_id}?tenants_tab=environments"
  def href(kind, id, tenant_id) when is_binary(kind), do: href(kind_atom(kind), id, tenant_id)

  @doc """
  The current names of the objects of `kind` among `ids` that still exist
  in the tenant: `%{id => name}`. An id that is gone is missing from the
  map. `{:error, _}` when the read failed (logged).
  """
  @spec names(String.t(), atom(), [String.t()]) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def names(_tenant_id, _kind, []), do: {:ok, %{}}

  def names(tenant_id, kind, ids) do
    ids = ids |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1))) |> Enum.uniq()
    {resource, name_field} = source(kind)

    resource
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, name_field])
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, Map.new(rows, &{&1.id, to_string(Map.get(&1, name_field))})}

      {:error, error} ->
        Logger.error("Intake: failed to read #{kind} names in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "One object's current name, `{:ok, nil}` when it does not exist in the tenant."
  @spec name(String.t(), atom(), String.t()) :: {:ok, String.t() | nil} | {:error, term()}
  def name(tenant_id, kind, id) do
    with {:ok, names} <- names(tenant_id, kind, [id]), do: {:ok, Map.get(names, id)}
  end

  @doc """
  The records the tenant has of a reference kind, for a picker:
  `[{name, id}]` by name.
  """
  @spec options(String.t(), atom()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def options(tenant_id, kind) do
    {resource, name_field} = source(kind)

    resource
    |> Ash.Query.select([:id, name_field])
    |> Ash.Query.sort([{name_field, :asc}])
    |> Ash.Query.limit(1000)
    |> Ash.read(actor: Alternera.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok, Enum.map(rows, &{to_string(Map.get(&1, name_field)), &1.id})}

      {:error, error} ->
        Logger.error("Intake: failed to list #{kind} options in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "The resource and name attribute behind a kind."
  def source(:pipeline), do: {Pipeline, :name}
  def source(:api_definition), do: {ApiDefinition, :name}
  def source(:reverse_site), do: {ReverseSite, :name}
  # A client by the name people see, unique in its tenant like the others.
  def source(:client), do: {Client, :display_name}
  def source(:intake), do: {Intake, :title}
  def source(:system), do: {ExternalSystem, :name}
  def source(:environment), do: {Environment, :name}
  def source(kind) when is_binary(kind), do: source(kind_atom(kind))

  @all_kinds [:pipeline, :api_definition, :reverse_site, :client, :intake, :system, :environment]

  # A kind or a reference field's type named in text; raises on any other,
  # never making an atom from input.
  defp kind_atom(kind),
    do:
      Enum.find(@all_kinds, &(Atom.to_string(&1) == kind)) ||
        raise(ArgumentError, "unknown kind #{inspect(kind)}")
end
