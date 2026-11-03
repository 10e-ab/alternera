defmodule AlterneraProxy.SSL.ClientIdentity do
  @moduledoc """
  What a verified client certificate says about its holder, as the map a
  reverse site's pipelines read as `${client_cert.<field>}` and a script
  as `req.client_cert`:

    * `subject` and `issuer`, comma-joined RDNs (`"O=Acme,CN=orders"`);
    * `common_name`, the subject's CN, `nil` without one;
    * `sans`, the DNS names, email addresses and URIs it names;
    * `serial`, decimal; `fingerprint`, SHA-256 of the DER in lowercase hex;
    * `not_after`, the end of its validity, ISO 8601 in UTC.

  The listener builds it only after the handshake verified the chain
  against the site's client CA bundle (`ReverseProxy.Listener`), so a
  pipeline never sees a certificate nobody checked.
  """

  require AlterneraProxy.SSL.X509
  require Logger

  alias AlterneraProxy.SSL.X509

  @type t :: %{
          subject: String.t(),
          issuer: String.t(),
          common_name: String.t() | nil,
          sans: [String.t()],
          serial: String.t(),
          fingerprint: String.t(),
          not_after: String.t() | nil
        }

  @doc "The identity in a certificate's DER, or `nil` when it cannot be read."
  @spec from_der(binary()) :: t() | nil
  def from_der(der) when is_binary(der) do
    case X509.decode_otp_certificate(der) do
      {:ok, cert} ->
        tbs = X509.otp_certificate(cert, :tbsCertificate)

        %{
          subject: X509.subject_string(cert),
          issuer: X509.issuer_string(cert),
          common_name: X509.common_name(X509.otp_tbs_certificate(tbs, :subject)),
          sans: X509.subject_alt_names(cert),
          serial: X509.serial_number(cert),
          fingerprint: X509.fingerprint(der),
          not_after: not_after(cert)
        }

      :error ->
        Logger.warning(
          "[SSL.ClientIdentity] a verified client certificate could not be decoded; " <>
            "the request carries no client_cert"
        )

        nil
    end
  end

  defp not_after(cert) do
    case X509.validity_window(cert) do
      {:ok, _from, until} -> DateTime.to_iso8601(until)
      :error -> nil
    end
  end
end
