defmodule ReactiveProxy.Assistant.Changes.NormalizeFolders do
  @moduledoc """
  Tidies the folder attributes before `ReactiveProxy.Assistant.Validations.Folder`
  checks them: surrounding whitespace is trimmed, a blank working folder
  becomes nil, and blank and repeated extra folders are dropped, so "no
  folder" has one stored shape.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> normalize(:assistant_working_dir, &trim_single/1)
    |> normalize(:assistant_extra_dirs, &trim_list/1)
  end

  defp normalize(changeset, field, fun) do
    case Ash.Changeset.fetch_change(changeset, field) do
      {:ok, value} -> Ash.Changeset.force_change_attribute(changeset, field, fun.(value))
      :error -> changeset
    end
  end

  defp trim_single(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_single(other), do: other

  defp trim_list(values) when is_list(values) do
    values
    |> Enum.map(&trim_single/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp trim_list(nil), do: []
end
