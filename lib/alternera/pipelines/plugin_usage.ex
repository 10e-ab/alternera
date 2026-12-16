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

  `unavailable_steps/2` answers the narrower question asked before a
  plugin is turned off or removed: which enabled steps would stop running.
  A step that cannot be prepared fails the request under its error policy
  (`Runner`'s `visit_step/2`, `step_unavailable`), so each is marked
  `:failing`, `:skipped` when its policy is `continue`, or `:caught` when a
  try around it takes the failure. A Throttle or Circuit breaker container
  whose plugin goes counts too: it then refuses every call inside it. A
  disabled step, or one inside a disabled container, does not run either
  way and is left out. Each pipeline also lists the tenant's pipelines that
  call it, whose requests reach the same steps.
  """

  import Ecto.Query

  require Logger

  alias Alternera.Pipelines.Callers
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.Step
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

  @typedoc """
  A step (or a Throttle or Circuit breaker container) that would not run
  without its plugin: its id (or path, when it has no id) and what the
  request does at it: `:failing`, `:skipped` (its policy is `continue`) or
  `:caught` (a try around it has a catch that takes the failure and goes
  on).
  """
  @type unavailable_step :: %{label: String.t(), effect: :failing | :skipped | :caught}

  @typedoc """
  A pipeline with the steps that would not run, `pipeline()` with `:steps`
  and `:callers`, the tenant's other pipelines that call it.
  """
  @type affected :: %{
          id: String.t(),
          name: String.t(),
          tenant_id: String.t(),
          tenant_name: String.t() | nil,
          tenant_slug: String.t() | nil,
          steps: [unavailable_step()],
          callers: [%{id: String.t(), name: String.t()}]
        }

  @doc """
  The pipelines with enabled steps of any of `plugin_ids`, each with those
  steps marked (`unavailable_step()`) and the pipelines that call it
  (`Pipelines.Callers`): what turning the plugins off, or removing their
  package, would take down. A Throttle or Circuit breaker container whose
  plugin is among them counts as a step: without its plugin it refuses
  every call inside it. A pipeline's released revision counts too when it
  is not the stored one. `opts`: `:tenant_id` for one tenant's.
  `{:error, reason}` when the database cannot be read (logged).
  """
  @spec unavailable_steps([String.t()], keyword()) :: {:ok, [affected()]} | {:error, term()}
  def unavailable_steps(plugin_ids, opts \\ []) when is_list(plugin_ids) do
    wanted = MapSet.new(plugin_ids)
    rows = Repo.all(query(Keyword.get(opts, :tenant_id)))
    by_tenant = Enum.group_by(rows, & &1["tenant_id"])

    affected =
      for row <- rows,
          steps = merge_steps(enabled_steps(row, wanted) ++ released_steps(row, wanted)),
          steps != [],
          do:
            row
            |> pipeline()
            |> Map.put(:steps, steps)
            |> Map.put(:callers, callers(row, Map.get(by_tenant, row["tenant_id"], [])))

    {:ok, Enum.sort_by(affected, &sort_key/1)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error(
        "Could not read which steps use plugins #{inspect(plugin_ids)}: #{Exception.message(error)}"
      )

      {:error, error}
  end

  @doc "How many of `affected`'s steps fail requests, are skipped, and are caught."
  @spec counts([affected()]) :: %{
          failing: non_neg_integer(),
          skipped: non_neg_integer(),
          caught: non_neg_integer()
        }
  def counts(affected) do
    steps = Enum.flat_map(affected, & &1.steps)
    count = fn effect -> Enum.count(steps, &(&1.effect == effect)) end
    %{failing: count.(:failing), skipped: count.(:skipped), caught: count.(:caught)}
  end

  # The enabled steps and guard containers of `wanted`'s plugins, walking
  # every section with each node's path as `Node.flatten/3` gives it. A
  # disabled node is left out with what it holds. `caught` is what the
  # tries around a node take and go on from: `:any`, or the error types
  # their catches name. A step that cannot be prepared fails with
  # `step_unavailable`; a guard container whose plugin is gone refuses
  # with its kind's refusal (`Guards.Unprepared`).
  defp enabled_steps(pipeline, wanted) do
    Enum.flat_map(@sections, fn section ->
      pipeline |> section(section) |> List.wrap() |> walk(section, nil, wanted, [])
    end)
  end

  defp walk(nodes, parent, segment, wanted, caught) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {node, index} when is_map(node) ->
        if Node.disabled?(node),
          do: [],
          else: visit(node, Node.child_path(to_string(parent), segment, index), wanted, caught)

      _other ->
        []
    end)
  end

  defp walk(_other, _parent, _segment, _wanted, _caught), do: []

  defp visit(node, path, wanted, caught) do
    own =
      if MapSet.member?(wanted, plugin_of(node)),
        do: [%{label: Node.id(node) || path, effect: effect(node, caught)}],
        else: []

    inner =
      case Node.type(node) do
        :try ->
          catches = widen(caught, taken(node))

          Enum.flat_map(Node.children(node), fn
            {"try", list} -> walk(list, path, "try", wanted, catches)
            {segment, list} -> walk(list, path, segment, wanted, caught)
          end)

        _other ->
          Enum.flat_map(Node.children(node), fn {segment, list} ->
            walk(list, path, segment, wanted, caught)
          end)
      end

    own ++ inner
  end

  # A step's plugin, or the plugin a Throttle or Circuit breaker holds.
  defp plugin_of(node) do
    case Node.type(node) do
      :step -> Node.step_kind(node)
      kind when kind in [:throttle, :circuit_breaker] -> Node.around_plugin(kind)
      _other -> nil
    end
  end

  defp effect(node, caught) do
    cond do
      Node.type(node) == :step and Step.policy(node) == "continue" -> :skipped
      caught == :any or error_type(node) in caught -> :caught
      true -> :failing
    end
  end

  defp error_type(node) do
    case Node.type(node) do
      :throttle -> "throttled"
      :circuit_breaker -> "circuit_open"
      _step -> "step_unavailable"
    end
  end

  defp widen(:any, _taken), do: :any
  defp widen(_caught, :any), do: :any
  defp widen(caught, taken), do: caught ++ taken

  # What a try's catches take and go on from, as `Runner`'s
  # `catch_error/3` takes an error: `:any` for a catch whose errors are
  # none or `*`, else the types they name. One with `when` conditions may
  # not take it, and one that propagates passes it on: neither counts.
  defp taken(node) do
    node
    |> get_any("catches", :catches)
    |> List.wrap()
    |> Enum.filter(fn handler ->
      is_map(handler) and List.wrap(get_any(handler, "when", :when)) == [] and
        get_any(handler, "then", :then) not in ["propagate", :propagate]
    end)
    |> Enum.reduce([], fn handler, acc ->
      widen(acc, types(get_any(handler, "errors", :errors)))
    end)
  end

  defp types(errors) when is_list(errors) do
    types = Enum.map(errors, &to_string/1)
    if types == [] or "*" in types, do: :any, else: types
  end

  defp types(_none), do: :any

  defp get_any(map, key, atom) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, atom)
    end
  end

  # The tenant's other stored pipelines that call `row` by id or name.
  defp callers(row, tenant_rows) do
    target = %{id: row["id"], name: row["name"]}

    tenant_rows
    |> Enum.reject(&(&1["id"] == row["id"]))
    |> then(&Callers.callers_in(target, &1))
    |> Enum.map(&%{id: &1["id"], name: &1["name"]})
    |> Enum.sort_by(& &1.name)
  end

  defp released_steps(%{"released_revision" => released, "revision" => current} = row, wanted)
       when is_integer(released) and released != current do
    case Revisions.fetch(row["tenant_id"], row["id"], released) do
      {:ok, pipeline, _saved_at} -> enabled_steps(Map.from_struct(pipeline), wanted)
      # Logged by `fetch/3`, or no version holds the revision.
      {:error, _reason} -> []
    end
  end

  defp released_steps(_row, _wanted), do: []

  # One entry per label, the worst effect of the stored and the released
  # revision there: failing, then caught, then skipped.
  defp merge_steps(steps) do
    steps
    |> Enum.group_by(& &1.label)
    |> Enum.map(fn {label, same} ->
      %{label: label, effect: same |> Enum.map(& &1.effect) |> Enum.min_by(&rank/1)}
    end)
    |> Enum.sort_by(&{rank(&1.effect), &1.label})
  end

  defp rank(:failing), do: 0
  defp rank(:caught), do: 1
  defp rank(:skipped), do: 2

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
