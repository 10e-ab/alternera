defmodule AlterneraProxy.Test.MtlsFixtures do
  @moduledoc """
  Certificate fixtures + in-test mTLS upstream for feature 028
  (upstream client certificates).

  Built ONCE per test run and cached in `:persistent_term` — five RSA-2048
  keypairs cost real time, so callers always go through `fixtures/0`.

  What you get (see `fixtures/0`):

    * a client identity chain `Root CA → Intermediate → leaf` — three
      levels ON PURPOSE: a server that trusts only the root can complete
      a handshake ONLY if the intermediate was actually transmitted, so
      chain-transmission assertions are real, not vacuous
    * a server identity (`CN=localhost` SAN) under a SEPARATE root — which
      doubles as the "wrong root" for rejecting-server scenarios
    * the client key in every encoding users bring: plaintext, traditional
      encrypted PEM (`Proc-Type`/DEK-Info, AES-256-CBC), and PKCS#8
      PBES2+PBKDF2 (via `openssl`; OTP cannot ENCODE PBES2 —
      `:pubkey_pbe.encrypt_parameters/2` has no clause for it — though it
      decodes it fine). Password for both: `password/0`.
    * a static scrypt-encrypted PKCS#8 key (`scrypt_key_pem/0`) that OTP
      cannot decrypt — for `unsupported_key_encryption` coverage. NOTE:
      it does NOT pair with the generated leaf; that's fine because key
      decryption fails before any key↔cert match is attempted.

  Gotchas encoded here so nobody rediscovers them:

    * `:public_key.pkix_test_data/1` MUST be given RSA keys
      (`{:key, {:rsa, 2048, 65537}}`) — its EC defaults produce material
      that fails every TLS 1.3 handshake on OTP 29 with
      `unable_to_supply_acceptable_cert`.
    * `client_config[:cert]` is the BARE leaf; the intermediate hides in
      `:cacerts`. `build/0` walks issuers to recover the ordered
      `[leaf | intermediates]` list the `certs_keys` option needs.
  """

  @password "secret123"
  @rsa {:key, {:rsa, 2048, 65_537}}
  @pt_key {__MODULE__, :fixtures}

  # `openssl pkcs8 -topk8 -scrypt` output. OTP's :public_key raises on the
  # scrypt KDF OID (1.3.6.1.4.1.11591.4.11), which is exactly the
  # `unsupported_key_encryption` case. Password is also "secret123" —
  # irrelevant, decryption never gets past the KDF.
  @scrypt_key_pem """
  -----BEGIN ENCRYPTED PRIVATE KEY-----
  MIIFLTBXBgkqhkiG9w0BBQ0wSjApBgkrBgEEAdpHBAswHAQQEmXrnOEGAZ7czN1Z
  kuykXQICQAACAQgCAQEwHQYJYIZIAWUDBAEqBBC7daUM4tT+SK9wTQRKvtxsBIIE
  0BLJvL9C87MdqS7TDzKPMFhMo6tNgQL3ool6MaOtK2CM7WiykfQ1Vzpm7WHcDQDy
  GB5s4EMJw7Q6LBEZ1uK0Gr1Ouw/SWrCii04QskpG+JztuFIQfuGzl46s0dA0A8h5
  MtmY5lfPjnKSu/gpKPeL/nKCTbDKq4KSr6hOewHuuXxE8ipKmc+yfz1VDjjHwQ9z
  DATDMO6tubPaCxoz3IWv/MZd6rdIr5WyhF/PvYr/nNuGu3dlcnPHH36KRymSnCa8
  jBvUcta9YHFqm0aVK3dw4FJhmFa9x4lGb9TMV772jbR1RfM7Nlh94RdOFoOlME5g
  pznf9vWD+jYPv7r0NIGvQp2fHFZaqDHlgm9URlJY6fMEU1IvrhAJEm6wy6SwOjj5
  QjGRJeLvpxj0sl/9EIFKL+KxYJ0uiW88KyYBUsa9HDzm+IuzkVE0q4Nk5q22fG49
  NhVoS6k8SxDtieG/gocpH7BtOSoOM4F4dJlbWTWPFXiC+yzgRY2CuIWsEJAgmVvP
  dPLcsrV9SSj2nE8ga5y/7ZR86ScUNJ3QwCCdQipmLgOrfHmof696CTUPEXE6k6Wr
  dOIVj6wnPJ8WJ4BbfsdjbxLd5fIk+HuyqYxIC31ILug36/QLnLwCKUUUT2bzNla+
  fhLYyjtW9UtQn4LYHnUdhuOkiAoWrIFPxqfv+ao1LocW2RAaSgl2TyD4v3/XWBAe
  MYVlCYgWyEokQW0N3i5BJjoibjvJqSwoO4m0TIxzc4Pj8M6PGS/jj21iKPaCQju0
  KIEXmbAaP3lTA2alrog9n2/8Icem8Us48iEekVOKFtcs2Kxi8+dyX0U+f7BY1T5A
  73iz+RdvpezUZ/QL2cwlYOHYZmh71xq1g5G9Z+MdMsYArW2263dmo8FxbAOzxIK4
  gFqZhrZ/L1We4FUCgo8SxjIptD72eG/mZzZv6zEFizr6HH4TeE+w4ovOipJ5ybqU
  2nxCBmwemZPqZ3Te1Vn1rc3DW+RPYWXs9Tl48xdFmti2JimVmq7SII+eq88Has04
  IZ6hKjRP/noalZTlRyiXPkF+9wmoMWl+UBwgNx3UwYA5VF2Qc24tjq/BMD4pvqg6
  ztaUNGDB1P9y79uMw7KhOHyGkjU6MMvfp1xC/hZlLLD56fTUffrFA12zkAx1pVLI
  nwxY6WnGCSTvlpMlKvIvl3wzk4CvYgMNCpTxOodTqVbOEPpw4RKfWpzYzp0f4ERC
  bOdxs2qe82FNAvX3ADlPuhBa2m4MGjyF24Xdxpor8CeMvunLVZmtissc5p8DubqL
  dI6Fq9+E8a2fJRmRcAyvOoXfbbvMtHqSzPCnqYrP2MMWEn4zxicp1AKWu5+CpXET
  QdUhxzcK8B0+CNKVnne6aOLiNdkNi5RPBUvwpYj9P6zlfCu7rNE2Hw8RNHJ070Y/
  xbu9zjacMc/QiohbpTbGemZWYACQsWCm3SBB4WNFVCICRyDTcXbfmnEFU4YKVJb9
  HCC94UXvs0cjV5pBbmsElDinfbr8QIyzOS2fsCX1PXmT5zSJSRjJahs896d0Dul0
  xfZhbJ0wLsgeU33oeRuZ0jkRzfsDsTk9b52dIY7ud8Fyi0qjPq79GPXA8Pdj/2OE
  ZNJ1Tv8Kjk1KChRzbSNNAvexPq2UDhmKbXB+7bNRdDKn
  -----END ENCRYPTED PRIVATE KEY-----
  """

  @doc "Password protecting the encrypted key variants."
  def password, do: @password

  @doc "Static scrypt-encrypted PKCS#8 key OTP cannot decrypt (see moduledoc)."
  def scrypt_key_pem, do: @scrypt_key_pem

  @doc """
  The cached fixture set. Shape:

      %{
        password: "secret123",
        client: %{
          cert_der:  binary,            # leaf
          chain_ders: [binary],         # [intermediate] — leaf-side first
          root_der:  binary,
          key: {:RSAPrivateKey, der},   # certs_keys-ready
          cert_pem:  binary,
          chain_pem: binary,            # intermediate(s), PEM
          root_pem:  binary,
          key_pem_plain: binary,
          key_pem_traditional_encrypted: binary,  # Proc-Type/DEK-Info AES-256-CBC
          key_pem_pkcs8_encrypted: binary,        # PBES2 + PBKDF2 (openssl)
          fingerprint_sha256: binary              # lowercase hex, of the leaf
        },
        server: %{
          cert_der: binary, key: {atom, der}, root_der: binary,
          cacerts: [binary]             # what a CLIENT should trust to verify us
        }
      }
  """
  def fixtures, do: build_once(@pt_key, &build/0)

  @doc """
  An already-EXPIRED client cert + key (PEM), for `certificate_expired`
  upload-validation coverage. Lazily built and cached separately from
  `fixtures/0`. Shape: `%{cert_pem: pem, key_pem: pem}`.
  """
  def expired_client do
    lazy_cached(:expired_client, fn ->
      today = Date.utc_today()
      validity = {Date.to_erl(Date.add(today, -30)), Date.to_erl(Date.add(today, -1))}

      suite =
        :public_key.pkix_test_data(%{
          root: [@rsa],
          peer: [@rsa, {:validity, validity}]
        })

      {key_type, key_der} = suite[:key]
      key_entity = :public_key.der_decode(key_type, key_der)

      %{
        cert_pem: cert_pem(suite[:cert]),
        key_pem: :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])
      }
    end)
  end

  @doc """
  A NOT-YET-VALID client cert + key (PEM) — `notBefore` 30 days out — for
  `certificate_not_yet_valid` upload-validation coverage. Lazily built and
  cached. Shape: `%{cert_pem: pem, key_pem: pem}`.
  """
  def not_yet_valid_client do
    lazy_cached(:not_yet_valid_client, fn ->
      today = Date.utc_today()
      validity = {Date.to_erl(Date.add(today, 30)), Date.to_erl(Date.add(today, 60))}

      suite =
        :public_key.pkix_test_data(%{
          root: [@rsa],
          peer: [@rsa, {:validity, validity}]
        })

      {key_type, key_der} = suite[:key]
      key_entity = :public_key.der_decode(key_type, key_der)

      %{
        cert_pem: cert_pem(suite[:cert]),
        key_pem: :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])
      }
    end)
  end

  @doc """
  A client identity with TWO intermediates (`Root → Int1 → Int0 → leaf`),
  for chain-order-normalization coverage — with a single intermediate
  there is no order to get wrong. Lazily built and cached. Shape:

      %{cert_pem: pem, key_pem: pem,
        chain_pem_ordered: pem,    # [int0, int1] — leaf-side first
        chain_pem_reversed: pem}   # [int1, int0]
  """
  def deep_client do
    lazy_cached(:deep_client, fn ->
      data =
        :public_key.pkix_test_data(%{
          server_chain: %{root: [@rsa], intermediates: [], peer: [@rsa]},
          client_chain: %{root: [@rsa], intermediates: [[@rsa], [@rsa]], peer: [@rsa]}
        })

      client_conf = data.client_config
      leaf_der = Keyword.fetch!(client_conf, :cert)

      all_cas =
        Enum.uniq(
          Keyword.fetch!(client_conf, :cacerts) ++
            Keyword.fetch!(data.server_config, :cacerts)
        )

      chain = walk_intermediates(leaf_der, all_cas)

      2 = length(chain)

      {key_type, key_der} = Keyword.fetch!(client_conf, :key)
      key_entity = :public_key.der_decode(key_type, key_der)

      %{
        cert_pem: cert_pem(leaf_der),
        key_pem: :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)]),
        chain_pem_ordered: Enum.map_join(chain, &cert_pem/1),
        chain_pem_reversed: Enum.map_join(Enum.reverse(chain), &cert_pem/1)
      }
    end)
  end

  @doc """
  A client identity UNRELATED to `fixtures/0` (own root, no shared trust),
  for feature 029 "presents a cert matching no registration" coverage.
  Explicit validity — `pkix_test_data`'s ~7-day default sits inside the
  30-day expiry-warning window and would trip warning assertions, so the end
  is 90 days out. The start is YESTERDAY, not today: `pkix_test_data` stamps
  a bare date tuple at 13:00:00 UTC, so a window opening "today" leaves the
  cert `not_yet_valid` for every run before 13:00 UTC — a test that passes
  in the afternoon and fails in the morning.
  Lazily built and cached. Shape:

      %{cert_der: der, key: {type, der}, cert_pem: pem, key_pem: pem,
        fingerprint_sha256: binary}   # lowercase hex, of the leaf
  """
  def stranger_client do
    lazy_cached(:stranger_client, fn ->
      today = Date.utc_today()
      validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, 90))}

      suite =
        :public_key.pkix_test_data(%{
          root: [@rsa],
          peer: [@rsa, {:validity, validity}]
        })

      leaf_der = Keyword.fetch!(suite, :cert)
      {key_type, key_der} = key = Keyword.fetch!(suite, :key)
      key_entity = :public_key.der_decode(key_type, key_der)

      %{
        cert_der: leaf_der,
        key: key,
        cert_pem: cert_pem(leaf_der),
        key_pem: :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)]),
        fingerprint_sha256: :crypto.hash(:sha256, leaf_der) |> Base.encode16(case: :lower)
      }
    end)
  end

  @doc """
  TLS-connect to `port` presenting a client identity — the mirror image of
  `mtls_server/1`, for feature 029 (the proxy as TLS *server*). Returns
  whatever `:ssl.connect/4` returns: `{:ok, sslsocket} | {:error, reason}`.

  Options:

    * `:identity` — `:client` (default; `fixtures/0` leaf + intermediate
      chain, leaf-side first as `certs_keys` requires), `:stranger`
      (`stranger_client/0`), or `:none` (no client cert offered)
    * `:host` — default `~c"127.0.0.1"`
    * `:alpn` — protocols to advertise, e.g. `["http/1.1"]` (optional)
    * `:timeout` — connect+handshake timeout, default 5_000
    * extra ssl options via `:ssl_opts` (appended last, so they win)

  Always `verify: :verify_none` (tests pin the endpoint cert by behavior,
  not by trust), `active: false`, `mode: :binary`.
  """
  def mtls_client(port, opts \\ []) when is_integer(port) do
    identity_opts =
      case Keyword.get(opts, :identity, :client) do
        :client ->
          fx = fixtures()
          [certs_keys: [%{cert: [fx.client.cert_der | fx.client.chain_ders], key: fx.client.key}]]

        :stranger ->
          stranger = stranger_client()
          [certs_keys: [%{cert: stranger.cert_der, key: stranger.key}]]

        :none ->
          []
      end

    alpn_opts =
      case Keyword.get(opts, :alpn) do
        nil -> []
        protos -> [alpn_advertised_protocols: Enum.map(protos, &to_string/1)]
      end

    ssl_opts =
      [verify: :verify_none, active: false, mode: :binary] ++
        identity_opts ++ alpn_opts ++ Keyword.get(opts, :ssl_opts, [])

    host = Keyword.get(opts, :host, ~c"127.0.0.1")
    timeout = Keyword.get(opts, :timeout, 5_000)

    :ssl.connect(host, port, ssl_opts, timeout)
  end

  @doc """
  Start an in-test mTLS upstream. Returns

      %{port: port, events: (-> [event]), stop: (-> :ok)}

  where `event` is `{:handshake_ok, peer_der | :no_peercert}` or
  `{:handshake_error, reason}`, newest first. Every accepted connection is
  answered with a minimal `HTTP/1.1 200` ("ok") and closed.

  Options:

    * `:client_auth` — `:required` (default; `verify_peer` +
      `fail_if_no_peer_cert`) or `:none` (`verify_none` — the
      "server that never asks" case)
    * `:trust` — `:client_root` (default; presented client chains validate)
      or `:wrong_root` (trusts the SERVER root instead, so the client
      identity is rejected with unknown_ca — the "rejecting server" case)
    * `:alpn` — advertised protocols, e.g. `["h2", "http/1.1"]` (optional)
  """
  def mtls_server(opts \\ []) do
    fx = fixtures()
    client_auth = Keyword.get(opts, :client_auth, :required)
    trust = Keyword.get(opts, :trust, :client_root)

    trusted_root =
      case trust do
        :client_root -> fx.client.root_der
        :wrong_root -> fx.server.root_der
      end

    auth_opts =
      case client_auth do
        :required -> [verify: :verify_peer, fail_if_no_peer_cert: true, cacerts: [trusted_root]]
        :none -> [verify: :verify_none]
      end

    alpn_opts =
      case Keyword.get(opts, :alpn) do
        nil -> []
        protos -> [alpn_preferred_protocols: Enum.map(protos, &to_string/1)]
      end

    listen_opts =
      [
        certs_keys: [%{cert: fx.server.cert_der, key: fx.server.key}],
        active: false,
        mode: :binary,
        reuseaddr: true
      ] ++ auth_opts ++ alpn_opts

    # Unlinked on purpose: `stop` is typically wired to `on_exit`, which
    # runs after the test process (and anything linked to it) is gone.
    {:ok, agent} = Agent.start(fn -> [] end)
    {:ok, lsock} = :ssl.listen(0, listen_opts)
    {:ok, {_addr, port}} = :ssl.sockname(lsock)

    acceptor = spawn(fn -> accept_loop(lsock, agent) end)

    %{
      port: port,
      events: fn -> Agent.get(agent, & &1) end,
      stop: fn ->
        :ssl.close(lsock)
        Process.exit(acceptor, :kill)
        if Process.alive?(agent), do: Agent.stop(agent)
        :ok
      end
    }
  end

  @doc "Subject CN of a DER certificate — for peercert assertions."
  def cert_cn(der) when is_binary(der) do
    {:OTPCertificate, tbs, _sig_alg, _sig} = :public_key.pkix_decode_cert(der, :otp)
    # OTPTBSCertificate: {tag, version, serial, sig, issuer, validity, subject, ...}
    {:rdnSequence, rdns} = elem(tbs, 6)

    rdns
    |> List.flatten()
    |> Enum.find_value(fn
      {:AttributeTypeAndValue, {2, 5, 4, 3}, value} -> cn_to_string(value)
      _other -> nil
    end)
  end

  ## ── fixture construction ────────────────────────────────────────────

  defp lazy_cached(name, build_fun), do: build_once({__MODULE__, name}, build_fun)

  # Builds `key` once per run. The build takes long enough (RSA key
  # generation) that two async tests asking at once used to both build, and
  # the second `put` replaced the set the first test had already stored
  # certificates from — the test then compared them against the other set.
  # So the build runs under a lock, and whoever gets it second finds it done.
  defp build_once(key, build_fun) do
    case :persistent_term.get(key, nil) do
      nil ->
        :global.trans({key, self()}, fn ->
          case :persistent_term.get(key, nil) do
            nil ->
              built = build_fun.()
              :persistent_term.put(key, built)
              built

            cached ->
              cached
          end
        end)

      cached ->
        cached
    end
  end

  defp build do
    data =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [@rsa],
          intermediates: [],
          peer: [
            @rsa,
            {:extensions, [{:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}]}
          ]
        },
        client_chain: %{
          root: [@rsa],
          intermediates: [[@rsa]],
          peer: [@rsa]
        }
      })

    client_conf = data.client_config
    server_conf = data.server_config

    leaf_der = Keyword.fetch!(client_conf, :cert)

    # :cacerts semantics are trust-direction: client_config.cacerts is what
    # the CLIENT trusts (⊇ server root), server_config.cacerts what the
    # SERVER trusts (⊇ client root + intermediate). Chain walking needs
    # issuers regardless of direction — use the union for both sides.
    all_cas =
      Enum.uniq(Keyword.fetch!(client_conf, :cacerts) ++ Keyword.fetch!(server_conf, :cacerts))

    {key_type, key_der} = client_key = Keyword.fetch!(client_conf, :key)

    # Leaf-side-first order throughout: [leaf | intermediates]; the root
    # signs the LAST element of that list.
    chain_ders = walk_intermediates(leaf_der, all_cas)
    root_der = find_root([leaf_der | chain_ders], all_cas)

    key_entity = :public_key.der_decode(key_type, key_der)
    key_pem_plain = :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])

    # Traditional encrypted PEM (Proc-Type: 4,ENCRYPTED / DEK-Info). OTP can
    # both encode and decode this one. 16-byte salt/IV for AES-256-CBC.
    traditional_encrypted =
      :public_key.pem_encode([
        :public_key.pem_entry_encode(
          key_type,
          key_entity,
          {{~c"AES-256-CBC", :crypto.strong_rand_bytes(16)}, String.to_charlist(@password)}
        )
      ])

    %{
      password: @password,
      client: %{
        cert_der: leaf_der,
        chain_ders: chain_ders,
        root_der: root_der,
        key: client_key,
        cert_pem: cert_pem(leaf_der),
        chain_pem: Enum.map_join(chain_ders, &cert_pem/1),
        root_pem: cert_pem(root_der),
        key_pem_plain: key_pem_plain,
        key_pem_traditional_encrypted: traditional_encrypted,
        key_pem_pkcs8_encrypted: pkcs8_encrypt_with_openssl(key_pem_plain),
        fingerprint_sha256: :crypto.hash(:sha256, leaf_der) |> Base.encode16(case: :lower)
      },
      server: %{
        cert_der: Keyword.fetch!(server_conf, :cert),
        key: Keyword.fetch!(server_conf, :key),
        root_der: find_root([Keyword.fetch!(server_conf, :cert)], all_cas),
        cacerts: Keyword.fetch!(client_conf, :cacerts)
      }
    }
  end

  # pkix_test_data returns the bare leaf as :cert and buries intermediates
  # in :cacerts — walk issuer links to recover the ordered chain
  # (leaf-side first, root EXCLUDED: the root is the peer's trust anchor,
  # not part of what we transmit).
  defp walk_intermediates(leaf_der, cacerts) do
    do_walk(leaf_der, cacerts, [])
  end

  defp do_walk(der, cacerts, acc) do
    issuer =
      Enum.find(cacerts, fn ca ->
        ca != der and :public_key.pkix_is_issuer(der, ca)
      end)

    case issuer do
      nil ->
        Enum.reverse(acc)

      ca ->
        if :public_key.pkix_is_self_signed(ca) do
          Enum.reverse(acc)
        else
          do_walk(ca, cacerts, [ca | acc])
        end
    end
  end

  defp find_root(chain, cacerts) do
    last = List.last(chain)

    Enum.find(cacerts, fn ca ->
      :public_key.pkix_is_self_signed(ca) and :public_key.pkix_is_issuer(last, ca)
    end) ||
      raise "mtls fixture: no self-signed root found for generated chain"
  end

  defp cert_pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  # OTP cannot ENCODE PKCS#8 EncryptedPrivateKeyInfo (PBES2) — only decode
  # it — so this one variant shells out to openssl. Test-only, throwaway
  # generated material; temp files are acceptable here (and are removed).
  defp pkcs8_encrypt_with_openssl(plain_key_pem) do
    dir = Path.join(System.tmp_dir!(), "mtls_fixtures_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    in_path = Path.join(dir, "key.pem")

    try do
      File.write!(in_path, plain_key_pem)

      case System.cmd(
             "openssl",
             ["pkcs8", "-topk8", "-v2", "aes256", "-passout", "pass:#{@password}", "-in", in_path]
           ) do
        {pem, 0} ->
          pem

        {out, status} ->
          raise "mtls fixture: openssl pkcs8 failed (exit #{status}): #{out}"
      end
    rescue
      e in ErlangError ->
        case e do
          %ErlangError{original: :enoent} ->
            reraise RuntimeError.exception(
                      "mtls fixture: `openssl` binary not found on PATH — required to " <>
                        "build the PKCS#8 PBES2 encrypted-key fixture (OTP cannot encode PBES2)"
                    ),
                    __STACKTRACE__

          _other ->
            reraise e, __STACKTRACE__
        end
    after
      File.rm_rf!(dir)
    end
  end

  ## ── in-test server internals ────────────────────────────────────────

  defp accept_loop(lsock, agent) do
    case :ssl.transport_accept(lsock) do
      {:ok, tsock} ->
        spawn(fn -> handle_conn(tsock, agent) end)
        accept_loop(lsock, agent)

      {:error, _closed} ->
        # listener closed by stop fun — orderly end
        :ok
    end
  end

  defp handle_conn(tsock, agent) do
    case :ssl.handshake(tsock, 5_000) do
      {:ok, sock} ->
        peer =
          case :ssl.peercert(sock) do
            {:ok, der} -> der
            {:error, :no_peercert} -> :no_peercert
          end

        Agent.update(agent, &[{:handshake_ok, peer} | &1])
        serve_http(sock)

      {:error, reason} ->
        Agent.update(agent, &[{:handshake_error, reason} | &1])
    end
  end

  # Minimal HTTP/1.1 responder: read until end-of-headers (or give up after
  # 2s — a TLS-only probe that never sends a request still gets logged via
  # the handshake event), answer 200, close.
  defp serve_http(sock), do: serve_http(sock, "")

  defp serve_http(sock, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      _ =
        :ssl.send(
          sock,
          "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
        )

      :ssl.close(sock)
    else
      case :ssl.recv(sock, 0, 2_000) do
        {:ok, data} -> serve_http(sock, buffer <> data)
        {:error, _timeout_or_closed} -> :ssl.close(sock)
      end
    end
  end

  defp cn_to_string({:utf8String, chars}), do: to_string(chars)
  defp cn_to_string({:printableString, chars}), do: to_string(chars)
  defp cn_to_string(chars) when is_list(chars), do: to_string(chars)
end
