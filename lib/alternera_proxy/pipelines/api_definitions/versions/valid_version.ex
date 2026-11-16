defmodule AlterneraProxy.Pipelines.ApiDefinitions.Versions.ValidVersion do
  @moduledoc """
  A release's `version` is `MAJOR.MINOR.PATCH` (`Pipelines.Semver.parse/1`).
  Shared by API definition and pipeline releases; a nil version passes (a
  pipeline release made by turning release control on, or a rollback, has
  none).
  """

  use Ash.Resource.Validation

  alias AlterneraProxy.Pipelines.Semver

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :version) do
      nil ->
        :ok

      version ->
        case Semver.parse(version) do
          {:ok, _version} -> :ok
          {:error, message} -> {:error, field: :version, message: message}
        end
    end
  end
end
