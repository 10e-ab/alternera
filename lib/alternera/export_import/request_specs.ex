defmodule Alternera.ExportImport.RequestSpecs do
  @moduledoc """
  The spec a request changes (`Intake.spec_id`, `Intake.spec_base`) in an
  export and an import, format version 29.

  A request's document names its spec by name under `spec` and carries
  `spec_base`, the landscape the request last met the spec at
  (`Alternera.Specs.Change`): its `systems` by key, its `flows` with their
  systems by key and their pipeline by name, its `data_rows`, and the same
  three under `request`. A request that changes no spec has neither key.

  The requests are written before the specs, so `link/5` runs after the
  specs and names the spec here. The rows of a request and of its base
  carry their ids in the file, but a spec's rows do not travel with
  theirs (`ExportImport.SpecRecords`: a spec's rows are matched by name),
  so an id of the file is a token: `link/5` makes it the id of the spec's
  row here that it stands for. A token that is the id of a row of the
  spec here is kept. Otherwise it becomes the id of the spec's row with
  the name the token's row has in the base (else on the request), a flow
  by its `name` and a data row by its `what`, each row of the spec taken
  once. A token no row of the spec answers to stays as it is: the row is
  one the request added. Two rows of a spec with one name cannot be told
  apart this way; the second keeps its token and counts as added.

  A request's `scenario_changes` name the spec's scenario a row changes
  by that scenario's sentence, under `scenario` (a spec's scenarios do not
  travel with their ids either). `link/6` makes it the id of the spec's
  scenario here with that sentence, each scenario taken once; a row
  without `scenario` is tried by the sentence its scenario should have
  (what it `was` for a change still to be written, its own `text` for one
  that landed). A row no scenario answers to has no scenario: built, a
  reworded one comes back as the request has it and a removed one has
  nothing to remove (`Alternera.Specs.ScenarioChange`).

  A spec the tenant has not got (it was left out of the import) leaves the
  request without a spec, and that is said among the import's errors for
  the request. A document without `spec` leaves the request's spec here as
  it is.
  """

  require Ash.Query
  require Logger

  alias Alternera.ExportImport.FlowDocs
  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.FlowRows
  alias Alternera.Specs.Library
  alias Alternera.Specs.Spec

  @rows [{"flows", :flows, "name"}, {"data_rows", :data_rows, "what"}]

  @doc "The tenant's specs, id to name; none when they cannot be read (logged)."
  @spec names(String.t()) :: %{String.t() => String.t()}
  def names(tenant_id) do
    case specs(tenant_id) do
      {:ok, specs} -> Map.new(specs, &{&1.id, &1.name})
      :error -> %{}
    end
  end

  @doc """
  What a request's document says of its spec: `spec` and `spec_base`, or
  nothing for a request that changes none. `names` is `names/1` and
  `keys` a system's id to its key with the pipelines' names under
  `:pipelines`, as a request's flows travel.
  """
  @spec doc(Intake.t(), %{String.t() => String.t()}, map()) :: map()
  def doc(%Intake{spec_id: nil}, _names, _keys), do: %{}

  def doc(%Intake{spec_id: id, spec_base: base}, names, keys) do
    case Map.get(names, id) do
      nil -> %{}
      name -> put_base(%{"spec" => name}, base, keys)
    end
  end

  defp put_base(doc, %{} = base, keys) do
    Map.put(
      doc,
      "spec_base",
      case base["request"] do
        %{} = own -> Map.put(keyed(base, keys), "request", keyed(own, keys))
        _none -> keyed(base, keys)
      end
    )
  end

  defp put_base(doc, _none, _keys), do: doc

  defp keyed(lists, keys) do
    %{
      "systems" =>
        for(
          %{"id" => id} = system <- List.wrap(lists["systems"]),
          key = Map.get(keys, id),
          do: %{"system" => key, "role" => system["role"]}
        ),
      "flows" => lists["flows"] |> List.wrap() |> FlowDocs.keyed(keys),
      "data_rows" => List.wrap(lists["data_rows"])
    }
  end

  @doc """
  Whether the request here changes the spec the document names (by name,
  whatever its case). A document that names none is no difference.
  """
  @spec same?(Intake.t(), map(), String.t()) :: boolean()
  def same?(%Intake{} = stored, %{"spec" => name}, tenant_id) when is_binary(name) do
    case stored.spec_id && Map.get(names(tenant_id), stored.spec_id) do
      here when is_binary(here) -> fold(here) == fold(name)
      _none -> false
    end
  end

  def same?(_stored, _doc, _tenant_id), do: true

  @doc """
  Names the spec here on each request of the file that this import
  created or updated (`written`, their ids here; `request_ids` is the
  file's id to the id here) and that names one, with its base and its
  rows' ids made the spec's (see the module doc). Run after the specs are
  written. `ids` is a system's key to its id with the pipelines by name
  under `:pipelines`. A failure is logged and listed under the results'
  `:requests` errors.
  """
  @spec link(map(), [map()], %{String.t() => String.t()}, String.t(), MapSet.t(), map()) ::
          map()
  def link(results, requests, request_ids, tenant_id, written, ids) do
    linked =
      for %{"id" => id, "spec" => name} = doc <- requests,
          is_binary(name),
          here = Map.get(request_ids, id),
          MapSet.member?(written, here),
          do: {doc, here}

    with [_ | _] <- linked,
         {:ok, specs} <- specs(tenant_id) do
      by_name = Map.new(specs, &{fold(&1.name), &1.id})

      Enum.reduce(linked, results, fn {doc, here}, results ->
        case link_one(doc, here, Map.get(by_name, fold(doc["spec"])), tenant_id, ids) do
          :ok -> results
          {:error, sentence} -> failed(results, to_string(doc["title"]), sentence)
        end
      end)
    else
      _none_or_unread -> results
    end
  end

  defp link_one(doc, _here, nil, _tenant_id, _ids),
    do:
      {:error,
       "the spec #{doc["spec"]} it changes is not in the tenant, so the request is here without a spec"}

  defp link_one(doc, here, spec_id, tenant_id, ids) do
    opts = [actor: Alternera.SystemActor.new(), tenant: tenant_id]

    with {:ok, request} <- Ash.get(Intake, here, opts),
         {:ok, now} <- Library.landscape(tenant_id, spec_id),
         {:ok, scenarios} <- scenario_changes(request, doc, spec_id, tenant_id),
         attrs =
           request
           |> attrs(doc["spec_base"], now, ids)
           |> Map.put(:scenario_changes, scenarios),
         {:ok, _request} <-
           request
           |> Ash.Changeset.for_update(:import_update, Map.put(attrs, :spec_id, spec_id), opts)
           |> Ash.update() do
      :ok
    else
      {:error, error} ->
        Logger.error(
          "Import: could not name the spec #{inspect(doc["spec"])} on request #{here} of " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        {:error, "the spec it changes was not named: #{Library.error_message(error)}"}
    end
  end

  # The request's scenario changes with the spec's scenario each names by
  # its sentence made that scenario's id here (see the module doc).
  defp scenario_changes(%Intake{scenario_changes: []}, _doc, _spec_id, _tenant_id), do: {:ok, []}

  defp scenario_changes(request, doc, spec_id, tenant_id) do
    named =
      for %{"id" => id, "scenario" => text} <- List.wrap(doc["scenario_changes"]),
          is_binary(id) and is_binary(text),
          into: %{},
          do: {id, text}

    with {:ok, scenarios} <-
           Alternera.Specs.Scenario
           |> Ash.Query.filter(spec_id == ^spec_id)
           |> Ash.Query.select([:id, :text])
           |> Ash.Query.sort(position: :asc, inserted_at: :asc, id: :asc)
           |> Ash.read(tenant: tenant_id, authorize?: false) do
      {rows, _taken} =
        Enum.map_reduce(request.scenario_changes, MapSet.new(), fn row, taken ->
          text = Map.get(named, row["id"]) || expected_text(row)
          match = text && Enum.find(scenarios, &(&1.text == text and &1.id not in taken))

          case match do
            nil -> {Map.delete(row, "scenario_id"), taken}
            scenario -> {Map.put(row, "scenario_id", scenario.id), MapSet.put(taken, scenario.id)}
          end
        end)

      {:ok, rows}
    end
  end

  # The sentence the spec's scenario of a row should have, when the file
  # does not say: a row that landed wrote its own (a removed one left
  # none), a change still to be written meets what the scenario was.
  defp expected_text(%{"kind" => "removed", "landed_build" => _build}), do: nil
  defp expected_text(%{"landed_build" => _build, "text" => text}), do: text
  defp expected_text(%{"kind" => "added"}), do: nil
  defp expected_text(row), do: get_in(row, ["was", "text"])

  # The request's rows and its base with the file's row ids made the
  # spec's (see the module doc).
  defp attrs(request, base_doc, now, ids) do
    base = local(base_doc, ids)
    own = base && base["request"]

    Enum.reduce(@rows, %{spec_base: base}, fn {key, field, main}, attrs ->
      held = Map.fetch!(request, field)
      lists = [base && base[key], own && own[key], held]
      tokens = tokens(lists, now[key], main)
      swap = fn rows -> Enum.map(List.wrap(rows), &swap(&1, tokens)) end

      attrs
      |> Map.put(field, FlowRows.normalize(field, swap.(held), ids: true))
      |> Map.update!(:spec_base, fn
        nil ->
          nil

        base ->
          base
          |> Map.update(key, [], swap)
          |> then(fn base ->
            if is_map(base["request"]),
              do: Map.update!(base, "request", &Map.update(&1, key, [], swap)),
              else: base
          end)
      end)
    end)
  end

  defp swap(%{"id" => id} = row, tokens), do: Map.put(row, "id", Map.get(tokens, id, id))
  defp swap(row, _tokens), do: row

  # Each id of the file to the id it is here: the lists in the order
  # their names count (the base's spec rows, the base's request rows, the
  # request's own).
  defp tokens(lists, spec_rows, main) do
    spec_rows = List.wrap(spec_rows)
    here = MapSet.new(spec_rows, & &1["id"])

    rows = for rows <- lists, %{"id" => id} = row <- List.wrap(rows), is_binary(id), do: row
    named = rows |> Enum.uniq_by(& &1["id"]) |> Enum.map(&{&1["id"], &1[main]})

    taken = for {id, _name} <- named, id in here, into: MapSet.new(), do: id

    {tokens, _taken} =
      Enum.reduce(named, {%{}, taken}, fn {id, name}, {tokens, taken} ->
        match =
          id not in here && Enum.find(spec_rows, &(&1[main] == name and &1["id"] not in taken))

        case match do
          %{"id" => local} -> {Map.put(tokens, id, local), MapSet.put(taken, local)}
          _none -> {tokens, taken}
        end
      end)

    tokens
  end

  # A base of the file for the tenant: systems by id, a flow's systems by
  # id and its pipeline by id.
  defp local(%{} = base, ids) do
    lists = fn lists ->
      %{
        "systems" =>
          for(
            %{"system" => key} = system <- List.wrap(lists["systems"]),
            id = Map.get(ids, key),
            do: %{"id" => id, "role" => system["role"]}
          ),
        "flows" => lists["flows"] |> List.wrap() |> FlowDocs.local(ids),
        "data_rows" => lists["data_rows"] |> List.wrap() |> Enum.filter(&is_map/1)
      }
    end

    case base["request"] do
      %{} = own -> Map.put(lists.(base), "request", lists.(own))
      _none -> lists.(base)
    end
  end

  defp local(_none, _ids), do: nil

  defp specs(tenant_id) do
    Spec
    |> Ash.Query.select([:id, :name])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, specs} ->
        {:ok, specs}

      {:error, error} ->
        Logger.error("Export/import: failed to read the specs of #{tenant_id}: #{inspect(error)}")
        :error
    end
  end

  defp fold(name), do: name |> to_string() |> String.trim() |> String.downcase()

  defp failed(%{requests: %{errors: errors} = group} = results, title, sentence),
    do: %{results | requests: %{group | errors: errors ++ ["#{title}: #{sentence}"]}}

  defp failed(results, _title, _sentence), do: results
end
