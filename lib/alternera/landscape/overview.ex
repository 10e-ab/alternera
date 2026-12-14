defmodule Alternera.Landscape.Overview do
  @moduledoc """
  What the Systems pages read about traffic in one go, off the LiveView
  process: the recorded calls (`Landscape.Calls`), the connections
  (`Landscape.Traffic`) and the names of the pipelines and sites the calls
  went through (`Landscape.Links.read_objects/1`).

  Read only after the caller's own read of the systems succeeded, since the
  objects are read as the system (see `Landscape.Links`).
  """

  alias Alternera.Landscape.Calls
  alias Alternera.Landscape.Links
  alias Alternera.Landscape.Matcher
  alias Alternera.Landscape.Traffic

  @type t :: %{
          calls: Calls.t(),
          rows: [map()],
          objects: map(),
          pipeline_names: %{String.t() => String.t()},
          site_names: %{String.t() => String.t()}
        }

  @doc """
  Reads the window `from..to` for the tenant. `bucket` is the step of the
  calls' series.
  """
  @spec read(String.t(), Matcher.t(), DateTime.t(), DateTime.t(), :hour | :day) ::
          {:ok, t()} | {:error, term()}
  def read(tenant_id, matcher, from, to, bucket \\ :day) do
    with {:ok, calls} <- Calls.read(tenant_id, matcher, from, to, bucket),
         {:ok, rows} <- Traffic.read(tenant_id, from, to) do
      objects = Links.read_objects(tenant_id)

      {:ok,
       %{
         calls: calls,
         rows: rows,
         objects: objects,
         pipeline_names: names(objects, :pipelines),
         site_names: names(objects, :reverse_sites)
       }}
    end
  end

  @doc "The window of the last `days` days, ending now."
  @spec window(pos_integer()) :: {DateTime.t(), DateTime.t()}
  def window(days) do
    to = DateTime.utc_now()
    {DateTime.add(to, -days * 86_400, :second), to}
  end

  defp names(objects, kind) do
    case Map.get(objects, kind) do
      {:ok, list} -> Map.new(list, &{&1.id, &1.name})
      _ -> %{}
    end
  end
end
