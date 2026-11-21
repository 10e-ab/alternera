defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionDrifts do
  @moduledoc """
  What the APIs tab (`PipelinesLive.ApiDefinitionsTab`) holds of each
  definition's drift, and the rule for when one is read again.

  A drift report (`ApiDefinitions.Drift.report/2`, the saved side) is made
  from four things: the definition's row (its document, base path, hosts
  and name), the hostnames of the reverse site it names, the tenant's
  pipelines and the tenant's registry schemas. A value is held with its
  **basis**, what those were when the report was started:

    * the definition's `revision` and `updated_at` (every save of the row
      moves `updated_at`);
    * the site's hostnames as the tab's site list has them (`:own` for a
      definition with hosts of its own);
    * the **epoch**, a count `expire/1` moves on when a pipeline or a
      schema of the tenant was written.

  A held value is **fresh** while its basis is the one the definition has
  now, and only a value that is not fresh is read again (`stale/3`). So
  the list read again after an example was saved or moved, which changes
  none of the four, makes no report. What is never fresh, and so is read
  at every chance (each list read, each time its row is opened): a report
  that failed (`:error`), and a definition whose site is not in the tab's
  site list (the user may not read it, or it is gone), since its
  hostnames cannot be compared.

  A value is taken (`put/5`) only while the basis it was started with is
  still the definition's: a report that was started before a pipeline
  write and arrives after the next one was started does not replace it.

  The site's hostnames are compared from the tab's own read of the sites,
  made with every list read. No message tells the tab that a site
  changed, so such a change reaches the drift with the next list read, as
  it did before values were kept.
  """

  @type value :: :library | {:ok, map()} | :error
  @type basis :: term()
  @type t :: %{
          values: %{String.t() => value()},
          bases: %{String.t() => basis()},
          epoch: non_neg_integer()
        }

  @doc "Nothing held."
  @spec new() :: t()
  def new, do: %{values: %{}, bases: %{}, epoch: 0}

  @doc "The value held for definition `id`: nil when none was read yet."
  @spec get(t(), String.t()) :: value() | nil
  def get(drifts, id), do: Map.get(drifts.values, id)

  @doc """
  Every held value is stale from here on: a pipeline or a schema of the
  tenant was written. The values stay, to show until they are read again.
  """
  @spec expire(t()) :: t()
  def expire(drifts), do: %{drifts | epoch: drifts.epoch + 1}

  @doc "What `definition`'s drift is made from now, as far as the tab can tell (the moduledoc)."
  @spec basis(t(), map(), [map()]) :: basis()
  def basis(drifts, definition, sites),
    do: {definition.revision, definition.updated_at, site_hosts(definition, sites), drifts.epoch}

  defp site_hosts(%{reverse_site_id: site_id}, sites) when is_binary(site_id) do
    case Enum.find(sites, &(&1.id == to_string(site_id))) do
      %{hostnames: hostnames} -> {:site, hostnames}
      nil -> :unknown
    end
  end

  defp site_hosts(_definition, _sites), do: :own

  @doc "Whether the value held for `definition` is still the one a report would give."
  @spec fresh?(t(), map(), [map()]) :: boolean()
  def fresh?(drifts, definition, sites) do
    case basis(drifts, definition, sites) do
      {_revision, _updated_at, :unknown, _epoch} ->
        false

      basis ->
        Map.fetch(drifts.bases, definition.id) == {:ok, basis} and
          Map.get(drifts.values, definition.id) not in [nil, :error]
    end
  end

  @doc "The definitions to read the drift of, each with the basis to hand `put/5` with the result."
  @spec stale(t(), [map()], [map()]) :: [{map(), basis()}]
  def stale(drifts, definitions, sites) do
    for definition <- definitions,
        not fresh?(drifts, definition, sites),
        do: {definition, basis(drifts, definition, sites)}
  end

  @doc """
  `value`, read on `basis`, held for `definition`, when `basis` is still
  the definition's (the moduledoc); otherwise `drifts` as it was.
  """
  @spec put(t(), map(), [map()], value(), basis()) :: t()
  def put(drifts, definition, sites, value, basis) do
    if basis == basis(drifts, definition, sites) do
      %{
        drifts
        | values: Map.put(drifts.values, definition.id, value),
          bases: Map.put(drifts.bases, definition.id, basis)
      }
    else
      drifts
    end
  end

  @doc "`:error` for each of `definitions` whose value is not fresh: their read stopped."
  @spec fail(t(), [map()], [map()]) :: t()
  def fail(drifts, definitions, sites) do
    failed = for {definition, _basis} <- stale(drifts, definitions, sites), do: definition.id

    %{
      drifts
      | values: Map.merge(drifts.values, Map.new(failed, &{&1, :error})),
        bases: Map.drop(drifts.bases, failed)
    }
  end

  @doc "What is held, less the definitions that are not among `ids`."
  @spec keep(t(), [String.t()]) :: t()
  def keep(drifts, ids),
    do: %{drifts | values: Map.take(drifts.values, ids), bases: Map.take(drifts.bases, ids)}
end
