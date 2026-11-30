defmodule AlterneraProxy.HeaderUtils do
  @moduledoc """
  Shared utilities for working with HTTP headers.
  Provides case-insensitive header lookups for both map and list formats.
  """

  import Bitwise, only: [bor: 2]

  # One ASCII byte lower-cased, inline: no call, so eight bytes cost one
  # reduction in `ascii_down/2`.
  defmacrop lower(c) do
    quote do
      if unquote(c) >= ?A and unquote(c) <= ?Z, do: unquote(c) + 32, else: unquote(c)
    end
  end

  defguardp lower_ascii(c) when c < ?A or (c > ?Z and c < 128)

  @doc """
  `String.downcase/1`, for the text the proxy lower-cases on every request:
  header names and the short header values it compares (`keep-alive`,
  `chunked`).

  The result is the one `String.downcase/1` gives, for every binary. What
  differs is the work: `String.downcase/1` walks the text a code point at a
  time and builds a new binary whatever it holds, and a request head was
  lower-cased about 300 times that way, some 5,000 calls. Here a text that
  is already lower-case ASCII comes back as it is, after a scan that takes
  eight bytes a step; ASCII with capitals is rebuilt eight bytes a step;
  only a text with a byte past 127 goes to `String.downcase/1`.
  """
  @spec downcase(binary()) :: binary()
  def downcase(text) when is_binary(text), do: scan_lower(text, text)

  defp scan_lower(<<a, b, c, d, e, f, g, h, rest::binary>>, text)
       when lower_ascii(a) and lower_ascii(b) and lower_ascii(c) and lower_ascii(d) and
              lower_ascii(e) and lower_ascii(f) and lower_ascii(g) and lower_ascii(h),
       do: scan_lower(rest, text)

  defp scan_lower(<<a, b, c, d, rest::binary>>, text)
       when lower_ascii(a) and lower_ascii(b) and lower_ascii(c) and lower_ascii(d),
       do: scan_lower(rest, text)

  defp scan_lower(<<a, rest::binary>>, text) when lower_ascii(a), do: scan_lower(rest, text)
  defp scan_lower(<<>>, text), do: text
  defp scan_lower(_capital_or_wide, text), do: ascii_down(text, text, <<>>)

  defp ascii_down(<<a, b, c, d, e, f, g, h, rest::binary>>, text, acc)
       when bor(bor(bor(a, b), bor(c, d)), bor(bor(e, f), bor(g, h))) < 128 do
    ascii_down(
      rest,
      text,
      <<acc::binary, lower(a), lower(b), lower(c), lower(d), lower(e), lower(f), lower(g),
        lower(h)>>
    )
  end

  defp ascii_down(<<a, b, c, d, rest::binary>>, text, acc)
       when bor(bor(a, b), bor(c, d)) < 128,
       do: ascii_down(rest, text, <<acc::binary, lower(a), lower(b), lower(c), lower(d)>>)

  defp ascii_down(<<a, rest::binary>>, text, acc) when a < 128,
    do: ascii_down(rest, text, <<acc::binary, lower(a)>>)

  defp ascii_down(<<>>, _text, acc), do: acc
  defp ascii_down(_wide, text, _acc), do: String.downcase(text)

  @doc """
  `String.downcase(text, :ascii)`, with `downcase/1`'s shortcuts: `A` to
  `Z` lower-cased and every other byte kept, a text without a capital
  handed back as it is.
  """
  @spec downcase_ascii(binary()) :: binary()
  def downcase_ascii(text) when is_binary(text), do: scan_capital(text, text)

  defguardp no_capital(c) when c < ?A or c > ?Z

  defp scan_capital(<<a, b, c, d, e, f, g, h, rest::binary>>, text)
       when no_capital(a) and no_capital(b) and no_capital(c) and no_capital(d) and
              no_capital(e) and no_capital(f) and no_capital(g) and no_capital(h),
       do: scan_capital(rest, text)

  defp scan_capital(<<a, rest::binary>>, text) when no_capital(a), do: scan_capital(rest, text)
  defp scan_capital(<<>>, text), do: text
  defp scan_capital(_capital, text), do: bytes_down(text, <<>>)

  defp bytes_down(<<a, b, c, d, e, f, g, h, rest::binary>>, acc) do
    bytes_down(
      rest,
      <<acc::binary, lower(a), lower(b), lower(c), lower(d), lower(e), lower(f), lower(g),
        lower(h)>>
    )
  end

  defp bytes_down(<<a, rest::binary>>, acc), do: bytes_down(rest, <<acc::binary, lower(a)>>)
  defp bytes_down(<<>>, acc), do: acc

  @doc """
  `String.trim/1`, for a header name or value cut out of a head. A text
  that starts and ends with a printable ASCII byte has nothing to trim and
  comes back as it is; any other goes to `String.trim/1`.
  """
  @spec trim(binary()) :: binary()
  def trim(<<first, _rest::binary>> = text) when first > 32 and first < 127 do
    last = :binary.last(text)
    if last > 32 and last < 127, do: text, else: String.trim(text)
  end

  def trim(text) when is_binary(text), do: String.trim(text)

  @doc """
  The search pattern for the line end of a head (`"\r\n"`), compiled once
  for the node (`:binary.compile_pattern/1`).

  `:binary.split/3` and `:binary.match/2` given a binary compile it into a
  search pattern on every call, and a request head is split and searched
  some 270 times on its way through: a native sample of a load run had
  about 4 % of the schedulers' busy time in that compiling. The compiled
  pattern is kept in `:persistent_term`, which a process reads without
  copying it.
  """
  @spec crlf() :: :binary.cp()
  def crlf, do: pattern(:crlf, "\r\n")

  @doc "The search pattern for `\":\"`, compiled once (`crlf/0`)."
  @spec colon() :: :binary.cp()
  def colon, do: pattern(:colon, ":")

  @doc "The search pattern for `\",\"`, compiled once (`crlf/0`)."
  @spec comma() :: :binary.cp()
  def comma, do: pattern(:comma, ",")

  @doc """
  The search pattern for `text`, compiled once (`crlf/0`) and kept under
  `name`. For a module's own fixed patterns: `name` is an atom the module
  owns, and `text` the same on every call.
  """
  @spec pattern(atom(), binary() | [binary()]) :: :binary.cp()
  def pattern(name, text) when is_atom(name) do
    key = {__MODULE__, :pattern, name}

    case :persistent_term.get(key, nil) do
      nil ->
        compiled = :binary.compile_pattern(text)
        :persistent_term.put(key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  @doc """
  Whether `name` is the header `lower_name`, which the caller gives in
  lower case. Names of another length are told apart by their size alone,
  without lower-casing `name`.
  """
  @spec name?(binary(), binary()) :: boolean()
  def name?(name, lower_name) when is_binary(name) and is_binary(lower_name),
    do: byte_size(name) == byte_size(lower_name) and downcase(name) == lower_name

  @doc """
  Looks up a header value by name, case-insensitively.

  Supports headers stored as maps (`%{"Content-Type" => "text/html"}`)
  or keyword/tuple lists (`[{"Content-Type", "text/html"}]`).

  Returns the string value if found, or `nil` if not found or headers is `nil`.
  """
  @spec get_header_case_insensitive(map() | list() | nil, String.t()) :: String.t() | nil
  def get_header_case_insensitive(nil, _name), do: nil

  def get_header_case_insensitive(headers, name) when is_map(headers) or is_list(headers) do
    downcased = downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if downcase(to_string(k)) == downcased, do: to_string(v)
    end)
  end

  def get_header_case_insensitive(_headers, _name), do: nil

  @doc """
  Writes `value` under `name`, reusing the casing of an existing entry.

  Headers are stored with their original casing, so a plain `Map.put/3` with a
  canonical name adds a second entry when the map already carries the header
  spelled differently. This replaces in place instead, and falls back to `name`
  when the header is absent.

  A map that already holds the header under several spellings — the state a
  plain `Map.put/3` used to create — comes back holding it once, under the first
  spelling. Leaving the others would keep a stale value that a replay then sends
  alongside the new one.
  """
  @spec put_header_case_insensitive(map() | nil, String.t(), String.t()) :: map()
  def put_header_case_insensitive(nil, name, value), do: %{name => value}

  def put_header_case_insensitive(headers, name, value) when is_map(headers) do
    downcased = downcase(name)

    existing =
      for {key, _value} <- headers, downcase(to_string(key)) == downcased, do: key

    headers
    |> Map.drop(existing)
    |> Map.put(List.first(existing) || name, value)
  end
end
