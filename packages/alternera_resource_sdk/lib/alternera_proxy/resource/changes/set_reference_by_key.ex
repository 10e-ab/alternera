defmodule AlterneraProxy.Resource.Changes.SetReferenceByKey do
  @moduledoc """
  On a create or update that accepts a `belongs_to`'s attribute: the
  argument `<relationship>_<key>` names the record by its lookup key
  (`base_currency_code: "EUR"`) instead of its id, and this change sets the
  attribute to that record's id, found in the changeset's tenant as its
  actor. A key no record has is an error on the argument; `nil` clears the
  reference. Without the argument the attribute is left as it is, so the
  id still works (`Transformers.AddReferenceKeys`).
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  import Ash.Expr, only: [ref: 1]

  alias Ash.Error.Changes.InvalidArgument

  @impl true
  def change(changeset, opts, context) do
    case resolve(changeset, opts, context) do
      :skip -> changeset
      {:ok, id} -> Ash.Changeset.force_change_attribute(changeset, opts[:attribute], id)
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case resolve(changeset, opts, context) do
      :skip -> {:ok, changeset}
      {:ok, id} -> {:atomic, %{opts[:attribute] => id}}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve(changeset, opts, context) do
    case Ash.Changeset.fetch_argument(changeset, opts[:argument]) do
      :error -> :skip
      {:ok, nil} -> {:ok, nil}
      {:ok, key} -> find(changeset, opts, context, key)
    end
  end

  defp find(changeset, opts, context, key) do
    destination = opts[:destination]

    destination
    |> Ash.Query.filter(^ref(opts[:key]) == ^key)
    |> Ash.Query.select([:id])
    |> Ash.read_one(Keyword.put(Ash.Context.to_opts(context), :tenant, changeset.tenant))
    |> case do
      {:ok, %{id: id}} ->
        {:ok, id}

      {:ok, nil} ->
        {:error,
         InvalidArgument.exception(
           field: opts[:argument],
           value: key,
           message: "names no #{label(destination)} with #{opts[:key]} #{inspect(key)}"
         )}

      {:error, error} ->
        Logger.warning(
          "#{inspect(changeset.resource)}: reading #{inspect(destination)} by " <>
            "#{opts[:key]} #{inspect(key)} failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp label(destination),
    do:
      destination
      |> Module.split()
      |> List.last()
      |> Macro.underscore()
      |> String.replace("_", " ")
end
