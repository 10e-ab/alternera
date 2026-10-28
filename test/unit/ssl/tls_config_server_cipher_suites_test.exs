defmodule AlterneraProxy.SSL.TLSConfigServerCipherSuitesTest do
  @moduledoc """
  The suite list both TLS listeners offer. Pinned because the defect it
  closes (CONFORMANCE_FINDINGS.md F27) was invisible for as long as the
  listeners served RSA certificates: static ECDH only becomes negotiable
  with an EC certificate, and then it uses the certificate against its own
  `keyUsage`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.TLSConfig

  test "no static ECDH suite is offered" do
    for suite <- TLSConfig.server_cipher_suites() do
      refute suite.key_exchange in [:ecdh_ecdsa, :ecdh_rsa],
             "static ECDH suite offered: #{:ssl.suite_to_str(suite)}"
    end
  end

  test "everything else OTP offers by default is still there, in OTP's order" do
    defaults = :ssl.cipher_suites(:default, :"tlsv1.3")
    kept = Enum.reject(defaults, &(&1.key_exchange in [:ecdh_ecdsa, :ecdh_rsa]))

    assert TLSConfig.server_cipher_suites() == kept
    assert Enum.any?(kept, &(&1.key_exchange == :any)), "TLS 1.3 suites present"
    assert Enum.any?(kept, &(&1.key_exchange == :ecdhe_ecdsa)), "ECDHE-ECDSA present"
    assert Enum.any?(kept, &(&1.key_exchange == :ecdhe_rsa)), "ECDHE-RSA present"
  end
end
