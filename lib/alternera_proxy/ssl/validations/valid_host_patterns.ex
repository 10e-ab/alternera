defmodule AlterneraProxy.SSL.Validations.ValidHostPatterns do
  @moduledoc """
  Re-validates `host_patterns` syntax (data-model.md validation rule 7)
  on `AlterneraProxy.SSL.UpstreamClientCertificate` updates. Certificate
  and key material are immutable on update, but `host_patterns` is
  editable and must stay well-formed — this is the same check the
  create-change (`AlterneraProxy.SSL.Changes.ValidateClientCertificate`)
  runs at upload time, applied again here so a bad edit can't slip past.
  """
  use Ash.Resource.Validation

  require Logger

  alias AlterneraProxy.SSL.Errors.InvalidHostPattern
  alias AlterneraProxy.SSL.UpstreamClientCertificateValidation, as: Validation

  @impl true
  def validate(changeset, _opts, _context) do
    patterns = Ash.Changeset.get_attribute(changeset, :host_patterns)

    case Validation.validate_host_patterns(patterns) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[UpstreamClientCertificate] host pattern validation failed on update " <>
            "for #{inspect(changeset.data.id)}: #{inspect(reason)}"
        )

        {:error, InvalidHostPattern.exception([])}
    end
  end
end
