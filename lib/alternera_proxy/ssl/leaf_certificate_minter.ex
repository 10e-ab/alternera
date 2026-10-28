defmodule AlterneraProxy.SSL.LeafCertificateMinter do
  @moduledoc """
  Mints a TLS **server leaf** certificate from a CA, returning PEM strings.

  Used by `AlterneraProxy.SSL.Changes.GenerateFromTenantCa` so a tenant can
  issue a reverse-proxy site certificate from their own CA instead of
  uploading externally-obtained material.

  ## Relationship to `AlterneraProxy.SSL.CertificateManager`

  `CertificateManager` mints leaves for the **MITM** path: it is
  file-path-in / file-path-out, caches by `{hostname, tenant_id}`, derives
  its SANs from a single hostname, and funnels through a GenServer. None of
  that fits here — a reverse-proxy site cert covers an operator-chosen SAN
  list, is minted once at the user's request, and must land in the database
  as PEM strings. This module is therefore a separate, self-contained
  minter: same `openssl` toolchain and the same leaf profile (EC P-256,
  serverAuth), but caller-supplied SANs and no caching or process
  serialization. Keep the two leaf profiles in sync if either changes.

  ## Validity

  Capped at `min(requested, CA remaining lifetime, 398 days)`. The 398-day
  ceiling mirrors `CertificateManager` — Apple's Security framework rejects
  server certificates with longer lifetimes. A CA with no remaining
  lifetime fails with `{:error, :ca_expired}` rather than emitting an
  already-expired leaf.

  ## SAN safety

  Subject entries are written into an `openssl` config file, so they are
  validated against a strict DNS-name charset (with at most one leading
  `*.` wildcard label) BEFORE being interpolated. Anything else is rejected
  with `{:error, {:invalid_subject, entry}}` — this is the boundary that
  keeps operator input out of `openssl`'s config grammar.
  """

  require Logger

  alias AlterneraProxy.SSL.OpenSSL
  alias AlterneraProxy.SSL.ServerCertificateValidation

  # Apple's Security framework rejects server certs valid > 398 days.
  @max_validity_days 398
  @default_validity_days 365
  # DNS label charset, optionally preceded by a single `*.` wildcard label.
  @subject_regex ~r/^(\*\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
  @max_cn_length 64

  @type mint_result :: %{cert_pem: String.t(), key_pem: String.t()}

  @doc """
  Mint a leaf certificate covering `subjects`, signed by the given CA.

  `subjects` is a non-empty list of DNS names (exact or `*.`-wildcard);
  every entry becomes a `subjectAltName` DNS entry, and the first is used
  as the Common Name. Options:

    * `:validity_days` — requested lifetime, capped as described above
      (default #{@default_validity_days})

  Returns `{:ok, %{cert_pem: ..., key_pem: ...}}`. The key is an EC P-256
  key in PKCS#8 form; the caller is responsible for encrypting it before
  persistence.
  """
  @spec mint([String.t()], String.t(), String.t(), keyword()) ::
          {:ok, mint_result()} | {:error, term()}
  def mint(subjects, ca_cert_pem, ca_key_pem, opts \\ [])

  def mint(subjects, ca_cert_pem, ca_key_pem, opts)
      when is_list(subjects) and is_binary(ca_cert_pem) and is_binary(ca_key_pem) do
    with {:ok, normalized} <- normalize_subjects(subjects),
         {:ok, days} <- resolve_validity_days(ca_cert_pem, opts) do
      in_temp_dir(fn dir -> do_mint(dir, normalized, ca_cert_pem, ca_key_pem, days) end)
    end
  end

  def mint(_subjects, _ca_cert_pem, _ca_key_pem, _opts), do: {:error, :invalid_arguments}

  ## Subjects ---------------------------------------------------------------

  defp normalize_subjects([]), do: {:error, :no_subjects}

  defp normalize_subjects(subjects) do
    subjects
    |> Enum.map(&normalize_subject/1)
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, subject}, {:ok, acc} -> {:cont, {:ok, [subject | acc]}}
      {:error, _} = error, _acc -> {:halt, error}
    end)
    |> case do
      {:ok, reversed} ->
        {:ok, reversed |> Enum.reverse() |> Enum.uniq()}

      {:error, {:invalid_subject, subject}} = error ->
        # Subject is caller-supplied hostname text, never key material.
        Logger.warning(
          "[LeafCertificateMinter] refusing to mint: invalid subject #{inspect(subject)}"
        )

        error
    end
  end

  defp normalize_subject(subject) when is_binary(subject) do
    normalized = subject |> String.trim() |> String.trim_trailing(".") |> String.downcase()

    cond do
      normalized == "" ->
        {:error, {:invalid_subject, subject}}

      String.length(normalized) > 253 ->
        {:error, {:invalid_subject, subject}}

      not Regex.match?(@subject_regex, normalized) ->
        {:error, {:invalid_subject, subject}}

      true ->
        {:ok, normalized}
    end
  end

  defp normalize_subject(subject), do: {:error, {:invalid_subject, subject}}

  ## Validity ---------------------------------------------------------------

  defp resolve_validity_days(ca_cert_pem, opts) do
    requested = Keyword.get(opts, :validity_days) || @default_validity_days

    case ServerCertificateValidation.certificate_window(ca_cert_pem) do
      {:ok, _not_before, ca_not_after} ->
        ca_remaining = DateTime.diff(ca_not_after, DateTime.utc_now(), :day)
        days = Enum.min([requested, ca_remaining, @max_validity_days])

        if days > 0 do
          {:ok, days}
        else
          Logger.warning(
            "[LeafCertificateMinter] refusing to mint: signing CA expires #{DateTime.to_iso8601(ca_not_after)}"
          )

          {:error, :ca_expired}
        end

      {:error, reason} ->
        Logger.error("[LeafCertificateMinter] could not read CA validity: #{inspect(reason)}")
        {:error, :invalid_ca_pem}
    end
  end

  ## Minting ----------------------------------------------------------------

  defp do_mint(dir, subjects, ca_cert_pem, ca_key_pem, days) do
    paths = %{
      ca_cert: Path.join(dir, "ca.pem"),
      ca_key: Path.join(dir, "ca-key.pem"),
      key: Path.join(dir, "leaf-key.pem"),
      csr: Path.join(dir, "leaf.csr"),
      cert: Path.join(dir, "leaf.pem"),
      config: Path.join(dir, "leaf.conf")
    }

    with :ok <- write_secret(paths.ca_key, ca_key_pem),
         :ok <- File.write(paths.ca_cert, ca_cert_pem),
         :ok <- File.write(paths.config, cert_config(subjects)),
         :ok <- generate_private_key(paths.key),
         :ok <- generate_csr(paths.key, paths.csr, common_name(subjects)),
         :ok <- sign_certificate(paths, days),
         {:ok, cert_pem} <- File.read(paths.cert),
         {:ok, key_pem} <- File.read(paths.key) do
      {:ok, %{cert_pem: cert_pem, key_pem: key_pem}}
    else
      {:error, reason} = error ->
        Logger.error("[LeafCertificateMinter] minting failed: #{inspect(reason)}")
        error
    end
  end

  # CN is limited to 64 characters by X.509; SANs carry the authoritative
  # names, so a truncated CN is cosmetic.
  defp common_name([first | _]), do: String.slice(first, 0, @max_cn_length)

  defp cert_config(subjects) do
    san_entries = Enum.map_join(subjects, ", ", &"DNS:#{&1}")

    """
    [v3_req]
    basicConstraints = critical, CA:FALSE
    keyUsage = critical, digitalSignature, keyEncipherment
    extendedKeyUsage = serverAuth
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid,issuer
    subjectAltName = #{san_entries}
    """
  end

  defp generate_private_key(key_file) do
    # EC P-256 matches the MITM leaf profile: markedly cheaper handshakes
    # than RSA at equivalent strength, and universally supported by
    # TLS 1.2+ clients.
    with :ok <-
           openssl(
             [
               "genpkey",
               "-algorithm",
               "EC",
               "-pkeyopt",
               "ec_paramgen_curve:prime256v1",
               "-out",
               key_file
             ],
             :generate_private_key
           ) do
      # Lock the leaf key down immediately. openssl writes it with the process
      # umask (commonly 0644 — world/group-readable), unlike the CA key which
      # goes through write_secret/2. This is the live TLS server key for the
      # tenant's site, so it gets the same 0600 treatment.
      File.chmod(key_file, 0o600)
    end
  end

  defp generate_csr(key_file, csr_file, common_name) do
    openssl(
      [
        "req",
        "-new",
        "-key",
        key_file,
        "-out",
        csr_file,
        "-subj",
        "/CN=#{common_name}"
      ],
      :generate_csr
    )
  end

  defp sign_certificate(paths, days) do
    openssl(
      [
        "x509",
        "-req",
        "-in",
        paths.csr,
        "-CA",
        paths.ca_cert,
        "-CAkey",
        paths.ca_key,
        "-set_serial",
        random_serial(),
        "-days",
        Integer.to_string(days),
        "-sha256",
        "-extensions",
        "v3_req",
        "-extfile",
        paths.config,
        "-out",
        paths.cert
        # A passphrase-protected CA key is a failed read, not a prompt this
        # call would wait on.
        | OpenSSL.no_passphrase()
      ],
      :sign_certificate
    )
  end

  defp openssl(args, step) do
    case OpenSSL.cmd(args, stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, status} ->
        # openssl echoes only file paths and the subject here — no key
        # material — so the output is safe to log.
        Logger.error(
          "[LeafCertificateMinter] openssl #{step} exited #{status}: #{String.trim(output)}"
        )

        {:error, {:openssl_failed, step, status}}
    end
  catch
    :exit, reason ->
      Logger.error("[LeafCertificateMinter] openssl #{step} could not run: #{inspect(reason)}")
      {:error, {:openssl_unavailable, step}}
  end

  # 128-bit positive serial, matching CertificateManager's scheme.
  defp random_serial do
    <<first, rest::binary>> = :crypto.strong_rand_bytes(16)

    (<<Bitwise.band(first, 0x7F)>> <> rest)
    |> Base.encode16(case: :upper)
    |> then(&("0x" <> &1))
  end

  ## Temp-dir plumbing ------------------------------------------------------

  defp in_temp_dir(fun) do
    dir =
      Path.join([
        System.tmp_dir!(),
        "alternera-proxy-leaf-mint",
        Ash.UUID.generate()
      ])

    # Restrict the work dir to the owner (0700) BEFORE writing any key material
    # into it. Files written by openssl / File.write briefly carry the process
    # umask (commonly 0644) between write and their own chmod; a 0700 dir means
    # no other local user can traverse into it during that window regardless of
    # per-file mode. Fail CLOSED if the lockdown can't be applied — proceeding
    # would defeat the protection the chmod exists for.
    case File.mkdir_p(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok ->
            try do
              fun.(dir)
            after
              File.rm_rf(dir)
            end

          {:error, reason} ->
            File.rm_rf(dir)

            Logger.error(
              "[LeafCertificateMinter] could not lock work directory #{dir} (0700): " <>
                "#{inspect(reason)} — refusing to mint"
            )

            {:error, {:tmp_dir_failed, reason}}
        end

      {:error, reason} ->
        Logger.error(
          "[LeafCertificateMinter] could not create work directory #{dir}: #{inspect(reason)}"
        )

        {:error, {:tmp_dir_failed, reason}}
    end
  end

  # Key material must never be group/world readable, even transiently.
  defp write_secret(path, contents) do
    with :ok <- File.write(path, contents) do
      File.chmod(path, 0o600)
    end
  end
end
