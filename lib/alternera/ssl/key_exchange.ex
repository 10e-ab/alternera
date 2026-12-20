defmodule Alternera.SSL.KeyExchange do
  @moduledoc """
  Names and classifies the key-exchange group a TLS handshake used.

  A connection row records the group by its IANA name (`X25519MLKEM768`,
  `x25519`, `secp256r1`), whichever way it was learned: from OTP's
  `:ssl.connection_information/2` (`:selected_group`, an atom), or from the
  group id in a ServerHello the passthrough tunnel reads (an integer from the
  TLS Supported Groups registry).

  A group is **post-quantum** when it includes ML-KEM, alone or in a hybrid
  with a classical curve: recorded traffic stays safe from a quantum computer
  that breaks the classical part. Every other group is **classical**. A TLS
  1.2 handshake is always classical: the hybrids exist only in TLS 1.3.
  """

  # TLS Supported Groups registry (IANA), the values this module names.
  @groups_by_id %{
    0x0017 => "secp256r1",
    0x0018 => "secp384r1",
    0x0019 => "secp521r1",
    0x001D => "x25519",
    0x001E => "x448",
    0x001F => "brainpoolP256r1tls13",
    0x0020 => "brainpoolP384r1tls13",
    0x0021 => "brainpoolP512r1tls13",
    0x0100 => "ffdhe2048",
    0x0101 => "ffdhe3072",
    0x0102 => "ffdhe4096",
    0x0103 => "ffdhe6144",
    0x0104 => "ffdhe8192",
    0x0200 => "MLKEM512",
    0x0201 => "MLKEM768",
    0x0202 => "MLKEM1024",
    0x11EB => "SecP256r1MLKEM768",
    0x11EC => "X25519MLKEM768",
    0x11ED => "SecP384r1MLKEM1024",
    # The pre-standard hybrid browsers shipped before X25519MLKEM768.
    0x6399 => "X25519Kyber768Draft00"
  }

  @tls13_spellings ["TLS 1.3", "TLSv1.3"]

  # OTP's atoms for the groups whose IANA spelling differs from the atom.
  @groups_by_atom %{
    x25519mlkem768: "X25519MLKEM768",
    secp256r1mlkem768: "SecP256r1MLKEM768",
    secp384r1mlkem1024: "SecP384r1MLKEM1024",
    mlkem512: "MLKEM512",
    mlkem768: "MLKEM768",
    mlkem1024: "MLKEM1024"
  }

  @doc """
  The IANA name of a group, from OTP's atom or the registry's id; `nil` when
  there is none (`:undefined`, `nil`). An id this module does not know is
  named by its hex value (`0x2a2a`), so a GREASE value or a new group shows
  as what it is rather than vanishing. Any other term is `nil` too: a TLS
  1.2 ClientHello's curves reach the reverse listener as OIDs
  (`{1, 2, 840, 10_045, 3, 1, 7}`), none of them post-quantum, and naming
  must not crash the handshake that offered them.
  """
  @spec name(term()) :: String.t() | nil
  def name(nil), do: nil
  def name(:undefined), do: nil
  def name(group) when is_atom(group), do: Map.get(@groups_by_atom, group, Atom.to_string(group))

  def name(id) when is_integer(id) and id >= 0,
    do: Map.get(@groups_by_id, id, "0x" <> String.pad_leading(Integer.to_string(id, 16), 4, "0"))

  def name(_other), do: nil

  @doc """
  The IANA names of the groups a dialed socket offered in its hello, best
  first, from `:ssl.connection_information/2`'s `:supported_groups`, which
  OTP reports as the options the handshake ran with: a plain list, or the
  `{:supported_groups, list}` record when no list was given and its default
  applied. `nil` when it reports none (a TLS 1.2-only dial offers curves,
  not groups).
  """
  @spec offered_names(term()) :: [String.t()] | nil
  def offered_names({:supported_groups, groups}), do: offered_names(groups)

  def offered_names([_ | _] = groups) do
    case groups |> Enum.map(&name/1) |> Enum.reject(&is_nil/1) do
      [] -> nil
      names -> names
    end
  end

  def offered_names(_other), do: nil

  @doc "Whether a group (an IANA name, OTP atom or registry id) includes ML-KEM or Kyber."
  @spec post_quantum?(term()) :: boolean()
  def post_quantum?(nil), do: false

  def post_quantum?(group) when is_binary(group) do
    down = String.downcase(group)
    String.contains?(down, "mlkem") or String.contains?(down, "kyber")
  end

  def post_quantum?(group), do: post_quantum?(name(group))

  @doc "Whether any group of a client's offer is post-quantum; `nil` for no offer."
  @spec offers_post_quantum?([term()] | nil) :: boolean() | nil
  def offers_post_quantum?(groups) when is_list(groups) and groups != [],
    do: Enum.any?(groups, &post_quantum?/1)

  def offers_post_quantum?(_), do: nil

  @doc """
  How a connection stands, from its recorded TLS version and group:
  `:post_quantum`; `:classical` (TLS 1.3 with a classical group); `:tls12`
  (TLS 1.2 or older, always classical, recorded group or not); or `nil` when
  there was no TLS, or a TLS 1.3 row recorded no group (a row from before
  the group was recorded), so nothing is claimed.
  """
  @spec kind(String.t() | nil, String.t() | nil) :: :post_quantum | :classical | :tls12 | nil
  def kind(tls_version, group) do
    cond do
      tls_version in [nil, ""] -> nil
      post_quantum?(group) -> :post_quantum
      tls13?(tls_version) and group in [nil, ""] -> nil
      tls13?(tls_version) -> :classical
      true -> :tls12
    end
  end

  @doc "Whether a recorded TLS version is 1.3, in either spelling the rows use."
  @spec tls13?(String.t() | nil) :: boolean()
  def tls13?(tls_version), do: tls_version in @tls13_spellings

  @doc "The TLS 1.3 spellings the rows use: inbound `TLS 1.3`, outbound `TLSv1.3`."
  @spec tls13_spellings() :: [String.t()]
  def tls13_spellings, do: @tls13_spellings

  @doc """
  The word the Monitor's pill shows for a `kind/2`. TLS 1.2 reads
  "Classical" like a classical TLS 1.3 group: it has no post-quantum key
  exchange, and the TLS column beside it gives the version.
  """
  @spec label(:post_quantum | :classical | :tls12 | nil) :: String.t() | nil
  def label(:post_quantum), do: "Post-quantum"
  def label(:classical), do: "Classical"
  def label(:tls12), do: "Classical"
  def label(nil), do: nil

  @doc """
  How a live connection stands, in the words a `key_exchange` pipeline
  condition compares (`Matching.Conditions`): `"post_quantum"`,
  `"classical"` (TLS 1.3 with a classical group), `"tls12"` (TLS 1.2 or
  older) or `"none"` (a plain TCP socket). `nil` when it cannot be told: a
  TLS socket that no longer answers, a TLS 1.3 one that reports no group,
  or a term that is neither.

  Asked once per connection: a door keeps the answer for every request on
  it, and an upstream connection keeps it for every exchange it carries.
  """
  @spec condition_value(term()) :: String.t() | nil
  def condition_value(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket do
    case :ssl.connection_information(socket, [:protocol, :selected_group]) do
      {:ok, info} -> protocol_value(info[:protocol], info[:selected_group])
      {:error, _reason} -> nil
    end
  catch
    # A socket whose connection process has gone.
    :exit, _reason -> nil
  end

  # A plain gen_tcp socket is a port: no TLS on it.
  def condition_value(socket) when is_port(socket), do: "none"

  # Anything else (nil, a transport this module does not know) cannot be
  # told, rather than read as no TLS.
  def condition_value(_unknown), do: nil

  @doc """
  `condition_value/1` from a recorded connection row's TLS version and
  group (a preview or replay of a recorded exchange): no TLS version is
  `"none"`; a TLS 1.3 row with no group recorded is `nil`.
  """
  @spec recorded_condition_value(String.t() | nil, String.t() | nil) :: String.t() | nil
  def recorded_condition_value(tls_version, _group) when tls_version in [nil, ""], do: "none"

  def recorded_condition_value(tls_version, group),
    do: kind_value(kind(tls_version, group))

  defp protocol_value(:"tlsv1.3", group) do
    cond do
      group in [nil, :undefined] -> nil
      post_quantum?(group) -> "post_quantum"
      true -> "classical"
    end
  end

  defp protocol_value(protocol, _group) when is_atom(protocol) and not is_nil(protocol),
    do: "tls12"

  defp protocol_value(_protocol, _group), do: nil

  defp kind_value(nil), do: nil
  defp kind_value(kind), do: Atom.to_string(kind)
end
