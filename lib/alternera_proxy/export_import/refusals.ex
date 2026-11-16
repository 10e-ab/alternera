defmodule AlterneraProxy.ExportImport.Refusals do
  @moduledoc """
  A preview's refusals put on the entries they are about, for the import
  page's pick lists of schemas and API definitions.

  A refusal is `{name, reason}`, keyed by the entry's name as the file
  holds it rather than read back out of the error line, so that two names
  where one begins the other (`Shop`, `Shop: v2`) never share a reason.
  """

  @doc """
  Each change with the reasons its entry is refused for (`errors`), and a
  `:refused` change for each named entry refused that has no change, so
  that the page can list it and it can be left out.
  """
  @spec attach([map()], [{term(), String.t()}], String.t()) :: [map()]
  def attach(changes, errors, resource_type) do
    reasons =
      Enum.reduce(errors, %{}, fn {name, reason}, acc ->
        Map.update(acc, name, [reason], &(&1 ++ [reason]))
      end)

    changes = Enum.map(changes, &Map.put(&1, :errors, Map.get(reasons, &1.name, [])))
    listed = MapSet.new(changes, & &1.name)

    refused =
      for {name, _reason} <- errors,
          is_binary(name),
          not MapSet.member?(listed, name),
          uniq: true,
          do: %{
            resource_type: resource_type,
            name: name,
            action: :refused,
            diff: %{},
            errors: reasons[name]
          }

    changes ++ refused
  end
end
