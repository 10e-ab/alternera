defmodule AlterneraProxy.SSL.TLSConfigServerSignatureAlgsTest do
  @moduledoc """
  The signature schemes both front doors pin. With the option unset OTP uses
  its `:all` list, which keeps RFC 8446's SHA-1 legacy schemes (and the
  SHA-224 pairs), and will sign a TLS 1.2 ServerKeyExchange with `RSA+SHA1`
  for any client that offers nothing better (CONFORMANCE_FINDINGS.md F34).

  These assertions are deliberately about the CONTENT of the pinned list, not
  about how `server_signature_algs/0` computes it: an earlier version of this
  file asserted `== :ssl.signature_algs(:default, _) -- sha1`, which is the
  implementation restated and would have kept passing through any regression.
  The end-to-end proof lives in `test/integration/reverse_proxy_tls_test.exs`
  and `secure_ingress_tls_accept_test.exs`, which read the scheme off the wire.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.TLSConfig

  test "no SHA-1 scheme is accepted" do
    algs = TLSConfig.server_signature_algs()

    refute :rsa_pkcs1_sha1 in algs
    refute :ecdsa_sha1 in algs
    refute {:sha, :rsa} in algs
    refute {:sha, :ecdsa} in algs
  end

  test "keeps what TLS 1.2 and TLS 1.3 both need" do
    algs = TLSConfig.server_signature_algs()

    # TLS 1.2 RSA certificates sign with these (OTP maps the TLS 1.3 scheme
    # names onto TLS 1.2's hash/sign pairs).
    assert :rsa_pkcs1_sha256 in algs
    assert :rsa_pkcs1_sha512 in algs
    # ECDSA and Ed25519 site certificates over TLS 1.3 — pinning the TLS 1.2
    # default list instead drops all of these, which is the regression this
    # replaced.
    assert :ecdsa_secp256r1_sha256 in algs
    assert :eddsa_ed25519 in algs
    assert :rsa_pss_rsae_sha256 in algs
  end

  test "no weak legacy scheme OTP would otherwise offer survives" do
    algs = TLSConfig.server_signature_algs()

    # Everything `:all` has that `:default` does not — the exact set that
    # reaches the wire when the option is left unset. `{:sha224, :rsa}` is the
    # one the secure ingress can still be walked down to (it sets
    # `signature_algs_cert`); it must never be reachable through THIS list.
    for weak <- [:rsa_pkcs1_sha1, :ecdsa_sha1, {:sha224, :rsa}, {:sha224, :ecdsa}, {:sha, :dsa}] do
      refute weak in algs, "#{inspect(weak)} must not be offered for handshake signatures"
    end
  end

  test "the pin is narrower than what OTP would use unpinned" do
    # The regression this guards is someone dropping the option, or setting it
    # to `:all`, on the grounds that the SHA-1 subtraction is a no-op. It is —
    # the pin is not. See the moduledoc on TLSConfig.server_signature_algs/0.
    algs = TLSConfig.server_signature_algs()
    unpinned = :ssl.signature_algs(:all, :"tlsv1.3")

    assert algs != unpinned
    assert Enum.all?(algs, &(&1 in unpinned)), "the pin must only ever REMOVE schemes"
    refute Enum.empty?(unpinned -- algs)
  end
end
