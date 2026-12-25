defmodule Alternera.Pipelines.ApiExamples do
  @moduledoc """
  The tenant's API examples (`Pipelines.ApiExample`) as the writers of a
  document read them: which examples a definition's document is written
  out with, for the traffic or the release it is written for.

    * `stored/2`: the definition's examples as they are stored now:
      Download, traffic in an environment that follows saves, pipeline tests, and live traffic without
      release control;
    * `live/2`: with release control on, the revisions the active pipeline
      release pinned (`PipelineRelease.pinned_examples`, every example of
      the tenant at the moment the release was made), read from the
      examples' versions, so an edit reaches what a Serve API step
      publishes only with a release; an example made after it is not in
      it. A release pins each example's position too (`pin/0`), which no
      version has as of the release: a move writes none. So a release
      serves the order the examples had when it was made, and a later
      move does not change it. A release made before examples were pinned
      pins none: the stored rows stand in;
    * a definition release holds its own (`ApiDefinitionRelease.examples`).

  Each comes as `%{operation:, key:, body:}`, what
  `ApiDefinitions.Examples.expand/2` writes. `current_pins/1` is what
  a pipeline release pins.

  An operation's examples have an order set by hand
  (`ApiExample.position`), which every list here follows; `move/3` and
  `reorder/5` write it.
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.Examples
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Releases
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ecto.Adapters.SQL

  @type example :: %{operation: String.t(), key: String.t(), body: map()}

  @typedoc """
  What a pipeline release keeps of one example: `%{"revision" =>
  revision, "position" => position}`, both as they were when the release
  was made. A release made before positions were pinned kept the revision
  alone, an integer: its order is the one the pinned versions hold
  (`position` as of each example's last save, 0 before examples had one).
  """
  @type pin :: %{String.t() => non_neg_integer()} | pos_integer()
  @type pins :: %{String.t() => pin()}

  @doc """
  The examples of definition `definition_id` as stored, sorted by
  operation, position and key: `{:ok, [ApiExample]}` or `{:error, error}` (logged).
  """
  @spec rows(String.t(), String.t()) :: {:ok, [ApiExample.t()]} | {:error, term()}
  def rows(tenant_id, definition_id) do
    ApiExample
    |> Ash.Query.filter(api_definition_id == ^definition_id)
    |> Ash.Query.sort(operation: :asc, position: :asc, key: :asc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} ->
        ReadFailures.note("the examples of API definition", error)

        Logger.error(
          "Failed to read the examples of API definition #{definition_id} of tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "The examples of `definition_id` as stored, for writing out: `{:ok, [example]}` or `:error`."
  @spec stored(String.t(), String.t()) :: {:ok, [example()]} | :error
  def stored(tenant_id, definition_id) do
    case rows(tenant_id, definition_id) do
      {:ok, rows} -> {:ok, Enum.map(rows, &example/1)}
      {:error, _error} -> :error
    end
  end

  @doc "A row as `ApiDefinitions.Examples.expand/2` takes it."
  @spec example(map()) :: example()
  def example(%{operation: operation, key: key, body: body}),
    do: %{operation: operation, key: key, body: body}

  def example(%{"operation" => operation, "key" => key, "body" => body}),
    do: %{operation: operation, key: key, body: body}

  @doc """
  A definition release's `examples` (`ApiDefinitionRelease.examples`, as
  a release file may bring them) as `ApiDefinitions.Examples.expand/2`
  takes them: an entry without an operation, a key, or a body that passes
  `ApiDefinitions.Examples.check_body/1` is left out.
  """
  @spec from_release(term()) :: [example()]
  def from_release(examples) when is_list(examples) do
    for %{"operation" => operation, "key" => key, "body" => %{} = body} <- examples,
        is_binary(operation) and is_binary(key),
        Examples.check_body(body) == :ok,
        do: %{operation: operation, key: key, body: body}
  end

  def from_release(_examples), do: []

  @doc """
  The examples of `definition_id` for `source` traffic (`:newest` or
  `:live`, as `SchemaRegistry.lookup/2` takes it): see the moduledoc.
  `{:ok, [example]}` or `:error` (logged).
  """
  @spec for_traffic(String.t(), String.t(), :newest | :live | {:release, map()}) ::
          {:ok, [example()]} | :error
  def for_traffic(tenant_id, definition_id, :newest), do: stored(tenant_id, definition_id)

  def for_traffic(tenant_id, definition_id, {:release, %{pinned_examples: nil}}),
    do: stored(tenant_id, definition_id)

  def for_traffic(tenant_id, definition_id, {:release, %{pinned_examples: pins}}),
    do: pinned_examples(tenant_id, definition_id, pins)

  def for_traffic(tenant_id, definition_id, :live) do
    case pinned(tenant_id) do
      {:ok, nil} -> stored(tenant_id, definition_id)
      {:ok, pins} -> pinned_examples(tenant_id, definition_id, pins)
      :error -> :error
    end
  end

  @doc """
  Every example of the tenant at its revision and its position now,
  `%{id => pin}` (`t:pin/0`): what a pipeline release pins. `{:ok, pins}`
  or `{:error, error}` (logged).
  """
  @spec current_pins(String.t()) :: {:ok, pins()} | {:error, term()}
  def current_pins(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id, revision, position FROM pipeline_api_examples WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Map.new(rows, fn [id, revision, position] ->
           {Ecto.UUID.load!(id), %{"revision" => revision, "position" => position}}
         end)}

      {:error, error} ->
        ReadFailures.note("the API examples", error)
        Logger.error("Failed to read the API examples of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  What release control serves: `{:ok, %{id => pin}}` (`t:pin/0`) from the
  active release, `{:ok, nil}` without release control or with an active
  release that pinned no examples, or `:error` (logged).
  """
  @spec pinned(String.t()) :: {:ok, pins() | nil} | :error
  def pinned(tenant_id) do
    if Releases.control?(tenant_id), do: active_pins(tenant_id), else: {:ok, nil}
  end

  defp active_pins(tenant_id) do
    PipelineRelease
    |> Ash.Query.filter(tenant_id == ^tenant_id and not is_nil(activated_at))
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:pinned_examples])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %PipelineRelease{pinned_examples: pins}} ->
        {:ok, pins}

      {:error, error} ->
        ReadFailures.note("the active release", error)

        Logger.error(
          "Failed to read the active release of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # The pinned revisions of the definition's examples, read from their
  # versions (kept after an example is deleted).
  defp pinned_examples(tenant_id, definition_id, pins) do
    case pinned_versions(tenant_id, pins) do
      {:ok, versions} ->
        {:ok,
         for(
           changes <- versions,
           changes["api_definition_id"] == definition_id,
           do: example(changes)
         )}

      :error ->
        :error
    end
  end

  # The version snapshot of each pinned `%{id => pin}`, sorted by
  # operation, the pinned position and key: `{:ok, [changes]}` or `:error`
  # (logged). Read by the examples' ids, which the versions are indexed
  # by. A pin without a position (`t:pin/0`) takes the version's own, 0 in
  # a version from before examples had one.
  defp pinned_versions(_tenant_id, pins) when map_size(pins) == 0, do: {:ok, []}

  defp pinned_versions(tenant_id, pins) do
    case SQL.query(
           Repo,
           """
           SELECT version_source_id, changes FROM pipeline_api_examples_versions
           WHERE tenant_id = $1 AND version_source_id = ANY($2)
             AND version_action_type <> 'destroy'
           """,
           [Ecto.UUID.dump!(tenant_id), Enum.map(Map.keys(pins), &Ecto.UUID.dump!/1)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.map(fn [id, changes] -> {id, Map.get(pins, Ecto.UUID.load!(id)), changes} end)
         |> Enum.filter(fn {_id, pin, changes} -> pin_revision(pin) == changes["revision"] end)
         |> Enum.uniq_by(fn {id, _pin, _changes} -> id end)
         |> Enum.sort_by(fn {_id, pin, changes} ->
           {changes["operation"], pin_position(pin, changes), changes["key"]}
         end)
         |> Enum.map(fn {_id, _pin, changes} -> changes end)}

      {:error, error} ->
        ReadFailures.note("the pinned API examples", error)

        Logger.error(
          "Failed to read the pinned API examples of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  defp pin_revision(%{"revision" => revision}), do: revision
  defp pin_revision(revision), do: revision

  defp pin_position(%{"position" => position}, _changes) when is_integer(position), do: position
  defp pin_position(_pin, changes), do: changes["position"] || 0

  # ---- Order ----------------------------------------------------------------------

  @doc """
  `example` moved one place `:up` or `:down` among its operation's
  examples, as `opts[:actor]`: `{:ok, :moved}`, `{:ok, :unchanged}` at
  the edge it was moved towards, or as `reorder/5` refuses.

  An example that is no longer among its operation's (deleted since it
  was read) is `{:error, :not_found}` (logged as a warning) and nothing is
  written: the caller holds a row that is gone, which "unchanged" would
  hide. When it was the operation's last example there is no row left to
  check the actor against, and the answer is `reorder/5`'s
  `{:error, :forbidden}`.
  """
  @spec move(ApiExample.t(), :up | :down, keyword()) ::
          {:ok, :moved | :unchanged} | {:error, :forbidden | :not_found | term()}
  def move(%ApiExample{} = example, direction, opts) when direction in [:up, :down] do
    step = if direction == :up, do: -1, else: 1

    renumber(example.tenant_id, example.api_definition_id, example.operation, opts, fn ids ->
      case Enum.find_index(ids, &(&1 == example.id)) do
        nil ->
          {:error, :not_found}

        at when at + step < 0 or at + step >= length(ids) ->
          ids

        at ->
          ids |> List.delete_at(at) |> List.insert_at(at + step, example.id)
      end
    end)
  end

  @doc """
  The examples of `operation` of definition `definition_id` put in the
  order of `ordered_ids`, as `opts[:actor]`: their positions are written
  as 0..n-1 in one transaction, under a lock on the operation's rows. An
  example of the operation the list leaves out (made since it was read)
  follows the listed ones in the order it had; an id that is not the
  operation's is passed over.

  `{:ok, :moved}`, `{:ok, :unchanged}` when that is the order they have
  (nothing is written or announced), `{:error, :forbidden}` for an actor
  who may not update the operation's examples (the `update` policy), or
  `{:error, error}` when the write failed (logged).

  Only `position` is written: no revision is taken, no version is made
  and `updated_at` stays, so a save from an editor that was open on one of
  the examples is not refused as stale. The pages are told as after a save
  (`ApiExample.saved/3`).
  """
  @spec reorder(String.t(), String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, :moved | :unchanged} | {:error, :forbidden | term()}
  def reorder(tenant_id, definition_id, operation, ordered_ids, opts) when is_list(ordered_ids) do
    renumber(tenant_id, definition_id, operation, opts, fn ids ->
      listed = Enum.filter(Enum.uniq(ordered_ids), &(&1 in ids))
      listed ++ (ids -- listed)
    end)
  end

  # The operation's ids in their order now, given to `fun` for the order
  # they are to have, or `{:error, :not_found}` to write nothing.
  defp renumber(tenant_id, definition_id, operation, opts, fun) do
    if may_move?(tenant_id, definition_id, operation, opts[:actor]) do
      fn -> write_order(tenant_id, definition_id, operation, fun) end
      |> Repo.transaction()
      |> case do
        {:ok, :moved} ->
          ApiDefinitions.saved(tenant_id)
          ApiDefinitions.changed(tenant_id, definition_id, :changed)
          {:ok, :moved}

        {:ok, :unchanged} ->
          {:ok, :unchanged}

        {:error, :not_found} ->
          Logger.warning(
            "Example of #{operation} of API definition #{definition_id} of tenant " <>
              "#{tenant_id} not moved: it is no longer among the operation's examples"
          )

          {:error, :not_found}

        {:error, error} ->
          Logger.error(
            "Failed to reorder the examples of #{operation} of API definition " <>
              "#{definition_id} of tenant #{tenant_id}: #{inspect(error)}"
          )

          {:error, error}
      end
    else
      Logger.warning(
        "Examples of #{operation} of API definition #{definition_id} of tenant #{tenant_id} " <>
          "not reordered: the actor may not update them"
      )

      {:error, :forbidden}
    end
  end

  # A move is an update of the operation's examples: whoever may update
  # one may (the policy reads the tenant and the actor, the same for each).
  defp may_move?(tenant_id, definition_id, operation, actor) do
    ApiExample
    |> Ash.Query.filter(api_definition_id == ^definition_id and operation == ^operation)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, %ApiExample{} = example} ->
        Ash.can?({example, :update}, actor, tenant: tenant_id)

      {:ok, nil} ->
        false

      {:error, error} ->
        ReadFailures.note("an example", error)

        Logger.error(
          "Failed to read an example of #{operation} of API definition #{definition_id} of " <>
            "tenant #{tenant_id} to move one: #{inspect(error)}"
        )

        false
    end
  end

  defp write_order(tenant_id, definition_id, operation, fun) do
    with {:ok, %{rows: rows}} <-
           SQL.query(
             Repo,
             """
             SELECT id, position FROM pipeline_api_examples
             WHERE tenant_id = $1 AND api_definition_id = $2 AND operation = $3
             ORDER BY position, key
             FOR UPDATE
             """,
             [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(definition_id), operation]
           ),
         ids = Enum.map(rows, fn [id, _position] -> Ecto.UUID.load!(id) end),
         ordered when is_list(ordered) <- fun.(ids),
         false <- unchanged?(rows, ids, ordered),
         {:ok, _result} <-
           SQL.query(
             Repo,
             """
             UPDATE pipeline_api_examples AS examples
             SET position = placed.place - 1
             FROM unnest($1::uuid[]) WITH ORDINALITY AS placed(id, place)
             WHERE examples.id = placed.id
             """,
             [Enum.map(ordered, &Ecto.UUID.dump!/1)]
           ) do
      :moved
    else
      true -> :unchanged
      {:error, error} -> Repo.rollback(error)
    end
  end

  # The same order, already numbered 0..n-1.
  defp unchanged?(rows, ids, ordered) do
    ids == ordered and
      rows |> Enum.with_index() |> Enum.all?(fn {[_id, position], n} -> position == n end)
  end

  @doc """
  Where the next new example of each operation lands, from `rows` (the
  stored examples of one definition, anything with `operation` and
  `position`): `%{operation => position}`, one past the operation's
  highest; an operation without a row is not in it and starts at 0. For a
  caller that makes many examples in one transaction and places them
  itself (`place/2`, `ApiExamples.LandLast`).
  """
  @spec next_positions(Enumerable.t()) :: %{String.t() => non_neg_integer()}
  def next_positions(rows) do
    Enum.reduce(rows, %{}, fn %{operation: operation, position: position}, next ->
      Map.update(next, operation, position + 1, &max(&1, position + 1))
    end)
  end

  @doc """
  The position a new example of `operation` takes from `next`
  (`next_positions/1`) and `next` after it: `{position, next}`.
  """
  @spec place(%{String.t() => non_neg_integer()}, String.t()) ::
          {non_neg_integer(), %{String.t() => non_neg_integer()}}
  def place(next, operation) do
    position = Map.get(next, operation, 0)
    {position, Map.put(next, operation, position + 1)}
  end

  # ---- Export ---------------------------------------------------------------------

  @doc """
  The tenant's examples for an export, by definition: `{:ok, %{definition
  id => [%{"operation", "key", "labels", "source"}]}}`, each list by
  operation, position and key (an import makes them in the list's order,
  so a new definition's examples get the same order), or `:error`
  (logged). With `pins` (a pipeline release's, `t:pins/0`: each id with
  the revision and position it pinned, or the revision alone in a release
  made before positions were), the revisions it pinned, read from the
  versions, in the order it pinned; with nil, the stored rows.
  """
  @spec for_export(String.t(), pins() | nil) ::
          {:ok, %{String.t() => [map()]}} | :error
  def for_export(tenant_id, nil) do
    ApiExample
    |> Ash.Query.sort(operation: :asc, position: :asc, key: :asc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        {:ok,
         Enum.group_by(rows, & &1.api_definition_id, fn row ->
           %{
             "operation" => row.operation,
             "key" => row.key,
             "labels" => row.labels || %{},
             "source" => row.source
           }
         end)}

      {:error, error} ->
        ReadFailures.note("the API examples", error)
        Logger.error("Failed to read the API examples of tenant #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  def for_export(tenant_id, %{} = pins) do
    with {:ok, versions} <- pinned_versions(tenant_id, pins) do
      {:ok,
       Enum.group_by(versions, & &1["api_definition_id"], fn changes ->
         %{
           "operation" => changes["operation"],
           "key" => changes["key"],
           "labels" => changes["labels"] || %{},
           "source" => changes["source"]
         }
       end)}
    end
  end
end
