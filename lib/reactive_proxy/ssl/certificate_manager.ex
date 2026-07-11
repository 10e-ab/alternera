defmodule ReactiveProxy.SSL.CertificateManager do
  @moduledoc """
  Manages SSL certificates for MITM proxy functionality.
  Generates a root CA certificate and dynamically creates domain-specific certificates.
  Includes in-memory caching to avoid repeated disk reads.
  """

  require Logger
  use GenServer
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.CertificateHelper
  alias ReactiveProxy.SSL.TenantCertificate

  # Storage path helper functions
  defp storage_paths do
    Application.get_env(:reactive_proxy, :storage_paths, [])
  end

  defp ca_key_file do
    Path.join(
      Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem"),
      "ca-key.pem"
    )
  end

  defp ca_cert_file do
    storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem"
  end

  defp certs_dir do
    storage_paths()[:ssl_certs_dir] || "priv/ssl/certs"
  end

  defp serial_file do
    storage_paths()[:ca_serial_file] || "priv/ssl/ca-cert.srl"
  end

  defp serial_backup_file do
    storage_paths()[:ca_serial_backup_file] || "priv/ssl/ca-cert.srl.backup"
  end

  # Certificate validity in days
  # 10 years
  @ca_validity_days 3650
  # 1 year
  @cert_validity_days 365

  # ETS table for concurrent cert path lookups
  @cert_cache_table :ssl_cert_path_cache

  # GenServer state
  defmodule State do
    @moduledoc false
    defstruct [:ca_key, :ca_cert, :generation_lock]
  end

  @doc """
  Start the certificate manager GenServer
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Initialize the certificate manager by ensuring CA certificate exists
  """
  @impl true
  def init(_opts) do
    # Create ETS table for concurrent cert path lookups
    # Using :set for unique keys, :public for access from any process,
    # :named_table for global access, :read_concurrency for fast concurrent reads
    :ets.new(@cert_cache_table, [
      :set,
      :public,
      :named_table,
      {:read_concurrency, true}
    ])

    # Ensure SSL directories exist
    ssl_dir = Path.dirname(ca_cert_file())
    File.mkdir_p!(ssl_dir)
    File.mkdir_p!(certs_dir())

    # Validate and repair serial file if needed
    validate_and_repair_serial_file()

    # Generate CA certificate if it doesn't exist
    if not File.exists?(ca_cert_file()) or not File.exists?(ca_key_file()) do
      Logger.info("Generating new proxy CA certificate...")
      generate_ca_certificate()
    else
      Logger.info("Using existing proxy CA certificate")
    end

    {ca_key, ca_cert} = load_ca_certificate()

    {:ok,
     %State{
       ca_key: ca_key,
       ca_cert: ca_cert,
       generation_lock: :atomics.new(1, [])
     }}
  end

  @doc """
  Initialize the certificate manager (backward compatibility)
  """
  def init do
    # Start the GenServer if not already started
    case GenServer.whereis(__MODULE__) do
      nil ->
        {:ok, _pid} = start_link()
        :ok

      _pid ->
        :ok
    end
  end

  @doc """
  Generate or retrieve a certificate for the given hostname
  Uses wildcard certificates for subdomains to reduce certificate count
  Includes in-memory caching to avoid repeated disk reads
  """
  def get_certificate_for_domain(hostname, tenant_id \\ nil) do
    start = System.monotonic_time(:microsecond)
    cache_key = {hostname, tenant_id}

    # Fast path: check ETS cache first (concurrent, no GenServer)
    # Trust the cache - files won't disappear during normal operation
    # If SSL handshake fails due to missing file, the error handling will recover
    {result, ets_hit} =
      case :ets.lookup(@cert_cache_table, cache_key) do
        [{^cache_key, cert_file, key_file}] ->
          # Cache hit - return immediately without file system checks
          {{:ok, cert_file, key_file}, true}

        [] ->
          # Cache miss - use GenServer for coordinated generation
          {generate_and_cache_cert(hostname, tenant_id, cache_key), false}
      end

    duration = System.monotonic_time(:microsecond) - start

    :telemetry.execute(
      [:reactive_proxy, :ssl, :cert_lookup],
      %{duration: duration},
      %{
        hostname: hostname,
        tenant_id: tenant_id,
        ets_hit: ets_hit,
        success: match?({:ok, _, _}, result)
      }
    )

    result
  end

  @doc """
  Clear the ETS certificate cache. Useful when certificates are regenerated.
  """
  def clear_cache do
    :ets.delete_all_objects(@cert_cache_table)
    :ok
  end

  @doc """
  Invalidate the ETS cache entries pointing at a specific leaf cert file, so the
  next lookup regenerates instead of serving a cached-but-broken path. Called
  when a TLS handshake fails with a cert-file error (e.g. `:no_certs` from a
  0-byte `.pem`): the ETS fast path trusts the cache and never re-checks the
  file, so without this a corrupt cert would fail every handshake until restart.
  """
  @spec invalidate_cert_file(String.t()) :: :ok
  def invalidate_cert_file(cert_file) when is_binary(cert_file) do
    case :ets.whereis(@cert_cache_table) do
      :undefined -> :ok
      _ -> :ets.match_delete(@cert_cache_table, {:_, cert_file, :_})
    end

    :ok
  end

  @doc """
  Get cache statistics.
  """
  def cache_stats do
    %{
      size: :ets.info(@cert_cache_table, :size),
      memory: :ets.info(@cert_cache_table, :memory)
    }
  end

  defp generate_and_cache_cert(hostname, tenant_id, cache_key) do
    result = GenServer.call(__MODULE__, {:get_certificate, hostname, tenant_id}, 30_000)

    # Cache successful results in ETS for future fast lookups
    case result do
      {:ok, cert_file, key_file} ->
        :ets.insert(@cert_cache_table, {cache_key, cert_file, key_file})
        result

      error ->
        error
    end
  end

  @invalid_hostname_chars ["/", "\\", ":", "?", "\"", "<", ">", "|"]

  # GenServer callback for certificate retrieval
  @impl true
  def handle_call({:get_certificate, hostname, tenant_id}, _from, state)
      when is_binary(hostname) and hostname != "" do
    if valid_hostname?(hostname) do
      result = get_or_generate_certificate(hostname, tenant_id, state)
      {:reply, result, state}
    else
      {:reply, {:error, :invalid_hostname}, state}
    end
  end

  # Handle invalid hostname inputs (empty string, nil, etc. that don't match the guard)
  def handle_call({:get_certificate, _hostname, _tenant_id}, _from, state) do
    {:reply, {:error, :invalid_hostname}, state}
  end

  # Generate a domain certificate using a specific CA certificate (not necessarily active)
  def handle_call({:get_certificate_for_cert, hostname, tenant_id, cert_id}, _from, state)
      when is_binary(hostname) and hostname != "" do
    if valid_hostname?(hostname) do
      result = get_or_generate_certificate_for_cert(hostname, tenant_id, cert_id, state)
      {:reply, result, state}
    else
      {:reply, {:error, :invalid_hostname}, state}
    end
  end

  def handle_call({:get_certificate_for_cert, _hostname, _tenant_id, _cert_id}, _from, state) do
    {:reply, {:error, :invalid_hostname}, state}
  end

  defp valid_hostname?(hostname) do
    if String.starts_with?(hostname, "*.") do
      rest = String.slice(hostname, 2..-1//1)
      not String.contains?(rest, @invalid_hostname_chars ++ ["*"])
    else
      not String.contains?(hostname, @invalid_hostname_chars ++ ["*"])
    end
  end

  defp get_or_generate_certificate(hostname, tenant_id, state) do
    cert_name = get_cert_name_for_host(hostname)
    cert_dir = determine_cert_directory(tenant_id)
    File.mkdir_p!(cert_dir)

    safe_cert_name = sanitize_filename(cert_name)
    cert_file = Path.join(cert_dir, "#{safe_cert_name}.pem")
    key_file = Path.join(cert_dir, "#{safe_cert_name}-key.pem")

    if usable_cert_cache?(cert_file, key_file) do
      {:ok, cert_file, key_file}
    else
      generate_certificate_files(hostname, safe_cert_name, tenant_id, state)
    end
  end

  # A cached leaf cert is only usable if BOTH files exist AND the cert file
  # actually contains a certificate. A failed signing (e.g. the wedged serial
  # incident) could leave a 0-byte `.pem` behind; `File.exists?` alone would
  # then return that empty file as a cache hit and every TLS handshake would
  # fail with `{:certfile, _, :no_certs}`. Re-checking content forces a
  # regeneration of the corrupt file instead.
  defp usable_cert_cache?(cert_file, key_file) do
    File.exists?(key_file) and file_non_empty?(key_file) and
      cert_file_has_certificate?(cert_file)
  end

  defp file_non_empty?(path) do
    match?({:ok, %{size: size}} when size > 0, File.stat(path))
  end

  defp cert_file_has_certificate?(path) do
    case File.read(path) do
      {:ok, content} -> String.contains?(content, "BEGIN CERTIFICATE")
      _ -> false
    end
  end

  defp determine_cert_directory(nil), do: certs_dir()

  defp determine_cert_directory(tenant_id) do
    case Settings.get_active_certificate_id(tenant_id) do
      :no_active_cert -> certs_dir()
      nil -> certs_dir()
      cert_id -> build_tenant_cert_directory(tenant_id, cert_id)
    end
  end

  defp build_tenant_cert_directory(tenant_id, cert_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    Path.join([ssl_base_dir, "tenants", tenant_id, "certificates", "cert-#{cert_id}", "domains"])
  end

  defp get_or_generate_certificate_for_cert(hostname, tenant_id, cert_id, _state) do
    cert_name = get_cert_name_for_host(hostname)
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)
    File.mkdir_p!(cert_dir)

    safe_cert_name = sanitize_filename(cert_name)
    cert_file = Path.join(cert_dir, "#{safe_cert_name}.pem")
    key_file = Path.join(cert_dir, "#{safe_cert_name}-key.pem")

    if usable_cert_cache?(cert_file, key_file) do
      {:ok, cert_file, key_file}
    else
      # Build CA paths directly from cert_id
      ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

      ca_dir =
        Path.join([ssl_base_dir, "tenants", tenant_id, "certificates", "cert-#{cert_id}"])

      ca_cert_path = Path.join(ca_dir, "ca.pem")
      ca_key_path = Path.join(ca_dir, "ca-key.pem")

      # Write CA files on demand if they don't exist (cert may not be activated yet)
      if not (File.exists?(ca_cert_path) and File.exists?(ca_key_path)) do
        ensure_ca_files_on_disk(ca_dir, ca_cert_path, ca_key_path, cert_id, tenant_id)
      end

      if File.exists?(ca_cert_path) and File.exists?(ca_key_path) do
        try do
          san_entries = build_san_entries(safe_cert_name, hostname)
          cn = build_cn(safe_cert_name, hostname)

          key_file_out = Path.join(cert_dir, "#{safe_cert_name}-key.pem")
          cert_file_out = Path.join(cert_dir, "#{safe_cert_name}.pem")
          csr_file = Path.join(cert_dir, "#{safe_cert_name}.csr")
          config_file = Path.join(cert_dir, "#{safe_cert_name}.conf")

          write_cert_config(config_file, san_entries)
          generate_private_key(key_file_out)
          generate_csr(key_file_out, csr_file, cn)

          serial_file_path = Path.join(ca_dir, "ca-cert.srl")
          ensure_serial_file_exists(serial_file_path)

          sign_certificate(
            csr_file,
            ca_cert_path,
            ca_key_path,
            cert_file_out,
            config_file,
            serial_file_path
          )

          File.rm(csr_file)
          File.rm(config_file)

          {:ok, cert_file_out, key_file_out}
        rescue
          e ->
            Logger.error("Failed to generate domain certificate for #{hostname}: #{inspect(e)}")

            {:error, {:generation_failed, e}}
        end
      else
        {:error, :ca_files_not_found}
      end
    end
  end

  defp ensure_ca_files_on_disk(ca_dir, ca_cert_path, ca_key_path, cert_id, tenant_id) do
    case TenantCertificate.get_by_id(%{id: cert_id},
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        File.mkdir_p!(ca_dir)
        File.write!(ca_cert_path, tenant_cert.ca_cert_pem)

        case CertificateHelper.decrypt_private_key(
               tenant_cert.ca_key_pem_encrypted,
               tenant_id
             ) do
          {:ok, decrypted_key} ->
            File.write!(ca_key_path, decrypted_key)
            File.chmod!(ca_key_path, 0o600)

            serial_file = Path.join(ca_dir, "ca-cert.srl")

            if not File.exists?(serial_file) do
              File.write!(serial_file, "01\n")
            end

            :ok

          {:error, reason} ->
            Logger.error("Failed to decrypt CA key for cert #{cert_id}: #{inspect(reason)}")
            :error
        end

      _ ->
        Logger.error("CA certificate #{cert_id} not found in database")
        :error
    end
  rescue
    e ->
      Logger.error("Failed to write CA files for cert #{cert_id}: #{inspect(e)}")
      :error
  end

  defp generate_certificate_files(hostname, safe_cert_name, tenant_id, state) do
    case generate_domain_certificate_for_name(hostname, safe_cert_name, tenant_id, state) do
      {:ok, {_private_key, _cert_der, cert_path, key_path}} -> {:ok, cert_path, key_path}
      error -> error
    end
  end

  @impl true
  def handle_info({:cleanup_temp_files, files}, state) do
    Enum.each(files, fn file ->
      case File.rm(file) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to cleanup temp file #{file}: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  # Removed load_and_cache_certificate function - no longer caching certificate data

  @doc """
  Get the CA certificate content for client installation
  """
  def get_ca_certificate do
    case File.read(ca_cert_file()) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "Failed to read CA certificate: #{reason}"}
    end
  end

  @doc """
  Validate all existing certificates and check for issues
  """
  def validate_certificates do
    issues = []

    # Check CA certificate
    ca_issues = validate_ca_certificate()
    issues = issues ++ ca_issues

    # Check all domain certificates
    cert_files =
      Path.wildcard(Path.join(certs_dir(), "*.pem"))
      |> Enum.reject(&String.contains?(&1, "-key.pem"))

    cert_issues = Enum.flat_map(cert_files, &validate_domain_certificate/1)
    issues = issues ++ cert_issues

    # Check for serial number conflicts
    serial_issues = check_serial_conflicts(cert_files)
    issues = issues ++ serial_issues

    if issues == [] do
      {:ok, "All certificates valid"}
    else
      {:error, issues}
    end
  end

  @doc """
  Recover serial file from existing certificates
  """
  def recover_serial_file do
    cert_files =
      Path.wildcard(Path.join(certs_dir(), "*.pem"))
      |> Enum.reject(&String.contains?(&1, "-key.pem"))

    max_serial =
      cert_files
      |> Enum.map(&get_certificate_serial/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.to_integer(&1, 16))
      |> Enum.max(fn -> 0 end)

    # Next serial should be max + 1
    next_serial = max_serial + 1
    next_serial_hex = even_length_serial_hex(next_serial)

    # Backup current serial file if it exists
    if File.exists?(serial_file()) do
      File.copy!(serial_file(), serial_backup_file())
    end

    # Write new serial file
    File.write!(serial_file(), next_serial_hex <> "\n")
    Logger.info("Recovered serial file with next serial: #{next_serial_hex}")

    {:ok, next_serial_hex}
  end

  # OpenSSL's serial (.srl) file is a hex-encoded byte string: it MUST have an
  # EVEN number of digits, or `openssl x509 -CAserial` fails with
  # "a2i_ASN1_INTEGER: odd number of chars" and cert signing dies. Serials like
  # 0x110 render as "110" (3 chars) — `pad_leading(2)` guarantees ≥2 but not
  # even, which is exactly how the .srl got wedged. Pad a leading zero when odd
  # (this preserves the numeric value) and still guarantee the ≥2-digit minimum.
  @spec even_length_serial_hex(non_neg_integer()) :: String.t()
  def even_length_serial_hex(n) when is_integer(n) and n >= 0 do
    hex = n |> Integer.to_string(16) |> String.upcase()
    hex = if rem(String.length(hex), 2) == 1, do: "0" <> hex, else: hex
    String.pad_leading(hex, 2, "0")
  end

  # Private functions

  # Sanitize a string to be safe for use as a filename
  defp sanitize_filename(name) do
    # Replace problematic characters with underscores
    name
    |> String.replace("/", "_")
    |> String.replace("\\", "_")
    |> String.replace(":", "_")
    |> String.replace("*", "_")
    |> String.replace("?", "_")
    |> String.replace("\"", "_")
    |> String.replace("<", "_")
    |> String.replace(">", "_")
    |> String.replace("|", "_")
  end

  defp validate_and_repair_serial_file do
    if File.exists?(serial_file()) do
      case File.read(serial_file()) do
        {:ok, content} ->
          # Validate format (should be hex string)
          serial = String.trim(content)

          cond do
            not Regex.match?(~r/^[0-9A-Fa-f]+$/, serial) ->
              Logger.error("Invalid serial file format: #{inspect(serial)}, recovering...")
              recover_serial_file()

            rem(String.length(serial), 2) == 1 ->
              # Valid hex but ODD length — OpenSSL rejects it ("odd number of
              # chars"), which is exactly what wedges cert signing. Pad a leading
              # zero (preserves the value) rather than recomputing from certs.
              padded = "0" <> String.upcase(serial)

              Logger.warning("Serial file has odd hex length (#{serial}); padding to #{padded}")

              File.copy!(serial_file(), serial_backup_file())
              File.write!(serial_file(), padded <> "\n")
              :ok

            true ->
              # Backup the valid serial file
              File.copy!(serial_file(), serial_backup_file())
              :ok
          end

        {:error, reason} ->
          Logger.error("Failed to read serial file: #{reason}, recovering...")
          recover_serial_file()
      end
    else
      Logger.warning("Serial file missing, recovering from certificates...")
      recover_serial_file()
    end
  end

  defp validate_ca_certificate do
    issues = []

    # Check if CA files exist
    issues =
      if File.exists?(ca_cert_file()) do
        issues
      else
        ["CA certificate file missing" | issues]
      end

    issues =
      if File.exists?(ca_key_file()) do
        issues
      else
        ["CA key file missing" | issues]
      end

    # Try to load and validate CA certificate
    if File.exists?(ca_cert_file()) do
      case validate_certificate_file(ca_cert_file()) do
        {:error, msg} -> ["CA cert: #{msg}" | issues]
        _ -> issues
      end
    else
      issues
    end
  end

  defp validate_domain_certificate(cert_file) do
    cert_name = Path.basename(cert_file, ".pem")
    key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")
    issues = []

    # Check if key file exists
    issues =
      if File.exists?(key_file) do
        issues
      else
        ["Missing key for #{cert_name}" | issues]
      end

    # Validate certificate
    case validate_certificate_file(cert_file) do
      {:error, msg} -> ["#{cert_name}: #{msg}" | issues]
      _ -> issues
    end

    issues
  end

  defp validate_certificate_file(cert_file) do
    case System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-checkend", "0"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {output, _} ->
        if String.contains?(output, "expired") do
          {:error, "Certificate expired"}
        else
          {:error, "Certificate invalid: #{output}"}
        end
    end
  end

  defp check_serial_conflicts(cert_files) do
    serials =
      cert_files
      |> Enum.map(fn file -> {file, get_certificate_serial(file)} end)
      |> Enum.reject(fn {_, serial} -> is_nil(serial) end)

    # Group by serial to find duplicates
    grouped = Enum.group_by(serials, fn {_, serial} -> serial end, fn {file, _} -> file end)

    conflicts =
      grouped
      |> Enum.filter(fn {_, files} -> length(files) > 1 end)
      |> Enum.map(fn {serial, files} ->
        "Serial conflict #{serial}: #{Enum.join(files, ", ")}"
      end)

    conflicts
  end

  defp get_certificate_serial(cert_file) do
    case System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-serial"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        # Extract serial from output like "serial=3B11FF..."
        case Regex.run(~r/serial=([0-9A-Fa-f]+)/, output) do
          [_, serial] -> serial
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp backup_serial_file do
    if File.exists?(serial_file()) do
      timestamp = :os.system_time(:second)
      backup_file = "#{serial_file()}.#{timestamp}"
      File.copy!(serial_file(), backup_file)
      # Keep only the latest backup
      File.copy!(backup_file, serial_backup_file())
      File.rm!(backup_file)
    end
  end

  # Removed unused atomic_write_serial function

  @doc """
  List generated domain certificates for a specific CA certificate.
  Returns a list of maps with domain name, file paths, and creation time.
  """
  def list_generated_domain_certificates(tenant_id, cert_id) do
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)

    if File.dir?(cert_dir) do
      cert_dir
      |> Path.join("*.pem")
      |> Path.wildcard()
      |> Enum.reject(&String.ends_with?(&1, "-key.pem"))
      |> Enum.map(fn cert_path ->
        basename = Path.basename(cert_path, ".pem")
        key_path = Path.join(cert_dir, "#{basename}-key.pem")

        # Convert filename back to display name (wildcard.example.com → *.example.com)
        display_name =
          if String.starts_with?(basename, "wildcard.") do
            "*." <> String.replace_prefix(basename, "wildcard.", "")
          else
            basename
          end

        created_at =
          case File.stat(cert_path) do
            {:ok, %{ctime: ctime}} -> ctime
            _ -> nil
          end

        %{
          domain: display_name,
          filename: basename,
          cert_path: cert_path,
          key_path: key_path,
          created_at: created_at
        }
      end)
      |> Enum.sort_by(& &1.domain)
    else
      []
    end
  end

  @doc """
  Delete a domain certificate for a specific CA certificate and clear ETS cache entries.
  Takes the display name (e.g., `*.example.com`) and converts to filename format.
  """
  def delete_domain_certificate(domain, tenant_id, cert_id) do
    cert_name = get_cert_name_for_host(domain)
    safe_name = sanitize_filename(cert_name)
    cert_dir = build_tenant_cert_directory(tenant_id, cert_id)

    cert_file = Path.join(cert_dir, "#{safe_name}.pem")
    key_file = Path.join(cert_dir, "#{safe_name}-key.pem")

    if File.exists?(cert_file) do
      File.rm(cert_file)
      File.rm(key_file)

      # Clear ETS cache entries that reference this cert file
      :ets.match_delete(@cert_cache_table, {:_, cert_file, :_})

      :ok
    else
      {:error, :not_found}
    end
  end

  @doc """
  Generate or retrieve a domain certificate using a specific CA certificate (by cert_id).
  Unlike `get_certificate_for_domain/2`, this does not require the CA to be active.
  """
  def get_certificate_for_domain_with_cert(hostname, tenant_id, cert_id) do
    GenServer.call(__MODULE__, {:get_certificate_for_cert, hostname, tenant_id, cert_id}, 30_000)
  end

  @doc """
  Activates a tenant certificate by creating/updating the active symlink.
  This is called when a certificate is activated via the UI.
  """
  def activate_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Activating certificate #{certificate_id} for tenant #{tenant_id}")

    # First, get the certificate from the database to write its files
    case TenantCertificate.get_by_id(%{id: certificate_id},
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        # Ensure certificate directory exists and write files
        File.mkdir_p!(cert_dir)

        ca_cert_path = Path.join(cert_dir, "ca.pem")
        ca_key_path = Path.join(cert_dir, "ca-key.pem")
        serial_file_path = Path.join(cert_dir, "ca-cert.srl")

        # Write certificate files
        File.write!(ca_cert_path, tenant_cert.ca_cert_pem)

        # Decrypt and write key
        tenant_iding = tenant_id

        {:ok, decrypted_key} =
          CertificateHelper.decrypt_private_key(
            tenant_cert.ca_key_pem_encrypted,
            tenant_iding
          )

        File.write!(ca_key_path, decrypted_key)
        File.chmod!(ca_key_path, 0o600)

        # Reset serial number file
        File.write!(serial_file_path, "01\n")

        # Refresh settings cache to include the newly activated certificate
        Settings.refresh()

        Logger.info(
          "Successfully activated certificate #{certificate_id} for tenant #{tenant_id}"
        )

        :ok

      _ ->
        Logger.error("Certificate #{certificate_id} not found for tenant #{tenant_id}")
        {:error, "Certificate not found"}
    end
  end

  @doc """
  Deactivates a tenant certificate by clearing the cache.
  Certificate files are kept on disk for potential reactivation.
  """
  def deactivate_tenant_certificate(tenant_id) do
    Logger.info("Deactivating certificate for tenant #{tenant_id}")

    # Refresh settings cache to reflect the deactivated certificate
    Settings.refresh()

    Logger.info(
      "Tenant certificate deactivated for tenant #{tenant_id}. Certificate files preserved on disk."
    )
  end

  @doc """
  Permanently deletes a tenant certificate from disk.
  This removes the certificate files.
  """
  def delete_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Permanently deleting certificate #{certificate_id} for tenant #{tenant_id}")

    # Check if the certificate directory exists
    if File.exists?(cert_dir) do
      Logger.info("Found certificate directory, removing: #{cert_dir}")

      case File.rm_rf(cert_dir) do
        {:ok, _} ->
          Logger.info("Successfully removed certificate files for #{certificate_id}")

        {:error, reason, _} ->
          Logger.error("Failed to remove certificate files: #{inspect(reason)}")
          raise "Failed to delete certificate #{certificate_id}: #{inspect(reason)}"
      end
    else
      Logger.warning("Certificate directory does not exist: #{cert_dir}")
    end

    # Refresh settings cache to reflect the deleted certificate
    Settings.refresh()

    Logger.info("Permanently deleted certificate #{certificate_id} for tenant #{tenant_id}")
  end

  @doc """
  Get the certificate name to use for a given hostname.
  Implements wildcard logic to reduce certificate count.
  """
  def get_cert_name_for_host(hostname) do
    # Extract the base domain for wildcard certificate
    # For complex multi-level subdomains, we need to be more careful
    # Examples:
    # - "www.google.com" -> "wildcard.google.com"
    # - "mail.google.com" -> "wildcard.google.com"
    # - "mq-eu-central-1.eu1.anypoint.mulesoft.com" -> use exact hostname (too complex for wildcard)
    # - "google.com" -> "google.com"
    # - "localhost" -> "localhost"
    # - IP addresses -> use as-is

    cond do
      # Check if it's an IP address
      ip_address?(hostname) ->
        hostname

      # Check if it's localhost or a local domain
      hostname in ["localhost", "127.0.0.1", "::1"] ->
        hostname

      # For regular domains, use wildcard for subdomains
      true ->
        parts = String.split(hostname, ".")

        case length(parts) do
          1 ->
            # Single word hostname (e.g., "localhost")
            hostname

          2 ->
            # Base domain (e.g., "google.com")
            hostname

          3 ->
            # Single-level subdomain (e.g., "www.google.com", "api-v2-staging.google.com")
            # ALWAYS use wildcard for single-level subdomains, regardless of complexity
            base_domain = parts |> Enum.take(-2) |> Enum.join(".")
            "wildcard.#{base_domain}"

          _ ->
            # Multi-level subdomain (e.g., "mq-eu-central-1.eu1.anypoint.mulesoft.com")
            # Wildcards don't work for multi-level (*.example.com won't match sub.sub.example.com)
            # So we must use exact hostname for these
            hostname
        end
    end
  end

  defp ip_address?(hostname) do
    # Check for IPv4
    case :inet.parse_ipv4_address(String.to_charlist(hostname)) do
      {:ok, _} ->
        true

      {:error, _} ->
        # Check for IPv6
        case :inet.parse_ipv6_address(String.to_charlist(hostname)) do
          {:ok, _} -> true
          {:error, _} -> false
        end
    end
  end

  defp generate_ca_certificate do
    Logger.info("Generating CA certificate using openssl...")

    # Create a config file for the CA with proper extensions
    ca_config = """
    [req]
    distinguished_name = req_distinguished_name
    x509_extensions = v3_ca

    [req_distinguished_name]

    [v3_ca]
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid:always,issuer
    basicConstraints = critical,CA:true
    keyUsage = critical, digitalSignature, keyCertSign, cRLSign
    """

    config_file = Path.join(Path.dirname(ca_cert_file()), "ca.conf")
    File.write!(config_file, ca_config)

    # Use system openssl to generate certificates (more reliable)
    # stderr_to_stdout suppresses OpenSSL progress indicator (+++++) from console
    System.cmd(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "rsa:2048",
        "-keyout",
        ca_key_file(),
        "-out",
        ca_cert_file(),
        "-days",
        to_string(@ca_validity_days),
        "-nodes",
        "-config",
        config_file,
        "-subj",
        "/C=US/ST=CA/L=San Francisco/O=ReactiveProxy/CN=ReactiveProxy Root CA"
      ],
      stderr_to_stdout: true
    )

    # Clean up config file
    File.rm(config_file)

    Logger.info("Generated new CA certificate at #{ca_cert_file()}")
    Logger.info("Install #{ca_cert_file()} as a trusted root certificate on client devices")

    load_ca_certificate()
  end

  defp generate_domain_certificate_for_name(hostname, cert_name, tenant_id, state) do
    # Get CA certificate and key paths for signing
    {ca_cert_file_path, ca_key_file_path} = get_ca_paths_for_tenant(tenant_id, state)

    try do
      generate_domain_certificate_with_ca(
        hostname,
        cert_name,
        ca_cert_file_path,
        ca_key_file_path,
        tenant_id
      )
    rescue
      e in File.Error ->
        Logger.error("File system error during certificate generation: #{inspect(e)}")
        {:error, {:file_system_error, e.reason}}

      e ->
        Logger.error("Unexpected error during certificate generation: #{inspect(e)}")
        {:error, {:generation_failed, e}}
    end
  end

  defp generate_domain_certificate_with_ca(
         hostname,
         cert_name,
         ca_cert_file_val,
         ca_key_file_val,
         tenant_id
       ) do
    cert_dir = get_domain_cert_dir(tenant_id)
    san_entries = build_san_entries(cert_name, hostname)
    cn = build_cn(cert_name, hostname)

    # cert_name is already sanitized by caller
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    csr_file = Path.join(cert_dir, "#{cert_name}.csr")
    config_file = Path.join(cert_dir, "#{cert_name}.conf")

    write_cert_config(config_file, san_entries)
    generate_private_key(key_file)
    generate_csr(key_file, csr_file, cn)

    serial_file_path = get_serial_file_for_signing(tenant_id)

    sign_certificate(
      csr_file,
      ca_cert_file_val,
      ca_key_file_val,
      cert_file,
      config_file,
      serial_file_path
    )

    # Clean up temporary files
    File.rm(csr_file)
    File.rm(config_file)

    load_domain_certificate(cert_name, cert_dir)
  end

  defp get_domain_cert_dir(nil), do: certs_dir()

  defp get_domain_cert_dir(tenant_id) do
    case get_tenant_active_cert_id(tenant_id) do
      nil ->
        certs_dir()

      active_cert_id ->
        ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

        tenant_cert_dir =
          Path.join([
            ssl_base_dir,
            "tenants",
            tenant_id,
            "certificates",
            "cert-#{active_cert_id}",
            "domains"
          ])

        File.mkdir_p!(tenant_cert_dir)
        tenant_cert_dir
    end
  end

  defp get_tenant_active_cert_id(tenant_id) do
    case Settings.get_active_certificate_id(tenant_id) do
      :no_active_cert -> nil
      cert_id -> cert_id
    end
  end

  defp build_san_entries("wildcard." <> base_domain, _hostname) do
    "DNS:*.#{base_domain}, DNS:#{base_domain}, DNS:www.#{base_domain}"
  end

  defp build_san_entries(_cert_name, "www." <> rest) do
    "DNS:www.#{rest}, DNS:#{rest}"
  end

  defp build_san_entries(_cert_name, hostname) do
    "DNS:#{hostname}, DNS:www.#{hostname}"
  end

  defp build_cn("wildcard." <> base_domain, _hostname) do
    cn_candidate = "*.#{base_domain}"
    # Validate CN length (must be < 64 chars per X.509 spec)
    if String.length(cn_candidate) >= 64, do: base_domain, else: cn_candidate
  end

  defp build_cn(_cert_name, hostname) do
    # Use the actual hostname for CN, truncate if too long
    if String.length(hostname) >= 64, do: String.slice(hostname, 0, 63), else: hostname
  end

  defp write_cert_config(config_file, san_entries) do
    # basicConstraints/subjectKeyIdentifier/authorityKeyIdentifier are required for
    # robust chain building by Apple's Security framework (and therefore .NET on
    # macOS), which links leaf→CA by key ID. These extensions are only applied at
    # signing time (openssl x509 -req -extfile -extensions v3_req), where the -CA
    # cert is in context, so authorityKeyIdentifier=keyid resolves correctly.
    config_content = """
    [v3_req]
    basicConstraints = critical, CA:FALSE
    keyUsage = critical, digitalSignature
    extendedKeyUsage = serverAuth
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid, issuer
    subjectAltName = #{san_entries}
    """

    File.write!(config_file, config_content)
  end

  defp generate_private_key(key_file) do
    # ECDSA P-256 leaf keys: the per-handshake server signature is ~10-20x
    # cheaper than RSA-2048 and keygen is near-instant (the RSA keygen ran
    # inside this GenServer via System.cmd, serializing cold-miss cert
    # creation). The root CA stays RSA so already-imported CAs remain valid.
    # genpkey emits PKCS#8 ("BEGIN PRIVATE KEY"), which decode_private_key!
    # and :ssl both accept.
    System.cmd(
      "openssl",
      [
        "genpkey",
        "-algorithm",
        "EC",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-out",
        key_file
      ],
      stderr_to_stdout: true
    )
  end

  defp generate_csr(key_file, csr_file, cn) do
    # Escape DN special characters to prevent injection
    escaped_cn = escape_dn_value(cn)

    System.cmd("openssl", [
      "req",
      "-new",
      "-key",
      key_file,
      "-out",
      csr_file,
      "-subj",
      "/C=US/ST=CA/L=San Francisco/O=Proxy/CN=#{escaped_cn}"
    ])
  end

  # Escape special characters in X.509 Distinguished Name values.
  # These characters have special meaning in DN syntax and must be escaped.
  defp escape_dn_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("/", "\\/")
    |> String.replace("=", "\\=")
    |> String.replace(",", "\\,")
    |> String.replace("+", "\\+")
    |> String.replace("\"", "\\\"")
    |> String.replace("<", "\\<")
    |> String.replace(">", "\\>")
    |> String.replace(";", "\\;")
  end

  defp escape_dn_value(value), do: value

  defp get_serial_file_for_signing(nil) do
    backup_serial_file()
    serial_file()
  end

  defp get_serial_file_for_signing(tenant_id) do
    case get_tenant_active_cert_id(tenant_id) do
      nil ->
        backup_serial_file()
        serial_file()

      active_cert_id ->
        ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

        cert_dir =
          Path.join([
            ssl_base_dir,
            "tenants",
            tenant_id,
            "certificates",
            "cert-#{active_cert_id}"
          ])

        tenant_serial_file = Path.join(cert_dir, "ca-cert.srl")
        ensure_serial_file_exists(tenant_serial_file)
        tenant_serial_file
    end
  end

  defp ensure_serial_file_exists(file) do
    unless File.exists?(file), do: File.write!(file, "01\n")
  end

  # Lock timeout in milliseconds (30 seconds)
  @lock_timeout_ms 30_000
  # Stale lock threshold in seconds (locks older than this are considered stale)
  @stale_lock_threshold_seconds 60

  defp sign_certificate(csr_file, ca_cert, ca_key, cert_file, config_file, serial_file_path) do
    lock_file = serial_file_path <> ".lock"

    # Acquire lock with retry logic to prevent race conditions on serial file
    case acquire_serial_lock(lock_file) do
      :ok ->
        try do
          do_sign_certificate(csr_file, ca_cert, ca_key, cert_file, config_file, serial_file_path)
        after
          release_serial_lock(lock_file)
        end

      {:error, :timeout} ->
        Logger.error("Failed to acquire serial file lock after timeout - proceeding without lock")
        do_sign_certificate(csr_file, ca_cert, ca_key, cert_file, config_file, serial_file_path)
    end
  end

  defp do_sign_certificate(csr_file, ca_cert, ca_key, cert_file, config_file, serial_file_path) do
    serial_args = ["-CAserial", serial_file_path]
    sign_args = build_sign_args(csr_file, ca_cert, ca_key, cert_file, config_file, serial_args)

    case System.cmd("openssl", sign_args, stderr_to_stdout: true) do
      {_output, 0} ->
        :ok

      {output, _exit_code} ->
        Logger.error("Certificate signing failed: #{output}")
        recover_serial_file()
        retry_sign_certificate(csr_file, cert_file, config_file, serial_args)
    end
  end

  defp acquire_serial_lock(lock_file, start_time \\ nil) do
    start_time = start_time || System.monotonic_time(:millisecond)
    elapsed = System.monotonic_time(:millisecond) - start_time

    if elapsed > @lock_timeout_ms do
      {:error, :timeout}
    else
      # Check for stale lock
      if File.exists?(lock_file) do
        case File.stat(lock_file) do
          {:ok, %{mtime: mtime}} ->
            lock_age = :os.system_time(:second) - to_unix_timestamp(mtime)

            if lock_age > @stale_lock_threshold_seconds do
              Logger.warning("Removing stale serial file lock (age: #{lock_age}s)")
              File.rm(lock_file)
              acquire_serial_lock(lock_file, start_time)
            else
              # Lock is held by another process, wait and retry
              Process.sleep(50)
              acquire_serial_lock(lock_file, start_time)
            end

          {:error, _} ->
            # Lock file gone, try to acquire
            acquire_serial_lock(lock_file, start_time)
        end
      else
        # Try to create lock file atomically
        # Using :exclusive flag to prevent race conditions
        case File.open(lock_file, [:write, :exclusive]) do
          {:ok, file} ->
            # Write our PID and timestamp for debugging
            IO.write(file, "#{node()}:#{inspect(self())}:#{:os.system_time(:second)}")
            File.close(file)
            :ok

          {:error, :eexist} ->
            # Another process created the lock, retry
            Process.sleep(50)
            acquire_serial_lock(lock_file, start_time)

          {:error, reason} ->
            Logger.warning("Failed to create serial lock file: #{inspect(reason)}")
            # Proceed without lock rather than fail completely
            :ok
        end
      end
    end
  end

  defp release_serial_lock(lock_file) do
    case File.rm(lock_file) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to remove serial lock file: #{inspect(reason)}")
        :ok
    end
  end

  defp to_unix_timestamp({{year, month, day}, {hour, min, sec}}) do
    :calendar.datetime_to_gregorian_seconds({{year, month, day}, {hour, min, sec}}) -
      :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}})
  end

  defp build_sign_args(csr_file, ca_cert, ca_key, cert_file, config_file, serial_args) do
    # Cap leaf validity at @cert_validity_days. Apple's Security framework rejects
    # TLS server certs valid for more than 398 days (CSSMERR_TP_CERT_SUSPENDED),
    # and .NET on macOS — which delegates validation to that framework — surfaces
    # the rejection as RemoteCertificateNameMismatch. Without the cap, leaves
    # inherit the CA's multi-year remaining validity and break those clients.
    validity_days = min(ca_remaining_validity_days(ca_cert), @cert_validity_days)

    [
      "x509",
      "-req",
      "-in",
      csr_file,
      "-CA",
      ca_cert,
      "-CAkey",
      ca_key
    ] ++
      serial_args ++
      [
        "-out",
        cert_file,
        "-days",
        to_string(validity_days),
        "-extensions",
        "v3_req",
        "-extfile",
        config_file
      ]
  end

  defp ca_remaining_validity_days(ca_cert_file) do
    case System.cmd("openssl", ["x509", "-in", ca_cert_file, "-noout", "-enddate"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        parse_remaining_days(output)

      _ ->
        Logger.warning(
          "Could not read CA expiry date, falling back to #{@cert_validity_days} days"
        )

        @cert_validity_days
    end
  end

  defp parse_remaining_days(enddate_output) do
    # Output format: "notAfter=Sep 11 10:45:00 2035 GMT\n"
    case Regex.run(~r/notAfter=(.+)/, String.trim(enddate_output)) do
      [_, date_str] ->
        case parse_openssl_date(date_str) do
          {:ok, expiry} ->
            days = Date.diff(expiry, Date.utc_today())
            max(days, 1)

          :error ->
            @cert_validity_days
        end

      _ ->
        @cert_validity_days
    end
  end

  defp parse_openssl_date(date_str) do
    # Parse "Sep 11 10:45:00 2035 GMT" or "Sep  1 10:45:00 2035 GMT"
    months = %{
      "Jan" => 1,
      "Feb" => 2,
      "Mar" => 3,
      "Apr" => 4,
      "May" => 5,
      "Jun" => 6,
      "Jul" => 7,
      "Aug" => 8,
      "Sep" => 9,
      "Oct" => 10,
      "Nov" => 11,
      "Dec" => 12
    }

    case Regex.run(~r/(\w{3})\s+(\d{1,2})\s+\S+\s+(\d{4})/, date_str) do
      [_, month_str, day_str, year_str] ->
        with month when month != nil <- Map.get(months, month_str),
             {day, ""} <- Integer.parse(day_str),
             {year, ""} <- Integer.parse(year_str) do
          Date.new(year, month, day)
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp retry_sign_certificate(csr_file, cert_file, config_file, serial_args) do
    retry_args =
      build_sign_args(
        csr_file,
        ca_cert_file(),
        ca_key_file(),
        cert_file,
        config_file,
        serial_args
      )

    case System.cmd("openssl", retry_args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _} -> raise "Certificate signing failed after recovery: #{output}"
    end
  end

  defp load_ca_certificate do
    ca_key_path = ca_key_file()
    ca_cert_path = ca_cert_file()

    ca_key_pem = read_pem_file!(ca_key_path, "CA private key")
    ca_key = decode_private_key!(ca_key_pem, "CA private key")

    ca_cert_pem = read_pem_file!(ca_cert_path, "CA certificate")
    ca_cert_der = decode_certificate!(ca_cert_pem, "CA certificate")
    ca_cert = :public_key.pkix_decode_cert(ca_cert_der, :otp)

    {ca_key, ca_cert}
  end

  # Get CA paths for a tenant, falling back to system CA if needed
  defp get_ca_paths_for_tenant(nil, _state) do
    # No tenant, use system CA
    {ca_cert_file(), ca_key_file()}
  end

  defp get_ca_paths_for_tenant(tenant_id, _state) do
    # Get active certificate ID from SettingsCache
    active_cert_id =
      case Settings.get_active_certificate_id(tenant_id) do
        :no_active_cert ->
          nil

        cert_id when not is_nil(cert_id) ->
          cert_id

        nil ->
          nil
      end

    if active_cert_id do
      # Build path directly to certificate CA files
      ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

      cert_dir =
        Path.join([
          ssl_base_dir,
          "tenants",
          tenant_id,
          "certificates",
          "cert-#{active_cert_id}"
        ])

      ca_cert_path = Path.join(cert_dir, "ca.pem")
      ca_key_path = Path.join(cert_dir, "ca-key.pem")

      # Verify files exist
      if File.exists?(ca_cert_path) and File.exists?(ca_key_path) do
        {ca_cert_path, ca_key_path}
      else
        Logger.warning(
          "CA files not found for active cert #{active_cert_id}, falling back to system CA"
        )

        {ca_cert_file(), ca_key_file()}
      end
    else
      # No active certificate, use system CA
      {ca_cert_file(), ca_key_file()}
    end
  end

  # Removed update_active_symlink function - no longer using symlinks

  # Removed migrate_existing_active_directory_if_needed - no longer using symlinks

  # Removed unused generate_domain_certificate backward compatibility wrapper

  defp load_domain_certificate(cert_name, cert_dir) do
    cert_dir = cert_dir || certs_dir()
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")

    key_pem = read_pem_file!(key_file, "domain private key (#{cert_name})")
    private_key = decode_private_key!(key_pem, "domain private key (#{cert_name})")

    cert_pem = read_pem_file!(cert_file, "domain certificate (#{cert_name})")
    cert_der = decode_certificate!(cert_pem, "domain certificate (#{cert_name})")

    # Return both the private key and the DER-encoded certificate
    # The DER format is what SSL expects for the cert option if passing data directly
    # But since we're using file paths, we return this for compatibility
    # Also return the file paths for the proxy server to use
    {:ok, {private_key, cert_der, cert_file, key_file}}
  end

  # Helper functions for PEM file reading and decoding

  defp read_pem_file!(path, description) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, reason} ->
        Logger.error("Failed to read #{description} from #{path}: #{inspect(reason)}")
        raise "#{description} not found: #{path}"
    end
  end

  defp decode_private_key!(pem_content, description) do
    case :public_key.pem_decode(pem_content) do
      [{:RSAPrivateKey, key_der, _}] ->
        :public_key.der_decode(:RSAPrivateKey, key_der)

      [{:ECPrivateKey, key_der, _}] ->
        :public_key.der_decode(:ECPrivateKey, key_der)

      [{:PrivateKeyInfo, key_der, _}] ->
        :public_key.der_decode(:PrivateKeyInfo, key_der)

      [] ->
        raise "Empty PEM decode result for #{description}"

      other ->
        raise "Unsupported key format for #{description}: #{inspect(other)}"
    end
  end

  defp decode_certificate!(pem_content, description) do
    case :public_key.pem_decode(pem_content) do
      [{:Certificate, cert_der, _}] ->
        cert_der

      [] ->
        raise "Empty PEM decode result for #{description}"

      other ->
        raise "Unsupported certificate format for #{description}: #{inspect(other)}"
    end
  end
end
