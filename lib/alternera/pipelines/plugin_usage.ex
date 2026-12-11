defmodule Alternera.Pipelines.PluginUsage do
  @moduledoc """
  Which stored pipelines hold steps of which plugins, across tenants or in
  one: what an admin is told before turning a plugin off, and what
  `mix alternera.plugin remove` warns about.

  A step counts wherever it sits in a pipeline's sections (Before,
  Implementation, After, On error), inside constructs included
  (`Pipelines.Node.steps_in/1`), and whether it is disabled or not: a
  disabled step still holds its settings and comes back when enabled. A
  pipeline whose released revision is not its stored one counts the
  plugins of both, since the release runs the older one.
  Read with one query on the table (and one read per such revision), without an actor, so that the
  installation's admin page and a mix task see every tenant.
  """

  import Ecto.Query

  require Logger

  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Revisions
  alias Alternera.Repo

  @sections ["before", "implementation", "after", "on_error"]

  @typedoc "A pipeline that holds steps of a plugin, with its tenant."
  @type pipeline :: %{
          id: String.t(),
          name: String.t(),
          tenant_id: String.t(),
          tenant_name: String.t() | nil,
          tenant_slug: String.t() | nil
        }

  @doc """
  The pipelines that hold a step of each of `plugin_ids`, by plugin id;
  an id no pipeline uses maps to `[]`. `opts`: `:tenant_id` for one
  tenant's. `{:error, reason}` when the database cannot be read (logged).
  """
  @spec pipelines_using([String.t()], keyword()) ::
          {:ok, %{String.t() => [pipeline()]}} | {:error, term()}
  def pipelines_using(plugin_ids, opts \\ []) when is_list(plugin_ids) do
    wanted = MapSet.new(plugin_ids)
    empty = Map.new(plugin_ids, &{&1, []})

    rows = Repo.all(query(Keyword.get(opts, :tenant_id)))

    found =
      for row <- rows,
          id <- Enum.uniq(plugins_in(row) ++ released_plugins(row)),
          MapSet.member?(wanted, id),
          reduce: empty do
        acc -> Map.update!(acc, id, &[pipeline(row) | &1])
      end

    {:ok, Map.new(found, fn {id, pipelines} -> {id, Enum.sort_by(pipelines, &sort_key/1)} end)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error("Could not read which pipelines use plugins: #{Exception.message(error)}")
      {:error, error}
  end

  @doc "The plugin ids a stored pipeline's sections hold steps of, each once."
  @spec plugins_in(map()) :: [String.t()]
  def plugins_in(pipeline) when is_map(pipeline) do
    @sections
    |> Enum.flat_map(fn section ->
      pipeline
      |> section(section)
      |> List.wrap()
      |> Node.steps_in()
      |> Enum.map(&Node.step_kind/1)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp section(pipeline, section),
    do: Map.get(pipeline, section) || Map.get(pipeline, String.to_existing_atom(section))

  defp query(tenant_id) do
    base =
      from(p in "pipelines",
        left_join: t in "tenants",
        on: t.id == p.tenant_id,
        select: %{
          "id" => type(p.id, Ecto.UUID),
          "name" => p.name,
          "tenant_id" => type(p.tenant_id, Ecto.UUID),
          "tenant_name" => t.name,
          "tenant_slug" => t.slug,
          "before" => p.before,
          "implementation" => p.implementation,
          "after" => p.after,
          "on_error" => p.on_error,
          "revision" => p.revision,
          "released_revision" => p.released_revision
        }
      )

    case tenant_id do
      nil -> base
      tenant_id -> where(base, [p], p.tenant_id == type(^tenant_id, Ecto.UUID))
    end
  end

  # A pipeline whose released revision is not its stored one runs that
  # revision: a plugin the draft dropped may still run there.
  defp released_plugins(%{"released_revision" => released, "revision" => current} = row)
       when is_integer(released) and released != current do
    case Revisions.fetch(row["tenant_id"], row["id"], released) do
      {:ok, pipeline, _saved_at} -> plugins_in(Map.from_struct(pipeline))
      # A failed read is logged by `fetch/3`; a revision no version holds has nothing to add.
      {:error, _reason} -> []
    end
  end

  defp released_plugins(_row), do: []

  defp pipeline(row) do
    %{
      id: row["id"],
      name: row["name"],
      tenant_id: row["tenant_id"],
      tenant_name: row["tenant_name"],
      tenant_slug: row["tenant_slug"]
    }
  end

  defp sort_key(pipeline), do: {pipeline.tenant_name || "", pipeline.name || ""}
end
