defmodule AlterneraProxy.RawTlsHello do
  @moduledoc """
  A hand-rolled TLS 1.2 ClientHello, so a test can control exactly which
  `signature_algorithms` a client offers and read back the signature scheme
  the server actually used in its ServerKeyExchange.

  `:ssl.connect/3` cannot express this: its `signature_algs` option is
  filtered against what OTP itself supports, so the legacy SHA-1 schemes a
  scanner offers (`testssl.sh`'s `run_fs` narrowing loop) never reach the
  wire. See CONFORMANCE_FINDINGS.md F34.
  """

  # AlertLevel (RFC 5246 §7.2). Only `fatal` ends the exchange.
  @fatal 2

  # {hash, signature} pairs as they travel in the extension (RFC 5246 §7.4.1.4.1).
  @modern [{6, 1}, {5, 1}, {4, 1}, {8, 6}, {8, 5}, {8, 4}, {4, 3}, {5, 3}, {6, 3}]
  @legacy_only [
    {8, 28},
    {8, 27},
    {8, 26},
    {8, 11},
    {8, 10},
    {8, 9},
    {8, 8},
    {8, 7},
    {3, 1},
    {2, 1},
    {1, 1}
  ]

  @doc "A modern offer: SHA-2 RSA/PSS/ECDSA schemes only."
  def modern_offer, do: @modern

  @doc """
  The offer `testssl.sh` is left with in the last round of its signature
  algorithm walk: everything OTP cannot use, plus `RSA+SHA1` and `RSA+MD5`.
  """
  def legacy_only_offer, do: @legacy_only

  @doc """
  Send one TLS 1.2 ClientHello offering `sigalgs` and report what came back.

  Returns `{:signed_with, scheme}` with the ServerKeyExchange's signature
  scheme (`:rsa_pkcs1_sha1`, `:rsa_pkcs1_sha512`, …), `{:alert, level,
  description}`, or `{:closed, reason}`. Pass `sigalgs: :absent` to omit the
  extension altogether.
  """
  def signature_scheme(port, sni, sigalgs, timeout \\ 5_000) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], timeout) do
      {:ok, socket} ->
        try do
          :ok = :gen_tcp.send(socket, client_hello(sni, sigalgs))
          read(socket, <<>>, timeout)
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        {:closed, reason}
    end
  end

  @doc "The ClientHello bytes themselves, for tests that drive their own socket."
  def client_hello(sni, sigalgs) do
    extensions =
      extension(0x0000, <<byte_size(sni) + 3::16, 0, byte_size(sni)::16, sni::binary>>) <>
        extension(0x000A, <<4::16, 0x00, 0x1D, 0x00, 0x17>>) <>
        extension(0x000B, <<2, 0x01, 0x00>>) <>
        signature_algorithms(sigalgs)

    # ECDHE-RSA and ECDHE-ECDSA AEAD suites: every one of them signs its
    # ServerKeyExchange, which is the message under test.
    ciphers = <<0xC0, 0x2F, 0xC0, 0x30, 0xC0, 0x2B, 0xC0, 0x2C, 0xC0, 0x27, 0xC0, 0x28>>

    body =
      <<0x03, 0x03>> <>
        :crypto.strong_rand_bytes(32) <>
        <<0>> <>
        <<byte_size(ciphers)::16, ciphers::binary>> <>
        <<1, 0>> <>
        <<byte_size(extensions)::16, extensions::binary>>

    handshake = <<1, byte_size(body)::24, body::binary>>
    <<0x16, 0x03, 0x01, byte_size(handshake)::16, handshake::binary>>
  end

  defp signature_algorithms(:absent), do: <<>>

  defp signature_algorithms(pairs) do
    payload = for {hash, sign} <- pairs, into: <<>>, do: <<hash, sign>>
    extension(0x000D, <<byte_size(payload)::16, payload::binary>>)
  end

  defp extension(type, payload), do: <<type::16, byte_size(payload)::16, payload::binary>>

  defp read(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        acc = acc <> data

        case records(acc) do
          {:ok, result} -> result
          :more -> read(socket, acc, timeout)
        end

      {:error, reason} ->
        {:closed, reason}
    end
  end

  # Only a FATAL alert is an answer. A warning rides along ahead of a
  # perfectly good handshake (OTP sends `user_canceled` (90) that way, and
  # `unrecognized_name` (112) is the classic one when SNI matches nothing), so
  # returning the first alert record whatever its level reports a warning as
  # the outcome and never reads the result the caller asked for. Skip it and
  # keep reading.
  defp records(<<0x15, _major, _minor, len::16, rest::binary>>) when byte_size(rest) >= len do
    <<body::binary-size(^len), tail::binary>> = rest
    <<level, description, _::binary>> = body

    if level == @fatal do
      {:ok, {:alert, level, description}}
    else
      records(tail)
    end
  end

  defp records(<<0x16, _major, _minor, len::16, rest::binary>>) when byte_size(rest) >= len do
    <<body::binary-size(^len), tail::binary>> = rest

    case server_key_exchange(body) do
      [scheme | _] -> {:ok, {:signed_with, scheme}}
      [] -> records(tail)
    end
  end

  defp records(_), do: :more

  # ServerKeyExchange (type 12) for an ECDHE suite: curve_type(1)
  # named_curve(2) pubkey_len(1) pubkey signature_algorithm(2) …
  defp server_key_exchange(<<12, len::24, body::binary-size(len), tail::binary>>) do
    case body do
      <<3, _curve::16, key_len, _key::binary-size(key_len), hash, sign, _::binary>> ->
        [scheme_name({hash, sign})]

      _ ->
        server_key_exchange(tail)
    end
  end

  defp server_key_exchange(<<_type, len::24, _body::binary-size(len), tail::binary>>),
    do: server_key_exchange(tail)

  defp server_key_exchange(_), do: []

  defp scheme_name({1, 1}), do: :rsa_pkcs1_md5
  defp scheme_name({2, 1}), do: :rsa_pkcs1_sha1
  defp scheme_name({2, 3}), do: :ecdsa_sha1
  defp scheme_name({3, 1}), do: :rsa_pkcs1_sha224
  defp scheme_name({3, 3}), do: :ecdsa_sha224
  defp scheme_name({4, 1}), do: :rsa_pkcs1_sha256
  defp scheme_name({5, 1}), do: :rsa_pkcs1_sha384
  defp scheme_name({6, 1}), do: :rsa_pkcs1_sha512
  defp scheme_name({4, 3}), do: :ecdsa_secp256r1_sha256
  defp scheme_name({5, 3}), do: :ecdsa_secp384r1_sha384
  defp scheme_name({8, 4}), do: :rsa_pss_rsae_sha256
  defp scheme_name({8, 5}), do: :rsa_pss_rsae_sha384
  defp scheme_name({8, 6}), do: :rsa_pss_rsae_sha512
  defp scheme_name(other), do: other
end
