defmodule AlterneraProxy.SSL.Errors.InvalidSubject do
  @moduledoc """
  Raised when a requested certificate subject is not a usable DNS name.

  Subjects are interpolated into an `openssl` configuration file by
  `AlterneraProxy.SSL.LeafCertificateMinter`, so they are held to a strict
  DNS-name charset (optionally preceded by a single `*.` wildcard label).
  Renders as JSON:API 422 `invalid_subject`.
  """
  use Splode.Error,
    fields: [:subject],
    class: :invalid

  def message(%{subject: nil}) do
    "at least one certificate subject is required — list one DNS hostname per line"
  end

  def message(%{subject: subject}) do
    "#{inspect(subject)} is not a valid certificate subject — use a DNS hostname, optionally with a single leading \"*.\" wildcard label"
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "invalid_subject",
        title: "InvalidSubject",
        detail: Exception.message(error)
      }
    end
  end
end
