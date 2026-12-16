defmodule Alternera.Proxy.TlsHandshakeParser do
  @moduledoc """
  Pure binary parser for TLS handshake messages (ClientHello, ServerHello, Certificate).

  Used to extract TLS metadata from passthrough CONNECT tunnels where the proxy
  does not terminate TLS. The ClientHello and ServerHello flow through the tunnel
  in cleartext before encryption begins.
  """

  alias Alternera.SSL.CertificateExtractor
  alias Alternera.SSL.KeyExchange

  # TLS content types
  @handshake 22

  # Handshake types
  @client_hello 1
  @server_hello 2
  @certificate 11

  # Extension types
  @ext_sni 0
  @ext_supported_groups 10
  @ext_alpn 16
  @ext_supported_versions 43
  @ext_key_share 51

  @doc """
  Parse a TLS ClientHello from raw bytes.

  Returns `{:ok, map}` with parsed metadata or `:error`.

  The returned map contains:
  - `:sni_hostname` - Server Name Indication hostname (or nil)
  - `:supported_versions` - List of TLS version strings (e.g. ["TLS 1.3", "TLS 1.2"])
  - `:alpn_protocols` - List of ALPN protocol strings (e.g. ["h2", "http/1.1"])
  - `:supported_groups` - The key-exchange groups offered, by IANA name, GREASE
    values left out (e.g. ["X25519MLKEM768", "x25519"])
  """
  @spec parse_client_hello(binary()) :: {:ok, map()} | :error
  def parse_client_hello(data) do
    with {:ok, handshake_data} <- extract_handshake_records(data),
         {:ok, body} <- extract_handshake_body(handshake_data, @client_hello) do
      parse_client_hello_body(body)
    end
  rescue
    _ -> :error
  end

  @doc """
  Parse a TLS ServerHello from raw bytes.

  Returns `{:ok, map}` with parsed metadata or `:error`.

  The returned map contains:
  - `:tls_version` - Negotiated TLS version string (e.g. "TLS 1.3")
  - `:cipher_suite` - Cipher suite name string
  - `:alpn_protocol` - Negotiated ALPN protocol (or nil)
  - `:key_exchange` - The key-exchange group the server chose, by IANA name,
    from its key_share (TLS 1.3 only; nil for TLS 1.2, whose group travels in
    the later ServerKeyExchange)
  """
  @spec parse_server_hello(binary()) :: {:ok, map()} | :error
  def parse_server_hello(data) do
    with {:ok, handshake_data} <- extract_handshake_records(data),
         {:ok, body} <- extract_handshake_body(handshake_data, @server_hello) do
      parse_server_hello_body(body)
    end
  rescue
    _ -> :error
  end

  @doc """
  Parse server certificates from a TLS handshake (TLS 1.2 only).

  In TLS 1.3, the Certificate message is inside encrypted ApplicationData and
  cannot be extracted from passthrough traffic.

  Returns `{:ok, [cert_info]}` where each cert_info is a map from
  `CertificateExtractor.parse_certificate/1`, or `:error`.
  """
  @spec parse_server_certificates(binary()) :: {:ok, [map()]} | :error
  def parse_server_certificates(data) do
    with {:ok, handshake_data} <- extract_handshake_records(data),
         {:ok, body} <- extract_handshake_body(handshake_data, @certificate) do
      parse_certificate_body(body)
    end
  rescue
    _ -> :error
  end

  # --- TLS Record Layer ---

  # Extract and concatenate all handshake record payloads from a TLS data stream.
  # A single TCP read may contain multiple TLS records.
  defp extract_handshake_records(data) do
    case collect_handshake_fragments(data, <<>>) do
      <<>> -> :error
      fragments -> {:ok, fragments}
    end
  end

  defp collect_handshake_fragments(
         <<@handshake, _major, _minor, length::16, fragment::binary-size(length), rest::binary>>,
         acc
       ) do
    collect_handshake_fragments(rest, acc <> fragment)
  end

  # Non-handshake record or insufficient data — stop collecting
  defp collect_handshake_fragments(_rest, acc), do: acc

  # --- Handshake Message Extraction ---

  # Find a specific handshake message type within concatenated handshake data.
  # Handshake messages: <<type, length::24, body::binary-size(length), ...>>
  defp extract_handshake_body(
         <<type, length::24, body::binary-size(length), _rest::binary>>,
         type
       ) do
    {:ok, body}
  end

  defp extract_handshake_body(
         <<_type, length::24, _body::binary-size(length), rest::binary>>,
         target_type
       ) do
    extract_handshake_body(rest, target_type)
  end

  defp extract_handshake_body(_, _), do: :error

  # --- ClientHello Parsing ---

  defp parse_client_hello_body(body) do
    <<_major, _minor, _random::binary-size(32), rest::binary>> = body

    # Session ID
    <<sid_len, rest::binary>> = rest
    <<_sid::binary-size(^sid_len), rest::binary>> = rest

    # Cipher suites
    <<cs_len::16, rest::binary>> = rest
    <<_cipher_suites::binary-size(^cs_len), rest::binary>> = rest

    # Compression methods
    <<comp_len, rest::binary>> = rest
    <<_comp::binary-size(^comp_len), rest::binary>> = rest

    # Extensions
    extensions =
      case rest do
        <<ext_len::16, ext_data::binary-size(ext_len), _::binary>> ->
          parse_extensions(ext_data)

        _ ->
          %{}
      end

    {:ok,
     %{
       sni_hostname: extensions[:sni_hostname],
       supported_versions: extensions[:supported_versions] || [],
       alpn_protocols: extensions[:alpn_protocols] || [],
       supported_groups: Enum.map(extensions[:supported_groups] || [], &KeyExchange.name/1)
     }}
  end

  # --- ServerHello Parsing ---

  defp parse_server_hello_body(body) do
    <<major, minor, _random::binary-size(32), rest::binary>> = body

    # Session ID
    <<sid_len, rest::binary>> = rest
    <<_sid::binary-size(^sid_len), rest::binary>> = rest

    # Cipher suite (2 bytes)
    <<cipher_byte1, cipher_byte2, rest::binary>> = rest

    # Compression method (1 byte)
    <<_compression, rest::binary>> = rest

    # Extensions
    extensions =
      case rest do
        <<ext_len::16, ext_data::binary-size(ext_len), _::binary>> ->
          parse_extensions(ext_data)

        _ ->
          %{}
      end

    # TLS version: prefer supported_versions extension (TLS 1.3 uses this)
    tls_version =
      case extensions[:supported_versions] do
        [version | _] -> version
        _ -> format_tls_version(major, minor)
      end

    cipher_name = format_cipher_suite(<<cipher_byte1, cipher_byte2>>)

    {:ok,
     %{
       tls_version: tls_version,
       cipher_suite: cipher_name,
       alpn_protocol: extensions[:alpn_protocol],
       key_exchange: server_key_share_group(extensions[:key_share_data])
     }}
  end

  # --- Certificate Parsing ---

  defp parse_certificate_body(<<certs_len::24, certs_data::binary-size(certs_len), _::binary>>) do
    certs = extract_cert_chain(certs_data, [])

    parsed =
      Enum.reduce_while(certs, [], fn cert_der, acc ->
        case CertificateExtractor.parse_certificate(cert_der) do
          {:ok, info} -> {:cont, [info | acc]}
          {:error, _} -> {:cont, acc}
        end
      end)

    {:ok, Enum.reverse(parsed)}
  end

  defp parse_certificate_body(_), do: :error

  defp extract_cert_chain(<<cert_len::24, cert::binary-size(cert_len), rest::binary>>, acc) do
    extract_cert_chain(rest, [cert | acc])
  end

  defp extract_cert_chain(_, acc), do: Enum.reverse(acc)

  # --- Extension Parsing ---

  defp parse_extensions(data), do: parse_extensions(data, %{})

  defp parse_extensions(<<type::16, len::16, ext_data::binary-size(len), rest::binary>>, acc) do
    acc = parse_extension(type, ext_data, acc)
    parse_extensions(rest, acc)
  end

  defp parse_extensions(_, acc), do: acc

  # SNI extension (type 0)
  defp parse_extension(@ext_sni, data, acc) do
    case data do
      <<_list_len::16, 0, name_len::16, hostname::binary-size(name_len), _::binary>> ->
        Map.put(acc, :sni_hostname, hostname)

      _ ->
        acc
    end
  end

  # ALPN extension (type 16)
  defp parse_extension(@ext_alpn, data, acc) do
    case data do
      <<list_len::16, proto_list::binary-size(list_len), _::binary>> ->
        protocols = parse_alpn_list(proto_list, [])

        case protocols do
          # ServerHello has single ALPN
          [single] -> Map.merge(acc, %{alpn_protocol: single, alpn_protocols: protocols})
          # ClientHello has multiple
          _ -> Map.put(acc, :alpn_protocols, protocols)
        end

      _ ->
        acc
    end
  end

  # Supported Versions extension (type 43)
  defp parse_extension(@ext_supported_versions, data, acc) do
    case data do
      # ClientHello: list of versions
      <<list_len, versions::binary-size(list_len), _::binary>> when list_len > 2 ->
        parsed = parse_version_list(versions, [])
        Map.put(acc, :supported_versions, parsed)

      # ClientHello with exactly one version pair in list format
      <<list_len, versions::binary-size(list_len), _::binary>> when list_len == 2 ->
        parsed = parse_version_list(versions, [])
        Map.put(acc, :supported_versions, parsed)

      # ServerHello: single version (no list length prefix)
      <<major, minor>> ->
        Map.put(acc, :supported_versions, [format_tls_version(major, minor)])

      _ ->
        acc
    end
  end

  # Supported Groups extension (type 10), sent by the client: the groups it
  # can use for the key exchange. GREASE values (RFC 8701, 0x?A?A) say
  # nothing about the client and are dropped.
  defp parse_extension(@ext_supported_groups, data, acc) do
    case data do
      <<list_len::16, groups::binary-size(list_len), _::binary>> ->
        ids = for <<id::16 <- groups>>, not grease?(id), do: id
        Map.put(acc, :supported_groups, ids)

      _ ->
        acc
    end
  end

  # Key Share extension (type 51). Kept raw: a ClientHello's is a list of
  # shares, a ServerHello's (and a HelloRetryRequest's) starts with the one
  # group the server chose, so only the ServerHello parse reads it.
  defp parse_extension(@ext_key_share, data, acc), do: Map.put(acc, :key_share_data, data)

  defp parse_extension(_type, _data, acc), do: acc

  defp server_key_share_group(<<group::16, _::binary>>), do: KeyExchange.name(group)
  defp server_key_share_group(_), do: nil

  defp grease?(id), do: Bitwise.band(id, 0x0F0F) == 0x0A0A and div(id, 256) == rem(id, 256)

  # --- ALPN List Parsing ---

  defp parse_alpn_list(<<len, proto::binary-size(len), rest::binary>>, acc) do
    parse_alpn_list(rest, [proto | acc])
  end

  defp parse_alpn_list(_, acc), do: Enum.reverse(acc)

  # --- Version List Parsing ---

  defp parse_version_list(<<major, minor, rest::binary>>, acc) do
    parse_version_list(rest, [format_tls_version(major, minor) | acc])
  end

  defp parse_version_list(_, acc), do: Enum.reverse(acc)

  # --- Formatting Helpers ---

  defp format_tls_version(3, 4), do: "TLS 1.3"
  defp format_tls_version(3, 3), do: "TLS 1.2"
  defp format_tls_version(3, 2), do: "TLS 1.1"
  defp format_tls_version(3, 1), do: "TLS 1.0"
  defp format_tls_version(major, minor), do: "TLS #{major - 2}.#{minor}"

  defp format_cipher_suite(<<_byte1, _byte2>> = suite_bin) do
    suite_map = :ssl_cipher_format.suite_bin_to_map(suite_bin)
    :ssl_cipher_format.suite_map_to_str(suite_map) |> to_string()
  rescue
    _ -> "0x#{Base.encode16(suite_bin)}"
  catch
    _, _ -> "0x#{Base.encode16(suite_bin)}"
  end
end
