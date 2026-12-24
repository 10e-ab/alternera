defmodule Alternera.Intakes.Changes.NormalizeRows do
  @moduledoc """
  Keeps a request's `systems`, `flows` and `data_rows` to their own keys,
  all strings, trimmed, and refuses a system role that is not one of
  `roles/0` or a row without its main column (a system's `id`, a flow's
  `name`, a data row's `what`).

  A flow's `from` and `to` are lists of system ids (a single id is taken
  as a list of one; blanks and repeats go). Left out, they mean every
  sender and every system on the far side, as a flow written before them;
  an empty list means none: the flow starts or ends in Alternera itself.
  `no_caller` ("true") says nothing is known to start the flow (an
  operation offered that no system calls yet): it is drawn and said with
  no start, whatever `from` holds.
  `comes_through` and `goes_through` are one system id each, a system in
  between on the way in (between the sender and Alternera) and on the way
  out (between Alternera and the receiver). None of them is checked
  against the request's systems: a system taken out of the request and
  put back finds its lines again, and the picture draws only the ones
  present (`Alternera.Intakes.FlowPath`).

  The rows' own rules (keys, lists, the main column) are
  `Alternera.Landscape.FlowRows`, which a spec's flows and data rows
  share. A flow and a data row carry a stable `"id"`, as a spec's do: the
  one the row came with, the one the request holds for it when it comes
  without (the same content, else the same name), or a new one. It is what
  a request that changes a spec is matched to the spec's rows by
  (`Alternera.Specs.Change`).

  A flow's `pipeline_id` makes it built, so one that the change brings in
  must name a pipeline of the request's tenant; one the request held
  already stays, even if its pipeline is gone since.
  """

  use Ash.Resource.Change

  alias Alternera.Landscape.FlowRows

  @doc "The roles a system plays in a request."
  def roles, do: FlowRows.roles()

  @impl true
  def change(changeset, _opts, _context) do
    Enum.reduce(FlowRows.fields(), changeset, fn field, changeset ->
      if Ash.Changeset.changing_attribute?(changeset, field) do
        rows =
          FlowRows.normalize(
            field,
            Ash.Changeset.get_attribute(changeset, field),
            ids(changeset, field)
          )

        case field == :systems && FlowRows.bad_role(rows) do
          bad when bad in [nil, false] ->
            changeset
            |> Ash.Changeset.force_change_attribute(field, rows)
            |> check_pipelines(field, rows)

          bad ->
            Ash.Changeset.add_error(changeset,
              field: :systems,
              message: "role %{role} is not one of #{Enum.join(FlowRows.roles(), ", ")}",
              vars: [role: bad["role"]]
            )
        end
      else
        changeset
      end
    end)
  end

  # A system is known by its registry id; a flow and a data row get an id
  # of their own, kept when the row comes back without it.
  defp ids(_changeset, :systems), do: []
  defp ids(changeset, field), do: [ids: true, held: Map.get(changeset.data, field)]

  # The pipelines new to the flows must be the tenant's.
  defp check_pipelines(changeset, :flows, rows) do
    held =
      for %{"pipeline_id" => id} <- List.wrap(changeset.data.flows), into: MapSet.new(), do: id

    new = for %{"pipeline_id" => id} <- rows, id not in held, uniq: true, do: id
    tenant = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

    case FlowRows.foreign_pipelines(tenant, new) do
      {:ok, []} ->
        changeset

      {:ok, foreign} ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message: "pipeline %{ids} is not a pipeline of this tenant",
          vars: [ids: Enum.join(foreign, ", ")]
        )

      :error ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message: "the pipelines the flows name could not be read; try again"
        )
    end
  end

  defp check_pipelines(changeset, _field, _rows), do: changeset
end
