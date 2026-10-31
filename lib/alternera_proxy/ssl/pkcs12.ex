defmodule AlterneraProxy.SSL.Pkcs12 do
  @moduledoc """
  Builds passphrase-protected PKCS#12 (`.p12`) bundles from a certificate and
  its private key.

  Feature 029 generates proxy-ingress client certificates
  (`AlterneraProxy.SSL.ProxyClientCertGenerator`) and hands the private key to
  the operator **exactly once**, at generation time — nothing in the system
  stores it. PEM (`--cert`/`--key`) suits curl and openssl clients; Java,
  .NET, Windows and most corporate TLS stacks want a single passphrase-
  protected `.p12` instead. This module produces that second form for the same
  one-time download.

  ## Why we shell out

  OTP's `:public_key` can *parse* PKCS#12 but has no creation support (there
  are zero `pkcs12` export functions), so the bundle is built by the `openssl`
  binary. It is present in the release image (see the `final-base` stage in
  the `Dockerfile`) and on developer machines; when it is missing, `bundle/3`
  fails cleanly with `{:error, :openssl_unavailable}` rather than raising.

  ## Handling of key material

  Two properties are enforced by construction:

    * **The private key never touches disk.** No temp files are written. The
      certificate and key are handed to the spawned process through its
      environment and reach `openssl` over anonymous pipes (see the wrapper
      script below); they exist only in memory and in kernel pipe buffers.

    * **The passphrase never appears in argv.** On Linux `/proc/<pid>/cmdline`
      is world-readable, so the passphrase is passed as `-passout env:...`
      and set only in the spawned process's environment (`/proc/<pid>/environ`
      is readable by the process owner alone). The same channel carries the
      key for the same reason.

  Nothing here logs the certificate, the key, or the passphrase. Diagnostics
  captured from a failed `openssl` run are redacted against both secrets
  before they reach the log.

  ## The wrapper script

  `openssl pkcs12 -export` **opens `-in` twice** — once to load the private
  key, once to load the certificates — so the obvious "cat both PEMs into
  `-in /dev/stdin`" recipe does not work: the second open sees an exhausted
  pipe and the command fails with *"Could not find certificates from -in
  file"*. Feeding the key and the certificate through two independent pipes is
  therefore mandatory, and an Erlang port only provides one stdin (and cannot
  close it to signal EOF while keeping stdout open). Both problems are solved
  by spawning a POSIX shell that materialises the two pipes itself and feeds
  each `printf` from the environment.
  """

  require Logger

  @default_timeout_ms 10_000

  # Cap on how much captured openssl output we are willing to put in a log line.
  @max_logged_output_bytes 2_000

  # POSIX-sh (dash-compatible) wrapper. Reading it top to bottom:
  #
  #   exec 4>&1        - remember the real stdout (the port) as fd 4.
  #   err=$(...)       - capture the pipeline's *stderr* into a shell variable.
  #   printf ... | {   - the certificate PEM becomes the group's stdin,
  #   exec 3<&0        - which is immediately duplicated to fd 3 so it survives
  #                      the inner pipeline overwriting fd 0.
  #   printf ... |     - the key PEM becomes openssl's stdin.
  #   2>&1 >&4         - stderr into the capture, DER payload out to the port.
  #
  # The net effect: openssl reads the certificate from /dev/fd/3 and the key
  # from /dev/stdin (two separate one-shot pipes, each closed at EOF by its
  # printf), writes the .p12 to the port's stdout, and its stderr is buffered
  # and emitted *only* on failure — so a successful run's stdout is pure DER
  # and can never be corrupted by an openssl warning.
  #
  # Positional arguments ("$@") carry the optional -name flag, so a caller-
  # supplied friendly name is never interpolated into the script text.
  @script """
  exec 4>&1
  err=$(printf %s "$ALTERNERA_P12_CERT" | { exec 3<&0; printf %s "$ALTERNERA_P12_KEY" | "$ALTERNERA_P12_OPENSSL" pkcs12 -export -in /dev/fd/3 -inkey /dev/stdin -passout env:ALTERNERA_P12_PASS "$@" 2>&1 >&4; })
  status=$?
  [ "$status" -eq 0 ] || printf %s "$err"
  exit "$status"
  """

  @doc """
  Bundles `cert_pem` and `key_pem` into a passphrase-protected PKCS#12
  container, returning the raw DER bytes of the `.p12`.

  ## Options

    * `:passphrase` - **required**, a non-empty string. Protects the bundle.
      A `.p12` carrying a private key is never emitted unprotected, so a nil
      or empty passphrase is refused with `{:error, :passphrase_required}`.
    * `:friendly_name` - optional string, passed to openssl as `-name`. Shown
      by keystore tooling as the alias of the entry.
    * `:timeout_ms` - how long to wait for openssl, default `#{@default_timeout_ms}`.

  ## Errors

    * `:passphrase_required` - no usable `:passphrase` was given.
    * `:openssl_unavailable` / `:shell_unavailable` - required executable is
      not on `PATH`.
    * `:timeout` - openssl did not finish in time; the port was killed.
    * `:bundle_failed` - openssl exited non-zero, or produced no output.

  Every error is logged before it is returned.
  """
  @spec bundle(cert_pem :: String.t(), key_pem :: String.t(), opts :: keyword()) ::
          {:ok, binary()} | {:error, atom()}
  def bundle(cert_pem, key_pem, opts \\ [])
      when is_binary(cert_pem) and is_binary(key_pem) and is_list(opts) do
    with {:ok, passphrase} <- fetch_passphrase(opts),
         {:ok, openssl} <- find_executable("openssl", :openssl_unavailable),
         {:ok, shell} <- find_executable("sh", :shell_unavailable) do
      run(shell, openssl, cert_pem, key_pem, passphrase, opts)
    end
  end

  defp fetch_passphrase(opts) do
    case Keyword.get(opts, :passphrase) do
      passphrase when is_binary(passphrase) and byte_size(passphrase) > 0 ->
        {:ok, passphrase}

      unusable ->
        # Deliberately describes the value's shape instead of inspecting it -
        # the value is passphrase material even when we refuse it.
        Logger.error(
          "PKCS#12 bundling refused: :passphrase must be a non-empty string, got " <>
            "#{describe_unusable(unusable)}. An unprotected bundle holding a private key " <>
            "is never emitted."
        )

        {:error, :passphrase_required}
    end
  end

  defp describe_unusable(nil), do: "nil"
  defp describe_unusable(value) when is_binary(value), do: "an empty string"
  defp describe_unusable(_value), do: "a non-string value"

  defp find_executable(name, error) do
    case System.find_executable(name) do
      nil ->
        Logger.error(
          "PKCS#12 bundling failed: the `#{name}` executable was not found on PATH; " <>
            "PKCS#12 export is unavailable on this host"
        )

        {:error, error}

      path ->
        {:ok, path}
    end
  end

  defp run(shell, openssl, cert_pem, key_pem, passphrase, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    port =
      Port.open({:spawn_executable, to_charlist(shell)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        {:args, ["-c", @script, "sh" | name_args(opts)]},
        {:env, build_env(openssl, cert_pem, key_pem, passphrase)}
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    collect(port, [], deadline, timeout_ms, [passphrase, key_pem])
  end

  defp name_args(opts) do
    case Keyword.get(opts, :friendly_name) do
      name when is_binary(name) and byte_size(name) > 0 -> ["-name", name]
      _other -> []
    end
  end

  # OTP 29 rejects binaries in the port's :env list ("invalid option in list"),
  # so every name and value must be a charlist. It must be a *codepoint* list
  # (`to_charlist/1`), not a byte list - `:binary.bin_to_list/1` hands OTP raw
  # bytes that then get UTF-8 encoded a second time, mangling any non-ASCII
  # passphrase.
  defp build_env(openssl, cert_pem, key_pem, passphrase) do
    [
      {~c"ALTERNERA_P12_OPENSSL", to_charlist(openssl)},
      {~c"ALTERNERA_P12_CERT", to_charlist(ensure_trailing_newline(cert_pem))},
      {~c"ALTERNERA_P12_KEY", to_charlist(ensure_trailing_newline(key_pem))},
      {~c"ALTERNERA_P12_PASS", to_charlist(passphrase)}
    ]
  end

  defp ensure_trailing_newline(pem) do
    if String.ends_with?(pem, "\n"), do: pem, else: pem <> "\n"
  end

  defp collect(port, acc, deadline, timeout_ms, secrets) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect(port, [acc | [chunk]], deadline, timeout_ms, secrets)

      {^port, {:exit_status, 0}} ->
        handle_success(IO.iodata_to_binary(acc))

      {^port, {:exit_status, status}} ->
        Logger.error(
          "PKCS#12 bundling failed: openssl exited with status #{status}: " <>
            redact(IO.iodata_to_binary(acc), secrets)
        )

        {:error, :bundle_failed}
    after
      remaining ->
        kill(port)

        Logger.error(
          "PKCS#12 bundling failed: openssl did not finish within #{timeout_ms}ms; " <>
            "the process was killed"
        )

        {:error, :timeout}
    end
  end

  defp handle_success(<<>>) do
    Logger.error("PKCS#12 bundling failed: openssl exited successfully but produced no output")
    {:error, :bundle_failed}
  end

  defp handle_success(der), do: {:ok, der}

  # Closing the port terminates the spawned process. It may already have died
  # (raising ArgumentError), which is just as good an outcome.
  defp kill(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  after
    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _anything} -> flush(port)
    after
      0 -> :ok
    end
  end

  # openssl does not echo key material or passwords in its diagnostics, but the
  # captured stream is only ever *believed* to be error text - redact the known
  # secrets before logging rather than trusting that.
  defp redact(output, secrets) do
    secrets
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce(output, &:binary.replace(&2, &1, "[REDACTED]", [:global]))
    |> truncate()
    |> printable()
  end

  defp truncate(output) when byte_size(output) <= @max_logged_output_bytes, do: output

  defp truncate(output) do
    binary_part(output, 0, @max_logged_output_bytes) <> "... (truncated)"
  end

  defp printable(output) do
    if String.printable?(output) do
      String.trim(output)
    else
      # Truncating can split a multi-byte codepoint, and a partially written
      # DER payload is binary anyway - never put raw bytes in a log line.
      inspect(output, limit: 32, printable_limit: 256)
    end
  end
end
