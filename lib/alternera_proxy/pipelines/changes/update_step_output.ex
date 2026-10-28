defmodule AlterneraProxy.Pipelines.Changes.UpdateStepOutput do
  @moduledoc """
  Writes one entry of `step_outputs` (`Pipelines.SavedStepOutputs`): `op: :save`
  puts the `entry` argument under the `step_id` argument, `op: :forget` drops
  `step_id`.

  `step_outputs` is not selected by default, so the record handed to the
  action may not carry it; and two saves for different steps must not lose
  each other's entry. The current map is therefore read in a
  `before_action` (inside the action's transaction) with `FOR UPDATE`, and
  the merged map is written with `force_change_attribute`. A read that
  fails fails the action, logged.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Pipeline
  alias Ash.Error.Query.NotFound

  @impl true
  def init(opts) do
    if opts[:op] in [:save, :forget],
      do: {:ok, opts},
      else: {:error, "op must be :save or :forget"}
  end

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      step_id = Ash.Changeset.get_argument(changeset, :step_id)

      case current(changeset) do
        {:ok, outputs} ->
          Ash.Changeset.force_change_attribute(
            changeset,
            :step_outputs,
            apply_op(opts[:op], outputs, step_id, Ash.Changeset.get_argument(changeset, :entry))
          )

        {:error, error} ->
          Logger.error(
            "Pipeline #{inspect(changeset.data.id)}: failed to read step_outputs: #{inspect(error)}"
          )

          Ash.Changeset.add_error(changeset, field: :step_outputs, message: "could not be read")
      end
    end)
  end

  defp apply_op(:save, outputs, step_id, entry), do: Map.put(outputs, step_id, entry)
  defp apply_op(:forget, outputs, step_id, _entry), do: Map.delete(outputs, step_id)

  @doc """
  The pipeline's `step_outputs` as stored, read `FOR UPDATE` inside the
  action's transaction (`{:ok, map}`, or `{:error, error}`, a not-found
  error when the row went away under the action): every change
  that rewrites the column reads it here, so concurrent writers wait for
  each other instead of writing back a copy read before the other's save.
  """
  @spec current(Ash.Changeset.t()) :: {:ok, map()} | {:error, term()}
  def current(changeset) do
    id = changeset.data.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(authorize?: false, tenant: changeset.tenant || changeset.data.tenant_id)
    |> case do
      {:ok, %{step_outputs: outputs}} when is_map(outputs) ->
        {:ok, outputs}

      {:ok, %Pipeline{}} ->
        {:ok, %{}}

      # The row went away under the action (a delete in between): refused,
      # never written as if it had no outputs.
      {:ok, nil} ->
        Logger.warning(
          "Pipeline #{inspect(id)} is no longer stored; its step outputs were not read"
        )

        {:error, NotFound.exception(resource: Pipeline, primary_key: id)}

      {:error, _} = error ->
        error
    end
  end
end
