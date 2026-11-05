defmodule AlterneraProxy.IpBlock do
  @moduledoc """
  An IP address block: an address and a prefix length, written as a CIDR
  block (`203.0.113.0/24`, `2001:db8::/32`) or a bare address, which is its
  own single-address block (`/32`, `/128`).

  `AlterneraProxy.TrustedProxies` parses `WEB_TRUSTED_PROXIES` with it, and
  a proxy user's `allowed_networks` are blocks of this form
  (`Proxy.CallerNetworks`).

  An IPv4-mapped IPv6 address (`::ffff:10.0.0.1`) is the same host as its
  IPv4 form, and a dual-stack listener reports peers either way, so both an
  address and a block are folded to IPv4 before they are compared.
  """

  @type t :: {:inet.ip_address(), non_neg_integer()}

  @doc """
  Parses `entry`, an address or a CIDR block. The block keeps the address
  as written; `to_string/1` gives the canonical form, with the host bits
  cleared.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(entry) when is_binary(entry) do
    entry = String.trim(entry)

    {address, prefix} =
      case String.split(entry, "/", parts: 2) do
        [address] -> {address, nil}
        [address, prefix] -> {address, prefix}
      end

    case {parse_address(address), prefix} do
      {nil, _} -> {:error, "#{inspect(entry)} is not an IP address or CIDR block"}
      {ip, nil} -> {:ok, {ip, full_prefix(ip)}}
      {ip, prefix} -> parse_prefix(prefix, ip, entry)
    end
  end

  def parse(entry), do: {:error, "#{inspect(entry)} is not an IP address or CIDR block"}

  defp parse_prefix(prefix, ip, entry) do
    max = full_prefix(ip)

    case Integer.parse(prefix) do
      {length, ""} when length >= 0 and length <= max -> {:ok, {ip, length}}
      _ -> {:error, "#{inspect(entry)} has a prefix length outside 0..#{max}"}
    end
  end

  @doc """
  The address `value` (a string or an `:inet` tuple), folded to IPv4 when it
  is IPv4-mapped; nil when it is not an address.
  """
  @spec parse_address(String.t() | :inet.ip_address() | nil) :: :inet.ip_address() | nil
  def parse_address(value) when is_binary(value) do
    case value
         |> String.trim()
         |> strip_brackets()
         |> String.to_charlist()
         |> :inet.parse_address() do
      {:ok, ip} -> normalize(ip)
      {:error, _} -> nil
    end
  end

  def parse_address(ip) when is_tuple(ip) and tuple_size(ip) in [4, 8], do: normalize(ip)
  def parse_address(_), do: nil

  # A bracketed literal is how a port-carrying IPv6 entry is written; the port
  # itself is not part of the address and is dropped by the parse.
  defp strip_brackets("[" <> rest) do
    rest |> String.split("]", parts: 2) |> hd()
  end

  defp strip_brackets(value), do: value

  defp normalize({0, 0, 0, 0, 0, 0xFFFF, ab, cd}) do
    <<a, b>> = <<ab::16>>
    <<c, d>> = <<cd::16>>
    {a, b, c, d}
  end

  defp normalize(ip), do: ip

  @doc "Whether the address `ip` (a string or a tuple) is in any of `blocks`."
  @spec member?(String.t() | :inet.ip_address() | nil, [t()]) :: boolean()
  def member?(ip, blocks) do
    case parse_address(ip) do
      nil -> false
      ip -> Enum.any?(blocks, fn {block, prefix} -> in_block?(ip, block, prefix) end)
    end
  end

  defp in_block?(ip, block, prefix) when tuple_size(ip) == tuple_size(block) do
    bits = bit_size_of(ip)
    <<ip_prefix::bitstring-size(^prefix), _::bitstring>> = encode(ip, bits)
    <<block_prefix::bitstring-size(^prefix), _::bitstring>> = encode(block, bits)
    ip_prefix == block_prefix
  end

  defp in_block?(_ip, _block, _prefix), do: false

  @doc """
  The canonical text of `block`: the address with its host bits cleared,
  and the prefix length unless the block is a single address.
  """
  @spec to_string(t()) :: String.t()
  def to_string({ip, prefix}) do
    bits = bit_size_of(ip)
    total = tuple_size(ip) * bits
    <<network::bitstring-size(^prefix), _::bitstring>> = encode(ip, bits)
    padded = <<network::bitstring, 0::size(total - prefix)>>
    address = for(<<part::size(^bits) <- padded>>, do: part) |> List.to_tuple()
    text = address |> :inet.ntoa() |> List.to_string()

    if prefix == total, do: text, else: "#{text}/#{prefix}"
  end

  defp full_prefix(ip) when tuple_size(ip) == 4, do: 32
  defp full_prefix(ip) when tuple_size(ip) == 8, do: 128

  defp bit_size_of(ip) when tuple_size(ip) == 4, do: 8
  defp bit_size_of(ip) when tuple_size(ip) == 8, do: 16

  defp encode(ip, bits) do
    ip
    |> Tuple.to_list()
    |> Enum.reduce(<<>>, fn part, acc -> <<acc::bitstring, part::size(bits)>> end)
  end
end
