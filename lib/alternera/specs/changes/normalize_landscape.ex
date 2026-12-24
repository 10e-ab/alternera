defmodule Alternera.Specs.Changes.NormalizeLandscape do
  @moduledoc """
  Keeps a spec's `flows` and `data_rows` to the rows' own keys
  (`Alternera.Landscape.FlowRows`, the rules a request's rows follow),
  gives each row a stable `"id"`, and refuses a flow that names a system
  the spec does not link to (`from`, `to`, `comes_through`,
  `goes_through`) or a pipeline that is not the tenant's.

  Every flow is checked against the spec's system links, not only the new
  ones: unlinking a system takes the flows that name it along
  (`Specs.Writing.unlink/5`), so none is left behind to trip a later
  save. A pipeline the spec's flows held already stays, even if it is
  gone since, as on a request. A data row's `from` and `to` are words and
  are not checked.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Landscape.FlowRows
  alias Alternera.Specs.Link

  @ends [
    {"from", "starts at"},
    {"comes_through", "comes through"},
    {"goes_through", "goes through"},
    {"to", "goes to"}
  ]

  @impl true
  def change(changeset, _opts, _context) do
    Enum.reduce([:flows, :data_rows], changeset, fn field, changeset ->
      if Ash.Changeset.changing_attribute?(changeset, field) do
        rows = FlowRows.normalize(field, Ash.Changeset.get_attribute(changeset, field), ids: true)

        changeset
        |> Ash.Changeset.force_change_attribute(field, rows)
        |> check(field, rows)
      else
        changeset
      end
    end)
  end

  defp check(changeset, :flows, rows),
    do: changeset |> check_systems(rows) |> check_pipelines(rows)

  defp check(changeset, _field, _rows), do: changeset

  defp check_systems(changeset, rows) do
    if Enum.any?(rows, &(named(&1) != [])) do
      case linked_systems(changeset) do
        {:ok, linked} ->
          rows
          |> Enum.flat_map(&unlinked(&1, linked))
          |> refuse_unlinked(changeset)

        :error ->
          Ash.Changeset.add_error(changeset,
            field: :flows,
            message: "could not be checked against the spec's systems; try again"
          )
      end
    else
      changeset
    end
  end

  defp refuse_unlinked([], changeset), do: changeset

  defp refuse_unlinked(sentences, changeset) do
    Ash.Changeset.add_error(changeset,
      field: :flows,
      message:
        "name a system that is not linked to the spec (" <>
          Enum.join(sentences, "; ") <> "): link the system first"
    )
  end

  # Every system id a flow names, with the words of the end that names it.
  defp named(flow) do
    for {key, words} <- @ends, id <- List.wrap(flow[key]), is_binary(id), do: {id, words}
  end

  defp unlinked(flow, linked) do
    for {id, words} <- named(flow), id not in linked, uniq: true do
      "#{flow["name"]} #{words} one"
    end
  end

  defp linked_systems(changeset) do
    tenant = tenant(changeset)

    Link
    |> Ash.Query.filter(spec_id == ^changeset.data.id and kind == :system)
    |> Ash.Query.select([:target_id])
    |> Ash.read(tenant: tenant, authorize?: false)
    |> case do
      {:ok, links} ->
        {:ok, MapSet.new(links, &to_string(&1.target_id))}

      {:error, error} ->
        Logger.error(
          "Specs: failed to read the systems of spec #{changeset.data.id}: #{inspect(error)}"
        )

        :error
    end
  end

  # The pipelines new to the flows must be the tenant's.
  defp check_pipelines(changeset, rows) do
    held =
      for %{"pipeline_id" => id} <- List.wrap(changeset.data.flows), into: MapSet.new(), do: id

    new = for %{"pipeline_id" => id} <- rows, id not in held, uniq: true, do: id

    case FlowRows.foreign_pipelines(tenant(changeset), new) do
      {:ok, []} ->
        changeset

      {:ok, foreign} ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message:
            "name a pipeline that is not a pipeline of this tenant (#{Enum.join(foreign, ", ")})"
        )

      :error ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message: "name pipelines that could not be read; try again"
        )
    end
  end

  defp tenant(changeset),
    do: Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant
end
