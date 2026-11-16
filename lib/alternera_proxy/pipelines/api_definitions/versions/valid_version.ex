defmodule AlterneraProxy.Pipelines.ApiDefinitions.Versions.ValidVersion do
  @moduledoc """
  A release's `version` is `MAJOR.MINOR.PATCH` (`Pipelines.Semver.parse/1`),
  written as `Semver.to_string/1` writes it: the uniqueness checks compare
  the text, so `" 1.0.0"` beside `"1.0.0"` would be two releases of one
  version. `trim/2`, a change put before this validation, writes a version
  given with spaces around it so. Shared by API definition and pipeline
  releases; a nil version passes (a pipeline release made by turning
  release control on, or a rollback, has none).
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
          {:ok, parsed} ->
            if Semver.to_string(parsed) == version,
              do: :ok,
              else:
                {:error,
                 field: :version, message: "write the version as #{Semver.to_string(parsed)}"}

          {:error, message} ->
            {:error, field: :version, message: message}
        end
    end
  end

  @doc "A change: the `version` given with the spaces around it taken off."
  @spec trim(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def trim(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :version) do
      version when is_binary(version) ->
        Ash.Changeset.force_change_attribute(changeset, :version, String.trim(version))

      _none ->
        changeset
    end
  end
end
