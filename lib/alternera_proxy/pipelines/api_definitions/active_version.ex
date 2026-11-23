defmodule AlterneraProxy.Pipelines.ApiDefinitions.ActiveVersion do
  @moduledoc """
  The Active version of an API definition (`ApiDefinition.active_version`)
  is one of its releases, exactly: `3.0.1`, not a range. It cannot be
  taken away once set, only moved to another release, since what it
  stands for (the version the next pipeline release takes) has to exist.
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions

  @doc """
  A change: the version as given, trimmed, so that what is stored is the
  release's version exactly (`\" 1.0.0\"` is `1.0.0`).
  """
  @spec trim(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def trim(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :active_version) do
      version when is_binary(version) ->
        Ash.Changeset.force_change_attribute(changeset, :active_version, String.trim(version))

      _other ->
        changeset
    end
  end

  @impl true
  def validate(changeset, _opts, _context) do
    %{tenant_id: tenant_id, id: id, name: name} = changeset.data

    case Ash.Changeset.get_attribute(changeset, :active_version) do
      version when is_binary(version) and version != "" ->
        released(tenant_id, id, name, version)

      _none ->
        {:error, field: :active_version, message: "pick one of #{name}'s releases"}
    end
  end

  defp released(tenant_id, id, name, version) do
    case Versions.index(tenant_id) do
      {:ok, entries} ->
        if Enum.any?(entries, &(&1.api_definition_id == id and &1.version == version)),
          do: :ok,
          else: {:error, field: :active_version, message: "#{name} has no release #{version}"}

      # Logged by `index/1`.
      :error ->
        {:error, field: :active_version, message: "the releases could not be read; try again"}
    end
  end
end
