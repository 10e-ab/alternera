defmodule AlterneraProxy.SSL.EndpointCertificateProvisioner do
  @moduledoc """
  Generates and activates the secure forward-proxy listener's endpoint TLS
  identity (feature 029, amendment 4) — the certificate `port 8888`
  presents to inbound clients, today provisioned by the operator via
  `SECURE_INGRESS_CERTFILE`/`SECURE_INGRESS_KEYFILE`.

  `AlterneraProxy.SSL.TenantCaProvisioner` shape, adapted for an
  installation-wide (no tenant) resource:

    * `ensure_provisioned/1` — no-op if an active row already exists,
      otherwise generate + persist + activate + materialize. Called from
      the boot task (`AlterneraProxy.Application`) and safe to call headless
      (e.g. from an `iex` session or a future admin action).
    * `generate_and_persist/1` — generate a self-signed leaf + persist an
      **inactive** row. Does not touch which certificate the listener is
      currently presenting.
    * `activate/1` — flips a persisted row active (deactivating any other
      active row, enforced by
      `AlterneraProxy.SSL.Changes.DeactivateOtherEndpointCertificates` on the
      resource's `:activate` action) and materializes it to disk.
    * `materialize/1` / `materialized_paths/0` — disk cache of the DB row.
      `materialized_paths/0` rewrites this node's files whenever they are
      missing or are not the active row's material; the boot task and
      `AlterneraProxy.SSL.EndpointCertificateReconciler` call it, which is
      how a certificate rotated on one node reaches the others.
      `local_paths_if_materialized/0` is the database-free variant
      `AlterneraProxy.Proxy.SecureIngress` (T045) uses per connection to
      find the cert/key files when no `SECURE_INGRESS_CERTFILE`/`KEYFILE`
      env pair is configured.
    * `regenerate/1` — mint a brand new certificate, activate it (old row
      stays on disk/DB but inactive).

  ## Certificate material

  Self-signed RSA leaf via the `x509` package (same library as
  `AlterneraProxy.SSL.ProxyClientCertGenerator` — see that module's
  moduledoc for the pre-built-`RDNSequence` gotcha this also relies on).
  CN is the first configured hostname; every hostname becomes a
  `subjectAltName` DNS entry. Unlike `ProxyClientCertGenerator` (client
  auth, CN only), this is a **server** leaf serving multiple hostnames, so
  SANs are required — most TLS clients ignore the CN once a SAN extension
  is present.

  ## Encryption

  `key_pem_encrypted` is encrypted with `AlterneraProxy.Vault` directly
  (Cloak AES-GCM) — the same approach as `AlterneraProxy.SSL.ServerCertificate`,
  NOT `TenantCertificate`'s tenant-keyed `CertificateHelper` envelope, since
  there is no tenant id here to derive a per-row key from.

  ## Disk materialization

  Written under the same storage base directory
  `AlterneraProxy.SSL.CertificateManager` uses
  (`Application.get_env(:alternera_proxy, :storage_paths, [])[:ca_cert_file]`,
  dirname'd), in an `endpoint/` subdirectory: `endpoint/endpoint.pem` +
  `endpoint/endpoint-key.pem` (key `chmod 0o600`). Every `{:error, _}` is
  logged; key material is never logged.
  """

  require Logger

  alias AlterneraProxy.SSL.EndpointCertificate
  alias AlterneraProxy.SSL.X509, as: X509Helper
  alias X509.Certificate
  alias X509.Certificate.Extension
  alias X509.PrivateKey
  alias X509.RDNSequence

  # One year. Public CAs and the TLS scanners grade anything over 398 days
  # as excessive (testssl `cert_extlifeSpan`), and the 3650 this used to be
  # was the last real red on `testssl-ingress`. Only NEWLY minted endpoint
  # certificates get this — an already-persisted one keeps its own validity
  # until it is rotated.
  @default_validity_days 365

  # How long before expiry a self-provisioned endpoint certificate is renewed.
  # Nothing else renews it: the validity above is a year, `activate/1` is only
  # reached from provisioning, and the expiry checker and the boot log merely
  # WARN — and the boot warning tells the operator to rotate
  # SECURE_INGRESS_CERTFILE/KEYFILE, which is not how this certificate is
  # supplied. Without a renewal window every installation would serve an
  # expired endpoint certificate one year in.
  @renewal_window_days 30
  @default_key_size 2048
  @organization "AlterneraProxy"
  @cert_filename "endpoint.pem"
  @key_filename "endpoint-key.pem"

  @pdict_storage_dir_key :endpoint_certificate_storage_dir

  @type materialized_paths :: %{certfile: String.t(), keyfile: String.t()}

  ## ── Provisioning ──────────────────────────────────────────────────────

  @doc """
  How many days before expiry a self-provisioned endpoint certificate is
  renewed. Exposed so operator-facing messages quote the real number.
  """
  @spec renewal_window_days() :: pos_integer()
  def renewal_window_days, do: @renewal_window_days

  @doc """
  Ensures an active endpoint certificate exists, generating and activating
  one if not. Returns `{:ok, cert}`, `{:ok, :already_active}`, or
  `{:error, reason}` (logged). Safe to call repeatedly (idempotent) and
  headless — the boot task ignores the return value.
  """
  @spec ensure_provisioned(keyword()) ::
          {:ok, struct()} | {:ok, :already_active} | {:error, term()}
  def ensure_provisioned(opts \\ []) do
    if active_certificate_current?() do
      {:ok, :already_active}
    else
      # Renewal (an active-but-lapsing row exists) keeps the existing
      # keypair: the operator docs point clients at pinning the endpoint
      # identity, and silently minting a new key would break every
      # pinned client fleet-wide at once. Public-key pins survive the
      # reissue; clients pinning the certificate FILE still must
      # re-download it (the validity window changes) — the renewal
      # warning in `active_certificate_current?/0` says so.
      opts = with_renewal_key(opts)

      with {:ok, cert} <- generate_and_persist(opts),
           {:ok, activated} <- activate(cert) do
        Logger.info(
          "[EndpointCertificateProvisioner] Provisioned active endpoint certificate #{activated.id} " <>
            "for hostnames #{inspect(activated.hostnames)}"
        )

        {:ok, activated}
      else
        {:error, reason} = error ->
          Logger.error(
            "[EndpointCertificateProvisioner] Failed to provision endpoint certificate: #{inspect(reason)}"
          )

          error
      end
    end
  end

  @doc """
  Generates a self-signed endpoint leaf and persists it as an **inactive**
  `EndpointCertificate` row. Does NOT activate it and does NOT touch disk.

  Options: `:hostnames` (default: `Application.get_env(:alternera_proxy,
  :secure_ingress)[:hostnames] || ["localhost"]`), `:validity_days`
  (default #{@default_validity_days}), `:key_size` (default
  #{@default_key_size}).
  """
  @spec generate_and_persist(keyword()) :: {:ok, struct()} | {:error, term()}
  def generate_and_persist(opts \\ []) do
    hostnames = opts |> Keyword.get(:hostnames) |> normalize_hostnames()
    validity_days = Keyword.get(opts, :validity_days, @default_validity_days)
    key_size = Keyword.get(opts, :key_size, @default_key_size)

    [common_name | _] = hostnames

    private_key =
      case Keyword.get(opts, :private_key_pem) do
        nil ->
          PrivateKey.new_rsa(key_size)

        pem ->
          case PrivateKey.from_pem(pem) do
            {:ok, key} ->
              key

            {:error, reason} ->
              Logger.warning(
                "[EndpointCertificateProvisioner] could not reuse the active certificate's " <>
                  "private key (#{inspect(reason)}) — generating a new keypair; " <>
                  "public-key-pinned clients must re-pin"
              )

              PrivateKey.new_rsa(key_size)
          end
      end

    # `Certificate.self_signed/3` only accepts a string or an already-built
    # `{:rdnSequence, ...}` tuple — NOT a raw attribute list — see
    # ProxyClientCertGenerator for the same gotcha.
    subject_rdn = RDNSequence.new([{"CN", common_name}, {"O", @organization}], :otp)

    certificate =
      Certificate.self_signed(private_key, subject_rdn,
        validity: validity_days,
        extensions: [subject_alt_name: Extension.subject_alt_name(hostnames)]
      )

    cert_pem = Certificate.to_pem(certificate)
    key_pem = PrivateKey.to_pem(private_key)

    persist_generated(cert_pem, key_pem, hostnames)
  end

  defp persist_generated(cert_pem, key_pem, hostnames) do
    with [der] <- X509Helper.certificate_ders(cert_pem),
         {:ok, otp_cert} <- X509Helper.decode_otp_certificate(der),
         {:ok, valid_from, valid_until} <- X509Helper.validity_window(otp_cert) do
      EndpointCertificate.create(
        %{
          cert_pem: cert_pem,
          key_pem_encrypted: AlterneraProxy.Vault.encrypt!(key_pem),
          subject: X509Helper.subject_string(otp_cert),
          fingerprint_sha256: X509Helper.fingerprint(der),
          hostnames: hostnames,
          valid_from: valid_from,
          valid_until: valid_until
        },
        actor: system_actor()
      )
    else
      other ->
        Logger.error(
          "[EndpointCertificateProvisioner] generated certificate failed to parse back: #{inspect(other)}"
        )

        {:error, :generation_failed}
    end
  end

  @doc """
  Activates a persisted certificate (deactivating any other active row —
  see `AlterneraProxy.SSL.Changes.DeactivateOtherEndpointCertificates`) and
  materializes it to disk.

  The DB `active` flag is the source of truth; the disk write is a
  best-effort cache — a materialization failure is logged, not fatal
  (`AlterneraProxy.SSL.EndpointCertificateReconciler` retries it through
  `materialized_paths/0`). Only THIS node's files are written here; the
  other nodes pick the row up from their own reconciler.
  """
  @spec activate(struct()) :: {:ok, struct()} | {:error, term()}
  def activate(%EndpointCertificate{} = cert) do
    case EndpointCertificate.activate(cert, actor: system_actor()) do
      {:ok, activated} ->
        case materialize(activated) do
          :ok ->
            {:ok, activated}

          {:error, reason} ->
            Logger.error(
              "[EndpointCertificateProvisioner] endpoint certificate #{activated.id} active but " <>
                "disk materialization failed (the reconciler retries): #{inspect(reason)}"
            )

            {:ok, activated}
        end

      {:error, reason} = error ->
        Logger.error(
          "[EndpointCertificateProvisioner] failed to activate endpoint certificate #{cert.id}: " <>
            "#{inspect(reason)}"
        )

        error
    end
  end

  @doc """
  Generates a brand new certificate and activates it (deactivating the
  previously-active one, which is kept — inactive — in the DB and on disk).
  """
  @spec regenerate(keyword()) :: {:ok, struct()} | {:error, term()}
  def regenerate(opts \\ []) do
    with {:ok, cert} <- generate_and_persist(opts),
         {:ok, activated} <- activate(cert) do
      {:ok, activated}
    else
      {:error, reason} = error ->
        Logger.error("[EndpointCertificateProvisioner] regenerate failed: #{inspect(reason)}")
        error
    end
  end

  ## ── Disk materialization ─────────────────────────────────────────────

  @doc """
  Writes `cert.cert_pem` and the decrypted `cert.key_pem_encrypted` to
  `<storage base>/endpoint/#{@cert_filename}` /
  `#{@key_filename}` (key `chmod 0o600`). Returns `:ok` or `{:error, reason}`
  (logged by the caller when non-fatal — this function only logs decrypt
  failures, never key material).
  """
  @spec materialize(struct()) :: :ok | {:error, term()}
  def materialize(%EndpointCertificate{} = cert) do
    case AlterneraProxy.Vault.safe_decrypt(cert.key_pem_encrypted) do
      {:ok, key_pem} ->
        dir = endpoint_dir()
        File.mkdir_p!(dir)
        # 0700 on the DIRECTORY, before anything is written into it.
        # `File.write!/2` creates a new file with the process umask (commonly
        # 0644), so chmod'ing only the key file afterwards leaves a window in
        # which the installation's endpoint private key — the identity every
        # tenant's clients pin — is readable by any local account. Narrowing
        # the directory first closes that window; the per-file 0600 below is
        # then defence in depth. Same reasoning (and same fix) as
        # `AlterneraProxy.ReverseProxy.SiteCache` and
        # `AlterneraProxy.SSL.LeafCertificateMinter`.
        File.chmod!(dir, 0o700)
        write_atomic!(certfile_path(), cert.cert_pem, 0o644)
        write_atomic!(keyfile_path(), key_pem, 0o600)
        # `:ssl` caches the PEM files a listener names and only looks at
        # their mtime on its own schedule (`ssl_pem_cache_clean`, two minutes
        # by default), so without this the listener goes on presenting the
        # certificate that was just replaced for up to that long. Dropping
        # the cache costs every cached PEM file on this node one re-read.
        :ssl.clear_pem_cache()
        :ok

      {:error, reason} ->
        Logger.error(
          "[EndpointCertificateProvisioner] could not decrypt endpoint certificate " <>
            "#{cert.id} key for materialization: #{inspect(reason)}"
        )

        {:error, reason}
    end
  rescue
    e ->
      Logger.error(
        "[EndpointCertificateProvisioner] materialize raised for endpoint certificate " <>
          "#{cert.id}: #{inspect(e)}"
      )

      {:error, {:exception, e}}
  end

  @doc """
  `%{certfile:, keyfile:}` for the ACTIVE endpoint certificate, with this
  node's files brought in line with the row first, or `nil` when there is
  no active row or materialization fails.

  The files are rewritten when either is missing (fresh checkout, wiped
  storage dir) AND when either holds something other than the active row's
  material. The second case is the multi-node one: `regenerate/1` and the
  automatic renewal run on ONE node, so every other node is left with a
  complete, readable pair that is simply no longer the active certificate.
  Checking only for existence would return that pair unchanged, on every
  boot, until the old certificate expired.

  Called by the boot task and by
  `AlterneraProxy.SSL.EndpointCertificateReconciler`, never per connection —
  it reads the database and decrypts the key. The accept path uses
  `local_paths_if_materialized/0`.
  """
  @spec materialized_paths() :: materialized_paths() | nil
  def materialized_paths do
    case get_active() do
      {:ok, %EndpointCertificate{} = cert} ->
        reconcile_files(cert)

      :no_active_certificate ->
        nil

      {:error, reason} ->
        Logger.error(
          "[EndpointCertificate] could not read the active endpoint certificate: " <>
            "#{inspect(reason)} — treating it as absent, so TLS on the proxy port stays off"
        )

        nil
    end
  end

  defp reconcile_files(%EndpointCertificate{} = cert) do
    paths = %{certfile: certfile_path(), keyfile: keyfile_path()}

    case files_state(cert, paths) do
      :current ->
        paths

      {:error, reason} ->
        # The key cannot be decrypted, so there is nothing to compare the
        # key file with and nothing to write. Whatever is on disk stays.
        Logger.error(
          "[EndpointCertificateProvisioner] could not decrypt endpoint certificate " <>
            "#{cert.id} key to check this node's files against it: #{inspect(reason)}"
        )

        nil

      state when state in [:missing, :stale] ->
        if state == :stale do
          Logger.warning(
            "[EndpointCertificateProvisioner] this node's endpoint certificate files do not " <>
              "match the active certificate #{cert.id} (rotated or renewed on another node, " <>
              "or modified on disk) — rewriting them"
          )
        end

        case materialize(cert) do
          :ok ->
            paths

          # `materialize/1` logged the reason.
          {:error, _reason} ->
            nil
        end
    end
  end

  # Both files are compared, byte for byte, not just the certificate. A
  # renewal keeps the keypair but `regenerate/1` does not, and the two files
  # are renamed into place one after the other — so a crash between the two
  # renames, or two writers interleaving, leaves a certificate from one row
  # beside a key from another. `SecureIngress` refuses every TLS connection
  # on such a pair, and only a key comparison notices it.
  defp files_state(%EndpointCertificate{} = cert, paths) do
    case {File.read(paths.certfile), File.read(paths.keyfile)} do
      {{:ok, cert_on_disk}, {:ok, key_on_disk}} ->
        case AlterneraProxy.Vault.safe_decrypt(cert.key_pem_encrypted) do
          {:ok, key_pem} ->
            if cert_on_disk == cert.cert_pem and key_on_disk == key_pem,
              do: :current,
              else: :stale

          {:error, reason} ->
            {:error, reason}
        end

      # Unreadable counts as missing: `materialize/1` either repairs it or
      # fails with the precise reason.
      _ ->
        :missing
    end
  end

  @doc """
  The materialized file paths IF both files already exist on this node —
  a pure filesystem check, NO database read.

  This is the per-connection variant for `SecureIngress.cert_paths/0`: the
  TLS accept path must stay DB-free (the `ProxyClientCertStore` hot-path
  rule). Boot-time callers wanting the re-materialize-from-DB behavior use
  `materialized_paths/0` instead.
  """
  @spec local_paths_if_materialized() :: materialized_paths() | nil
  def local_paths_if_materialized do
    paths = %{certfile: certfile_path(), keyfile: keyfile_path()}

    if File.exists?(paths.certfile) and File.exists?(paths.keyfile) do
      paths
    else
      nil
    end
  end

  # Write through a temp file in the SAME directory, then rename. Two reasons:
  #
  #   * Crash safety. An in-place rewrite of a cert/key pair can be torn by a
  #     crash, a full disk, or a concurrent reader, leaving a truncated file
  #     the listener then refuses to serve TLS with. `rename/2` is atomic
  #     within a filesystem, so a reader sees either the old file or the new
  #     one, never half of either.
  #
  #   * Rotation must be DETECTABLE. `SecureIngress` memoises its endpoint-cert
  #     validation against a stamp of these files, and inode is the only part
  #     of that stamp a rewrite cannot accidentally reproduce: an in-place
  #     write keeps the inode, and a replacement that happens to be the same
  #     size within the same second (mtime has one-second granularity) is
  #     otherwise indistinguishable from the file it replaced. A rename always
  #     yields a new inode.
  #
  # The mode is applied to the temp file BEFORE the rename, so the live path
  # is never observable with the wrong permissions.
  #
  # The temp name is UNIQUE PER CALL, not a fixed `<path>.tmp`. A shared name
  # is only safe while exactly one process can be materializing, and several
  # can: the boot Task in `AlterneraProxy.Application`, the periodic
  # `EndpointCertificateReconciler`, the renewal in `CertificateExpiryChecker`
  # and the headless entry points `activate/1` and `regenerate/1` (an iex
  # session, "a future admin action"). With a shared name two of them would
  # interleave: A's `File.write!/2` still flushing
  # when B's `File.rename!/2` publishes the same temp file, and
  # `endpoint-key.pem` becomes a truncated PEM. `SecureIngress` then finds
  # both files present, fails to decode the key, and refuses every TLS
  # connection on the proxy port until someone rewrites it. A unique name
  # costs nothing and the rename stays just as atomic.
  #
  # What unique names do not prevent is two writers holding DIFFERENT rows
  # renaming alternately, which leaves one row's certificate beside the
  # other's key. `materialized_paths/0` compares both files for that reason,
  # and the reconciler's next pass repairs it.
  defp write_atomic!(path, contents, mode) do
    tmp = "#{path}.#{:erlang.unique_integer([:positive])}.tmp"

    try do
      File.write!(tmp, contents)
      File.chmod!(tmp, mode)
      File.rename!(tmp, path)
    rescue
      e ->
        # Unique names do not get overwritten by the next attempt the way a
        # fixed one did, so a failed write must remove its own leftovers —
        # otherwise a flapping disk slowly fills the directory with partial
        # copies of the private key.
        _ = File.rm(tmp)
        reraise e, __STACKTRACE__
    end
  end

  @doc false
  # Test-only: scope materialize/1 and materialized_paths/0 to a temp dir for
  # the CALLING process, mirroring CertificateManager.start_test_instance/1's
  # process-dictionary isolation (this module has no GenServer of its own to
  # hold instance state).
  @spec put_test_storage_dir(String.t()) :: term()
  def put_test_storage_dir(dir) when is_binary(dir), do: Process.put(@pdict_storage_dir_key, dir)

  defp endpoint_dir, do: Path.join(ssl_base_dir(), "endpoint")
  defp certfile_path, do: Path.join(endpoint_dir(), @cert_filename)
  defp keyfile_path, do: Path.join(endpoint_dir(), @key_filename)

  defp ssl_base_dir do
    case Process.get(@pdict_storage_dir_key) do
      nil ->
        :alternera_proxy
        |> Application.get_env(:storage_paths, [])
        |> Keyword.get(:ca_cert_file, "priv/ssl/ca-cert.pem")
        |> Path.dirname()

      dir ->
        dir
    end
  end

  ## ── Helpers ──────────────────────────────────────────────────────────

  # `get_active/0` is a `get? true` read, so "no active row" arrives as a
  # NotFound error — the expected empty state, not a failure. Separate the
  # two here so callers can log a genuine read failure instead of silently
  # treating a DB outage as "there is no certificate".
  defp get_active do
    case EndpointCertificate.get_active(actor: system_actor()) do
      {:ok, %EndpointCertificate{} = cert} ->
        {:ok, cert}

      {:ok, nil} ->
        :no_active_certificate

      {:error, error} ->
        if not_found?(error), do: :no_active_certificate, else: {:error, error}
    end
  end

  # A `get? true` read reports the empty state as NotFound, wrapped in an
  # Ash.Error.Invalid alongside any sibling errors — match on a NotFound
  # being present rather than on one exact shape.
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_), do: false

  # True when an active certificate exists AND is not about to lapse. A
  # certificate inside `@renewal_window_days` (or already expired) reads as
  # "not current", so `ensure_provisioned/1` mints and activates a replacement
  # — `activate/1` deactivates the old row and rewrites the materialized files
  # on this node, which the listener's per-connection inode/size/mtime check
  # picks up without a restart. Every other node rewrites its own files from
  # `EndpointCertificateReconciler`.
  defp active_certificate_current? do
    case get_active() do
      {:ok, %EndpointCertificate{} = cert} ->
        days_left = DateTime.diff(cert.valid_until, DateTime.utc_now(), :day)

        if days_left <= @renewal_window_days do
          Logger.warning(
            "[EndpointCertificateProvisioner] active endpoint certificate #{cert.id} expires in " <>
              "#{days_left} day(s) (#{cert.valid_until}) — renewing with the SAME keypair: " <>
              "public-key pins (curl --pinnedpubkey) keep working, but clients pinning the " <>
              "certificate file (curl --proxy-cacert) must re-download the endpoint PEM"
          )

          false
        else
          true
        end

      :no_active_certificate ->
        false

      {:error, reason} ->
        # Fail-closed on the QUESTION, not the answer: reporting "no
        # certificate" here would trigger a redundant re-provision on top of
        # a certificate that may well exist.
        Logger.error(
          "[EndpointCertificate] could not determine whether an active endpoint certificate " <>
            "exists: #{inspect(reason)} — skipping provisioning this cycle"
        )

        true
    end
  end

  # Decrypted key PEM of the active row, for a renewal to reuse. Falls
  # through to a fresh keypair on first provisioning (no active row) or when
  # the stored key cannot be decrypted. Never logs key material.
  defp with_renewal_key(opts) do
    with nil <- Keyword.get(opts, :private_key_pem),
         {:ok, cert} <- get_active(),
         {:ok, key_pem} <- AlterneraProxy.Vault.safe_decrypt(cert.key_pem_encrypted) do
      Keyword.put(opts, :private_key_pem, key_pem)
    else
      _ -> opts
    end
  end

  defp normalize_hostnames(nil), do: default_hostnames()
  defp normalize_hostnames([]), do: default_hostnames()

  defp normalize_hostnames(hostnames) when is_list(hostnames) do
    case Enum.filter(hostnames, &(is_binary(&1) and String.trim(&1) != "")) do
      [] -> default_hostnames()
      valid -> valid
    end
  end

  defp normalize_hostnames(_other), do: default_hostnames()

  defp default_hostnames do
    :alternera_proxy
    |> Application.get_env(:secure_ingress, [])
    |> Keyword.get(:hostnames, ["localhost"])
    |> case do
      list when is_list(list) and list != [] -> list
      _other -> ["localhost"]
    end
  end

  defp system_actor, do: AlterneraProxy.SystemActor.new()
end
