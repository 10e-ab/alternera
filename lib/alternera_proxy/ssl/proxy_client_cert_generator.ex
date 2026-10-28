defmodule AlterneraProxy.SSL.ProxyClientCertGenerator do
  @moduledoc """
  Generates a self-signed RSA-2048 keypair + leaf certificate for the
  `:generate` action on `AlterneraProxy.SSL.ProxyClientCertificate` (feature
  029) — a server-side alternative to uploading an externally-issued
  certificate for proxy-ingress client authentication.

  **Security property: the private key is returned exactly once.** The
  caller of `:generate` gets it back in the created record's
  `__metadata__[:private_key_pem]`; nothing else in the system retains it —
  `ProxyClientCertificate` has no key column, this module never writes the
  key anywhere, and it must never appear in a log line. If the key is lost,
  the only recourse is to generate a new certificate and delete the old
  registration (the resource's stated rotation model).

  The generated certificate authenticates exactly like an uploaded one: the
  secure-ingress TLS listener is fingerprint-pinned and issuer-agnostic
  (`AlterneraProxy.Proxy.SecureIngress` — accept-all `verify_fun`,
  `certificate_authorities: false`), so a self-signed leaf is just as good
  as one from a real CA for this purpose.
  """

  alias X509.Certificate
  alias X509.PrivateKey
  alias X509.RDNSequence

  @rsa_key_size 2048
  @organization "AlterneraProxy Access"

  @type generated :: %{cert_pem: String.t(), private_key_pem: String.t()}

  @doc """
  Generates a self-signed leaf certificate for `name` (used as the
  certificate's CN), valid from now for `validity_days` days.

  Returns PEM-encoded certificate and private key. The private key PEM is
  the traditional, unencrypted RSA form (`X509.PrivateKey.to_pem/2` default,
  no PKCS#8 wrapping) — the most broadly compatible format for TLS clients
  (openssl, curl `--cert`/`--key`, etc). Callers are responsible for
  handing it to the caller once and never persisting or logging it.
  """
  @spec generate(String.t(), pos_integer()) :: generated()
  def generate(name, validity_days) when is_binary(name) and is_integer(validity_days) do
    private_key = PrivateKey.new_rsa(@rsa_key_size)

    # `Certificate.self_signed/3` only accepts a string or an already-built
    # `{:rdnSequence, ...}` tuple — NOT a raw attribute list — so `name` is
    # run through `RDNSequence.new/2` explicitly rather than handed over as
    # a `"CN=..., O=..."` string, which would break (or silently mis-parse)
    # if `name` itself contained a comma or slash.
    subject_rdn = RDNSequence.new([{"CN", name}, {"O", @organization}], :otp)

    certificate = Certificate.self_signed(private_key, subject_rdn, validity: validity_days)

    %{
      cert_pem: Certificate.to_pem(certificate),
      private_key_pem: PrivateKey.to_pem(private_key)
    }
  end
end
