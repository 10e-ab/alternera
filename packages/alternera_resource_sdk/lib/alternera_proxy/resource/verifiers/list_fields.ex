defmodule AlterneraProxy.Resource.Verifiers.ListFields do
  @moduledoc "Rule 6: the list fields are public attributes, at least one."

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Verifiers

  @doc false
  def check(dsl, _identity) do
    fields = Info.list_fields(dsl)

    public = dsl |> Ash.Resource.Info.public_attributes() |> Enum.map(& &1.name)

    case {fields, fields -- public} do
      {[], _} ->
        {:error,
         Verifiers.message(
           "6 (list fields)",
           "list_fields must name at least one public attribute"
         )}

      {_, []} ->
        :ok

      {_, bad} ->
        {:error,
         Verifiers.message(
           "6 (list fields)",
           "list_fields #{inspect(bad)} are not public attributes"
         )}
    end
  end
end
