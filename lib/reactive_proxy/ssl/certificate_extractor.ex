defmodule ReactiveProxy.SSL.CertificateExtractor do
  @moduledoc """
  Extract SSL certificates from remote hosts.

  Connects to a host and retrieves its SSL certificate chain,
  useful for adding server certificates to the trust store.
  """

  require Logger

  alias ReactiveProxy.Proxy.SsrfProtection
  alias ReactiveProxy.Proxy.Streaming.SelfLoopGuard

  @doc """
  Extract certificate information from PEM-encoded certificate data.

  ## Parameters
    - pem_data: PEM-encoded certificate string

  ## Examples

      iex> extract_from_pem("-----BEGIN CERTIFICATE-----\n...")
      {:ok, %{
        pem: "-----BEGIN CERTIFICATE-----\n...",
        subject: "CN=example.com",
        issuer: "CN=DigiCert SHA2 Secure Server CA",
        valid_from: ~U[2023-01-01 00:00:00Z],
        valid_until: ~U[2024-01-01 00:00:00Z]
      }}
  """
  def extract_from_pem(pem_data) when is_binary(pem_data) do
    # Decode PEM to DER
    case :public_key.pem_decode(pem_data) do
      [{:Certificate, cert_der, :not_encrypted}] ->
        parse_certificate(cert_der)

      [] ->
        {:error, "No certificate found in PEM data"}

      _ ->
        {:error, "Invalid PEM format"}
    end
  rescue
    error ->
      Logger.error("Failed to decode PEM certificate: #{inspect(error)}")
      {:error, "Failed to decode PEM certificate"}
  end

  @doc """
  Extract the server certificate from a remote host.

  Note: only the server's own certificate is returned. The rest of the chain
  it presents (intermediates and root CA) is not.

  ## Parameters
    - host: Hostname to connect to
    - port: Port number (default 443)
    - timeout: Connection timeout in ms (default 10000)

  ## Examples

      iex> extract_from_host("example.com")
      {:ok, %{
        pem: "-----BEGIN CERTIFICATE-----\n...",
        subject: "CN=example.com",
        issuer: "CN=DigiCert SHA2 Secure Server CA",
        valid_from: ~U[2023-01-01 00:00:00Z],
        valid_until: ~U[2024-01-01 00:00:00Z]
      }}
  """
  def extract_from_host(host, port \\ 443, timeout \\ 10_000) do
    with {:ok, cert_der} <- connect_and_get_cert(host, port, timeout),
         {:ok, cert_info} <- parse_certificate(cert_der) do
      {:ok, cert_info}
    else
      {:error, reason} ->
        Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
        {:error, describe_extraction_failure(reason)}
    end
  end

  # Connect to host and retrieve the server certificate.
  #
  # The certificate is captured DURING the handshake rather than read back
  # off the socket afterwards. `:ssl.connect/4` returns for the client as
  # soon as it has sent its Finished, so a server that closes the connection
  # the moment its own handshake completes wins the race against
  # `:ssl.peercert/1`: that is a gen_statem call into the client's TLS
  # connection process, and once close_notify has terminated that process OTP
  # answers the call with `{:error, :closed}`. `verify_fun` instead runs
  # inside that process while the certificate is still in hand, and the
  # messages it sends us arrive before `:ssl.connect/4` returns.
  # `:ssl.peercert/1` stays as the fallback for a handshake that carried no
  # certificate message at all, such as a resumed session.
  #
  # The host and port are whatever a user typed, and the dial leaves from
  # the application host, so it passes the guards every upstream dial
  # passes: not one of the proxy's own listeners, and not an internal
  # address unless the host is allowlisted. The connect goes to the
  # addresses the SSRF guard checked; the name stays in SNI.
  defp connect_and_get_cert(host, port, timeout) do
    with :ok <- refuse_self_loop(host, port),
         {:ok, targets} <- permitted_targets(host, port) do
      do_connect_and_get_cert(host, targets, port, timeout)
    end
  end

  defp refuse_self_loop(host, port) do
    if SelfLoopGuard.points_to_self?(host, port),
      do: {:error, {:not_permitted, :self_loop}},
      else: :ok
  end

  defp permitted_targets(host, port) do
    allowlist = Application.get_env(:reactive_proxy, :ssrf_connect_allowlist, [])

    case SsrfProtection.resolve_connection(host, port, allowlist: allowlist) do
      {:ok, targets} -> {:ok, targets}
      {:error, :dns_resolution_failed} -> {:error, :nxdomain}
      {:error, reason} -> {:error, {:not_permitted, reason}}
    end
  end

  defp do_connect_and_get_cert(host, targets, port, timeout) do
    host_charlist = String.to_charlist(host)
    ref = make_ref()

    ssl_opts = [
      verify: :verify_none,
      verify_fun: {peer_cert_capture_fun(self(), ref), :no_state},
      # Nothing is ever read off this socket, and the caller is typically a
      # LiveView: a passive socket keeps OTP's `{:ssl, _, _}`/`{:ssl_closed, _}`
      # messages — which a server closing on us sends straight away — out of
      # its mailbox.
      active: false,
      server_name_indication: host_charlist,
      customize_hostname_check: [
        match_fun: fn _, _ -> true end
      ]
    ]

    connect = fn target, time_left -> :ssl.connect(target, port, ssl_opts, time_left) end

    case SsrfProtection.dial(targets, timeout, connect) do
      {:ok, socket} ->
        result =
          case take_captured_cert(ref) do
            nil -> :ssl.peercert(socket)
            cert_der -> {:ok, cert_der}
          end

        :ssl.close(socket)
        result

      {:error, reason} ->
        take_captured_cert(ref)
        {:error, reason}
    end
  end

  # Deliberately the ARITY-4 callback, unlike the 3-arity `verify_fun`s
  # elsewhere in this app (`CertificateVerifier.verify_peer_custom/3`,
  # `SecureIngress`): OTP dispatches on the arity — `pubkey_cert:apply_fun/5`
  # is `if is_function(Fun, 4) -> Fun(OtpCert, DerCert, Result, UserState);
  # is_function(Fun, 3) -> Fun(OtpCert, Result, UserState) end`, and
  # `ssl_config:opt_verify_fun/3` accepts the option under
  # `is_function(F, 3); is_function(F, 4)`. The fourth argument hands us the
  # DER the peer actually sent, which is what we want to store, and spares us
  # the `:public_key.pkix_encode(:OTPCertificate, otp_cert, :otp)` round-trip
  # the 3-arity sites have to make.
  #
  # The clauses mirror OTP's own `verify_none` callback
  # (`ssl_config:none_verify_fun/0`), which supplying a `verify_fun` replaces
  # rather than augments: every certificate is accepted, including one
  # carrying a critical extension we do not understand. The extractor
  # deliberately takes whatever the host presents — judging it is the user's
  # job once they can see it.
  defp peer_cert_capture_fun(caller, ref) do
    fn _otp_cert, cert_der, event, state ->
      case event do
        {:bad_cert, _reason} ->
          send(caller, {ref, :chain, cert_der})
          {:valid, state}

        {:extension, _extension} ->
          {:valid, state}

        :valid ->
          send(caller, {ref, :chain, cert_der})
          {:valid, state}

        :valid_peer ->
          send(caller, {ref, :peer, cert_der})
          {:valid, state}
      end
    end
  end

  # Takes the captured certificate, leaving no stray messages behind in what
  # is usually a LiveView's mailbox. Path validation runs anchor-first, so the
  # server's own certificate is the `:valid_peer` one; a self-signed
  # certificate is its own unknown anchor and never reaches `:valid_peer`, and
  # is then the last — and only — certificate seen.
  defp take_captured_cert(ref, peer \\ nil, last \\ nil) do
    receive do
      {^ref, :peer, cert_der} -> take_captured_cert(ref, cert_der, cert_der)
      {^ref, :chain, cert_der} -> take_captured_cert(ref, peer, cert_der)
    after
      0 -> peer || last
    end
  end

  # Callers interpolate this into a message for the user, so it is always a
  # string. Two shapes reach it: `connect_and_get_cert/3` hands back OTP's
  # atom or `{:tls_alert, _}` reason, and `parse_certificate/1` the rescued
  # exception struct, which has no `String.Chars` implementation and raised
  # `Protocol.Undefined` in the caller instead of showing the failure.
  defp describe_extraction_failure(reason) when is_exception(reason),
    do: "Could not read the certificate: #{Exception.message(reason)}"

  defp describe_extraction_failure(reason), do: format_connection_error(reason)

  @doc """
  Parse a DER-encoded certificate and extract information.

  Returns `{:ok, cert_info}` with subject, issuer, validity, fingerprint, key info,
  or `{:error, reason}` on failure.
  """
  def parse_certificate(cert_der) do
    cert = :public_key.pkix_decode_cert(cert_der, :otp)
    pem = :public_key.pem_encode([{:Certificate, cert_der, :not_encrypted}])

    tbs_cert = elem(cert, 1)
    issuer = extract_issuer(tbs_cert)
    validity = elem(tbs_cert, 5)
    subject = extract_subject(tbs_cert)
    {valid_from, valid_until} = extract_validity(validity)

    # Extract serial number
    serial_number = Integer.to_string(elem(tbs_cert, 2))

    # Calculate SHA256 fingerprint
    fingerprint = :crypto.hash(:sha256, cert_der) |> Base.encode16(case: :lower)

    # Extract public key information
    public_key_info = elem(tbs_cert, 7)
    {key_type, key_size} = extract_key_info(public_key_info)

    # Extract Subject Alternative Names (SANs) from extensions
    san = extract_san(tbs_cert)

    {:ok,
     %{
       pem: pem,
       subject: subject,
       issuer: issuer,
       valid_from: valid_from,
       valid_until: valid_until,
       serial_number: serial_number,
       fingerprint_sha256: fingerprint,
       key_type: key_type,
       key_size: key_size,
       san: san
     }}
  rescue
    error ->
      {:error, error}
  end

  # RSA algorithm OID
  @rsa_oid {1, 2, 840, 113_549, 1, 1, 1}
  # EC algorithm OID
  @ec_oid {1, 2, 840, 10_045, 2, 1}
  # Named curve OIDs
  @ec_curves %{
    # P-256 (secp256r1)
    {1, 2, 840, 10_045, 3, 1, 7} => 256,
    # P-384 (secp384r1)
    {1, 3, 132, 0, 34} => 384,
    # P-521 (secp521r1)
    {1, 3, 132, 0, 35} => 521
  }

  # Extract public key type and size
  defp extract_key_info(public_key_info) do
    algorithm = elem(public_key_info, 1)
    public_key = elem(public_key_info, 2)
    algorithm_oid = elem(algorithm, 1)

    extract_key_by_algorithm(algorithm_oid, algorithm, public_key)
  rescue
    error ->
      require Logger
      Logger.debug("Failed to extract key info: #{inspect(error)}")
      {:unknown, 0}
  end

  defp extract_key_by_algorithm(@rsa_oid, _algorithm, public_key) do
    public_key_binary = normalize_public_key_binary(public_key)

    case :public_key.der_decode(:RSAPublicKey, public_key_binary) do
      {:RSAPublicKey, modulus, _exponent} ->
        key_size = modulus |> Integer.digits(2) |> length()
        {:rsa, key_size}

      _ ->
        {:rsa, 0}
    end
  end

  defp extract_key_by_algorithm(@ec_oid, algorithm, public_key) do
    algorithm_params = elem(algorithm, 2)
    key_size = extract_ec_key_size(algorithm_params, public_key)
    {:ec, key_size}
  end

  defp extract_key_by_algorithm(_oid, _algorithm, _public_key), do: {:unknown, 0}

  defp normalize_public_key_binary({_, key_bits}) when is_bitstring(key_bits) do
    for <<bit::1 <- key_bits>>, into: <<>>, do: <<bit::1>>
  end

  defp normalize_public_key_binary(key_binary) when is_binary(key_binary), do: key_binary

  defp normalize_public_key_binary(key_bits) when is_bitstring(key_bits) do
    for <<bit::1 <- key_bits>>, into: <<>>, do: <<bit::1>>
  end

  defp extract_ec_key_size({:namedCurve, curve_oid}, _public_key) do
    Map.get(@ec_curves, curve_oid) || 0
  end

  defp extract_ec_key_size(_, {:ECPoint, point_binary}) when is_binary(point_binary) do
    byte_size(point_binary) * 4
  end

  defp extract_ec_key_size(_, _), do: 0

  # subjectAltName OID
  @subject_alt_name_oid {2, 5, 29, 17}

  # Extract Subject Alternative Names from certificate extensions
  defp extract_san(tbs_cert) do
    extensions = extract_extensions(tbs_cert)

    case find_extension(extensions, @subject_alt_name_oid) do
      nil ->
        nil

      ext_value ->
        parse_san_names(ext_value)
    end
  rescue
    _ -> nil
  end

  defp extract_extensions(tbs_cert) do
    # Extensions are at index 8 in TBSCertificate (0-indexed after record tag)
    case elem(tbs_cert, 8) do
      :asn1_NOVALUE -> []
      extensions when is_list(extensions) -> extensions
      _ -> []
    end
  end

  defp find_extension(extensions, target_oid) do
    Enum.find_value(extensions, fn
      {:Extension, oid, _critical, value} when oid == target_oid -> value
      _ -> nil
    end)
  end

  defp parse_san_names(ext_value) when is_binary(ext_value) do
    case :public_key.der_decode(:SubjectAltName, ext_value) do
      names when is_list(names) ->
        names
        |> Enum.flat_map(fn
          {:dNSName, name} -> [to_string(name)]
          _ -> []
        end)
        |> case do
          [] -> nil
          dns_names -> Enum.join(dns_names, ", ")
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp parse_san_names(_), do: nil

  # Extract subject from certificate
  defp extract_subject(tbs_cert) do
    subject_rdns = elem(tbs_cert, 6)
    format_rdns(subject_rdns)
  end

  # Extract issuer from certificate
  defp extract_issuer(tbs_cert) do
    issuer_rdns = elem(tbs_cert, 4)
    format_rdns(issuer_rdns)
  end

  # Format RDN sequence to string
  defp format_rdns({:rdnSequence, rdns}) do
    rdns
    |> Enum.map(fn rdn_set ->
      Enum.map(rdn_set, fn {_type, oid, value} ->
        case oid_to_name(oid) do
          {:ok, name} -> "#{name}=#{format_value(value)}"
          :error -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(", ")
  end

  # Convert OID to readable name
  defp oid_to_name({2, 5, 4, 3}), do: {:ok, "CN"}
  defp oid_to_name({2, 5, 4, 6}), do: {:ok, "C"}
  defp oid_to_name({2, 5, 4, 7}), do: {:ok, "L"}
  defp oid_to_name({2, 5, 4, 8}), do: {:ok, "ST"}
  defp oid_to_name({2, 5, 4, 10}), do: {:ok, "O"}
  defp oid_to_name({2, 5, 4, 11}), do: {:ok, "OU"}
  defp oid_to_name(_), do: :error

  # Format certificate value
  defp format_value({:utf8String, value}), do: value
  defp format_value({:printableString, value}), do: to_string(value)
  defp format_value(value) when is_binary(value), do: value
  defp format_value(value) when is_list(value), do: List.to_string(value)
  defp format_value(value), do: inspect(value)

  # Extract validity dates
  defp extract_validity({:Validity, not_before, not_after}) do
    {parse_time(not_before), parse_time(not_after)}
  end

  # Parse time from certificate format
  defp parse_time({:utcTime, time_charlist}) do
    # Format: YYMMDDHHMMSSZ
    time_str = to_string(time_charlist)
    parse_utc_time(time_str)
  end

  defp parse_time({:generalTime, time_charlist}) do
    # Format: YYYYMMDDHHMMSSZ
    time_str = to_string(time_charlist)
    parse_general_time(time_str)
  end

  defp parse_utc_time(
         <<yy::binary-2, mm::binary-2, dd::binary-2, hh::binary-2, min::binary-2, ss::binary-2,
           "Z">>
       ) do
    year = String.to_integer(yy)
    # UTCTime uses 2-digit year: 00-49 = 2000-2049, 50-99 = 1950-1999
    full_year = if year < 50, do: 2000 + year, else: 1900 + year

    {:ok, datetime} =
      NaiveDateTime.new(
        full_year,
        String.to_integer(mm),
        String.to_integer(dd),
        String.to_integer(hh),
        String.to_integer(min),
        String.to_integer(ss)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  defp parse_general_time(
         <<yyyy::binary-4, mm::binary-2, dd::binary-2, hh::binary-2, min::binary-2, ss::binary-2,
           "Z">>
       ) do
    {:ok, datetime} =
      NaiveDateTime.new(
        String.to_integer(yyyy),
        String.to_integer(mm),
        String.to_integer(dd),
        String.to_integer(hh),
        String.to_integer(min),
        String.to_integer(ss)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  # Format connection errors for user display
  defp format_connection_error({:not_permitted, _reason}), do: "Destination not permitted"
  defp format_connection_error(:nxdomain), do: "Host not found (DNS resolution failed)"
  defp format_connection_error(:timeout), do: "Connection timeout"
  defp format_connection_error(:econnrefused), do: "Connection refused"
  defp format_connection_error(:ehostunreach), do: "Host unreachable"
  defp format_connection_error(:enetunreach), do: "Network unreachable"

  defp format_connection_error({:tls_alert, {:handshake_failure, _}}),
    do: "TLS handshake failed"

  defp format_connection_error({:tls_alert, alert}), do: "TLS alert: #{inspect(alert)}"
  defp format_connection_error(reason), do: "Connection failed: #{inspect(reason)}"
end
