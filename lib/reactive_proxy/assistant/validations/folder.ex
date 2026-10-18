defmodule ReactiveProxy.Assistant.Validations.Folder do
  @moduledoc """
  Checks the folders a user names for the assistant (spec 057, D3): each
  value of the configured `fields` must be an absolute path, an existing
  directory, and listable by the proxy's OS user. A blank or missing value
  is fine — it means "no folder". The error is attached to the field it came
  from and names the path and the reason, so the form shows which of several
  extra folders is wrong.

  The paths come only from the user's own settings form (FR-024); nothing a
  page or a tool result says is ever checked or used here.
  """
  use Ash.Resource.Validation

  require Logger

  @impl true
  def init(opts) do
    case opts[:fields] do
      [_ | _] = fields -> {:ok, Keyword.put(opts, :fields, fields)}
      _ -> {:error, "fields must be a non-empty list of attribute names"}
    end
  end

  @impl true
  def validate(changeset, opts, _context) do
    errors =
      Enum.flat_map(opts[:fields], fn field ->
        changeset
        |> Ash.Changeset.get_attribute(field)
        |> List.wrap()
        |> Enum.reject(&blank?/1)
        |> Enum.flat_map(&check(field, &1))
      end)

    case errors do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""

  defp check(field, path) do
    case problem(path) do
      nil ->
        []

      reason ->
        Logger.warning("[Assistant] refused folder #{inspect(path)} for #{field}: #{reason}")
        [[field: field, message: "#{path}: #{reason}"]]
    end
  end

  defp problem(path) do
    cond do
      Path.type(path) != :absolute -> "must be an absolute path"
      not File.exists?(path) -> "does not exist"
      not File.dir?(path) -> "is not a folder"
      true -> unreadable(path)
    end
  end

  defp unreadable(path) do
    case File.ls(path) do
      {:ok, _entries} -> nil
      {:error, reason} -> "cannot be read (#{:file.format_error(reason)})"
    end
  end
end
