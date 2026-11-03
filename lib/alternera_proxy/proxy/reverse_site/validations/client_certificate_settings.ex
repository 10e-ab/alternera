defmodule AlterneraProxy.Proxy.ReverseSite.Validations.ClientCertificateSettings do
  @moduledoc """
  Refuses a site that asks for client certificates without the means to
  check one: a mode other than `:off` needs a server certificate, since
  only the TLS listener can ask, and a client CA bundle that holds at
  least one certificate, all of them readable.

  Reads the attributes as they will be stored, so turning the mode on in
  an update that leaves the bundle as it was is checked against that
  bundle. A bundle is kept when the mode is turned off.
  """
  use Ash.Resource.Validation

  alias AlterneraProxy.SSL.X509
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    mode = Ash.Changeset.get_attribute(changeset, :client_certificate)
    pem = Ash.Changeset.get_attribute(changeset, :client_ca_pem)
    certificate = Ash.Changeset.get_attribute(changeset, :server_certificate_id)

    cond do
      mode in [nil, :off] ->
        :ok

      is_nil(certificate) ->
        {:error,
         InvalidAttribute.exception(
           field: :client_certificate,
           message:
             "a site asks for client certificates only over TLS: give it a server certificate first"
         )}

      true ->
        validate_bundle(pem)
    end
  end

  defp validate_bundle(pem) when is_binary(pem) do
    case X509.certificate_ders(pem) do
      [] ->
        bundle_error("holds no certificate: paste the CA certificates in PEM form")

      ders ->
        if Enum.all?(ders, &match?({:ok, _}, X509.decode_otp_certificate(&1))),
          do: :ok,
          else: bundle_error("holds a certificate that cannot be read")
    end
  end

  defp validate_bundle(_pem),
    do:
      bundle_error(
        "is needed to check client certificates: paste the CA certificates in PEM form"
      )

  defp bundle_error(message),
    do:
      {:error,
       InvalidAttribute.exception(
         field: :client_ca_pem,
         message: "the client CA bundle " <> message
       )}
end
