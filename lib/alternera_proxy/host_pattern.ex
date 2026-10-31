defmodule AlterneraProxy.HostPattern do
  @moduledoc """
  One host-pattern grammar and one matcher for every place a tenant names
  hosts: pipelines, test conditions, the ignored/recorded/large-payload
  lists, the TLS skip-verification list, upstream client-certificate host
  lists, auth profiles and reverse sites.

  ## Grammar

  A pattern is trimmed, downcased and stripped of one trailing dot, and an
  optional `:port` suffix is split off (`HttpUtils.parse_host_port/1`, so
  `[::1]:8443` keeps the colons of the address). What is left parses to
  one of four tiers:

    * `:any` — `nil`, `""`, `"*"`, `".*"` and `"^.*$"`. `to_string/1`
      writes it as `nil`.
    * `{:exact, host, port}` — dot-joined labels of
      `[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?`, at most 253 bytes, or an IPv4
      or IPv6 literal (IPv6 brackets stripped, the address in
      `:inet.ntoa/1` form).
    * `{:suffix, suffix, port}` — `"*."` followed by one or more valid
      labels without `*`. It matches every host below the suffix at any
      depth and never the suffix itself. A suffix whose last label is all
      digits is the tail of an IPv4 address, not a DNS suffix, so `*.0.0.1`
      is not a suffix (it is a glob, below).
    * `{:pattern, regex, port}` — a regular expression when the text starts
      with `^` (at most 512 bytes, compiled case-insensitively, not
      downcased, so `\\D` keeps its meaning), or a glob for any other `*`:
      escaped, `*` becomes `.*`, anchored and case-insensitive, as
      `Pipelines.Matcher` compiled it. Every label of a glob must still be a
      valid label with its `*`s read as letters, `**` is refused, and a glob
      holds at most four `*`. Both compile through `RegexCache` and match
      under its ReDoS limit.

  `"*:8443"` (any host, one port) is the pattern tier with `^.*$`, since
  `:any` carries no port.

  ## Match

  The request host is normalised the same way (`normalize/1`); a port it
  carries (`ms.com:443`) is used when the caller passes none. A pattern
  with a port matches only that request port, and never a request whose
  port is unknown. A `nil` or empty host matches only `:any`.

  ## Cost and caching

  `parse/1` is not memoised. Exact and suffix patterns parse with binary
  matching only (no regex, no ETS), which measured at roughly a
  microsecond, cheap enough to call per request; the pattern tier's regex
  is cached by `RegexCache` in `:pipelines_cache`. Adopters on hot paths
  hold parsed patterns or a `HostPattern.Index` in their own cache entry
  anyway, so a second global cache would only add a table to invalidate.
  """

  require Logger

  alias AlterneraProxy.Proxy.HttpUtils
  alias AlterneraProxy.RegexCache

  @type port_number :: pos_integer() | nil
  @type tier :: :any | :exact | :suffix | :pattern
  @type parsed ::
          :any
          | {:exact, String.t(), port_number()}
          | {:suffix, String.t(), port_number()}
          | {:pattern, Regex.t(), port_number()}

  @all_tiers [:any, :exact, :suffix, :pattern]
  @max_hostname_bytes 253
  @max_glob_stars 4
  @max_regex_bytes 512
  @max_label_bytes 63
  @any_texts ["", "*", ".*", "^.*$"]

  # ── parse ────────────────────────────────────────────────────────────

  @doc """
  Parses a host pattern. See the moduledoc for the grammar.

      iex> AlterneraProxy.HostPattern.parse("*.MS.com.")
      {:ok, {:suffix, "ms.com", nil}}

      iex> AlterneraProxy.HostPattern.parse("api.ms.com:8443")
      {:ok, {:exact, "api.ms.com", 8443}}

      iex> AlterneraProxy.HostPattern.parse("ms..com")
      {:error, :syntax}
  """
  @spec parse(String.t() | nil) :: {:ok, parsed()} | {:error, :syntax}
  def parse(nil), do: {:ok, :any}

  def parse(pattern) when is_binary(pattern) do
    case String.trim(pattern) do
      text when text in @any_texts -> {:ok, :any}
      "^" <> _ = text -> parse_regex(text)
      text -> parse_host_text(String.downcase(text))
    end
  end

  def parse(_other), do: {:error, :syntax}

  # A host is at most 253 bytes; a regex matching one needs nothing near
  # twice that. The cap bounds what an operator-written pattern can make the
  # regex engine do before RegexCache's step limit is even reached.
  defp parse_regex(text) do
    {source, port} = split_regex_port(text)

    with true <- byte_size(source) <= @max_regex_bytes,
         :ok <- check_port(port),
         {:ok, regex} <- RegexCache.compile(source, "i") do
      {:ok, {:pattern, regex, port}}
    else
      _ -> {:error, :syntax}
    end
  end

  # A regex carries a port only as a trailing `:digits` after something,
  # the rule `Pipelines.Matcher` had (`^(.+):(\d+)$`).
  defp split_regex_port(text) do
    case :binary.matches(text, ":") do
      [] ->
        {text, nil}

      matches ->
        {pos, 1} = List.last(matches)
        source = binary_part(text, 0, pos)
        digits = binary_part(text, pos + 1, byte_size(text) - pos - 1)

        case digits != "" and source != "" and all_digits?(digits) and Integer.parse(digits) do
          {port, ""} -> {source, port}
          _ -> {text, nil}
        end
    end
  end

  defp parse_host_text(text) do
    {host, port} = split_port(text)

    with :ok <- check_port(port) do
      host |> strip_one_trailing_dot() |> classify(port, bracketed?(text))
    end
  end

  # `parse_host_port/1` reads `[v6]` and `[v6]:port`; a bare IPv6 literal
  # (two or more colons) comes back whole with no port.
  defp split_port(text) do
    case HttpUtils.parse_host_port(text) do
      {host, port} when is_binary(host) -> {host, port}
      _ -> {text, nil}
    end
  end

  defp bracketed?("[" <> _), do: true
  defp bracketed?(_), do: false

  defp check_port(nil), do: :ok
  defp check_port(port) when is_integer(port) and port in 1..65_535, do: :ok
  defp check_port(_port), do: {:error, :syntax}

  defp strip_one_trailing_dot(host) do
    case byte_size(host) do
      0 -> host
      size -> if :binary.last(host) == ?., do: binary_part(host, 0, size - 1), else: host
    end
  end

  # Brackets are for IPv6 only.
  defp classify(host, port, true = _bracketed) do
    case ipv6(host) do
      {:ok, address} -> {:ok, {:exact, address, port}}
      :error -> {:error, :syntax}
    end
  end

  defp classify("*", port, false), do: any_host_on(port)

  defp classify("*." <> rest = host, port, false) do
    cond do
      String.contains?(rest, "*") -> glob(host, port)
      labels?(rest) and not numeric_tail?(rest) -> {:ok, {:suffix, rest, port}}
      labels?(rest) -> glob(host, port)
      true -> {:error, :syntax}
    end
  end

  defp classify(host, port, false) do
    cond do
      String.contains?(host, "*") -> glob(host, port)
      String.contains?(host, ":") -> exact_ipv6(host, port)
      labels?(host) -> {:ok, {:exact, host, port}}
      true -> {:error, :syntax}
    end
  end

  defp any_host_on(nil), do: {:ok, :any}

  defp any_host_on(port) do
    with {:ok, regex} <- compile_pattern_regex("^.*$") do
      {:ok, {:pattern, regex, port}}
    end
  end

  defp exact_ipv6(host, port) do
    case ipv6(host) do
      {:ok, address} -> {:ok, {:exact, address, port}}
      :error -> {:error, :syntax}
    end
  end

  defp ipv6(text) do
    case :inet.parse_ipv6strict_address(String.to_charlist(text)) do
      {:ok, address} -> {:ok, address |> :inet.ntoa() |> List.to_string()}
      {:error, _} -> :error
    end
  end

  defp glob(host, port) do
    if glob?(host) do
      with {:ok, regex} <- compile_pattern_regex(glob_source(host)) do
        {:ok, {:pattern, regex, port}}
      end
    else
      {:error, :syntax}
    end
  end

  # Every label stays a valid label with each `*` read as a letter; `**`
  # says nothing a single `*` does not, and is refused as a typo. Each `*`
  # becomes `.*`, and against a request host (which the client chooses) k of
  # them can backtrack on the order of n^k steps before RegexCache's limit
  # gives up and reports no match, so a glob holds at most four.
  defp glob?(host) do
    byte_size(host) <= @max_hostname_bytes and not String.contains?(host, "**") and
      star_count(host) <= @max_glob_stars and
      host |> String.replace("*", "a") |> labels?()
  end

  defp star_count(host), do: host |> :binary.matches("*") |> length()

  # The glob escaping `Pipelines.Matcher.compile_wildcard_pattern/1` did,
  # on text that by now holds only `[a-z0-9.*-]`.
  defp glob_source(host) do
    escaped =
      host
      |> String.replace(".", "\\.")
      |> String.replace("*", ".*")

    "^" <> escaped <> "$"
  end

  # ── labels (the grammar of HostnameSyntax's @label_re, without a regex) ─

  @doc false
  # Dot-joined labels of `[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?`, at most 253
  # bytes. Expects downcased input.
  @spec labels?(String.t()) :: boolean()
  def labels?(host) when byte_size(host) in 1..@max_hostname_bytes, do: labels(host, 0, nil)
  def labels?(_host), do: false

  # `len` counts the current label, `last` is its last byte.
  defp labels(<<>>, len, last), do: label_end?(len, last)

  defp labels(<<?., rest::binary>>, len, last) do
    label_end?(len, last) and labels(rest, 0, nil)
  end

  defp labels(<<c, rest::binary>>, len, _last)
       when c in ?a..?z or c in ?0..?9 or (c == ?- and len > 0) do
    len < @max_label_bytes and labels(rest, len + 1, c)
  end

  defp labels(_rest, _len, _last), do: false

  defp label_end?(len, last), do: len > 0 and last != ?-

  defp numeric_tail?(suffix) do
    suffix |> String.split(".") |> List.last() |> all_digits?()
  end

  defp all_digits?(<<>>), do: true
  defp all_digits?(<<c, rest::binary>>) when c in ?0..?9, do: all_digits?(rest)
  defp all_digits?(_), do: false

  # ── validate / tier / to_string ──────────────────────────────────────

  @doc """
  `parse/1` with an allow-list of tiers (`tiers:`, default every tier).

  Returns `{:error, :tier}` for a pattern that parses to a tier the caller
  does not accept, except that text written as a suffix (`"*." <> _`) that
  only parses as a pattern (`*.0.0.1`, `*.*.ms.com`) is `{:error, :syntax}`
  where the pattern tier is refused: for such a list it is a malformed
  suffix, not a pattern.
  """
  @spec validate(String.t() | nil | parsed(), keyword()) :: :ok | {:error, :syntax | :tier}
  def validate(pattern, opts \\ []) do
    tiers = Keyword.get(opts, :tiers, @all_tiers)

    with {:ok, parsed} <- to_parsed(pattern) do
      cond do
        tier(parsed) in tiers -> :ok
        tier(parsed) == :pattern and written_as_suffix?(pattern) -> {:error, :syntax}
        true -> {:error, :tier}
      end
    end
  end

  defp to_parsed(pattern) when is_binary(pattern) or is_nil(pattern), do: parse(pattern)
  defp to_parsed(parsed), do: if(parsed?(parsed), do: {:ok, parsed}, else: {:error, :syntax})

  defp written_as_suffix?(pattern) when is_binary(pattern),
    do: String.starts_with?(String.trim(pattern), "*.")

  defp written_as_suffix?(_), do: false

  defp parsed?(:any), do: true
  defp parsed?({tier, _, port}) when tier in [:exact, :suffix, :pattern], do: port_ok?(port)
  defp parsed?(_), do: false

  defp port_ok?(nil), do: true
  defp port_ok?(port), do: is_integer(port) and port in 1..65_535

  @match_host_tiers [:any, :exact, :suffix]

  @doc """
  Validates the Host field of a pipeline or a test: any host (`*`, or
  empty), an exact host, or `*.suffix`. A glob or a regular expression is
  `{:error, :tier}`, and so are the regex spellings of any host (`^.*$`,
  `.*`); a `:port` on any of them is `{:error, :port}`, since the request
  port is matched by a Port condition. `{:error, :syntax}` is what
  `parse/1` refuses.

      iex> AlterneraProxy.HostPattern.validate_match_host("*.example.com")
      :ok

      iex> AlterneraProxy.HostPattern.validate_match_host("api.example.com:8443")
      {:error, :port}

      iex> AlterneraProxy.HostPattern.validate_match_host("^api\\\\.example\\\\.com$")
      {:error, :tier}
  """
  @spec validate_match_host(String.t() | nil) :: :ok | {:error, :syntax | :tier | :port}
  def validate_match_host(nil), do: :ok

  def validate_match_host(pattern) when is_binary(pattern) do
    text = String.trim(pattern)

    case parse(text) do
      {:ok, :any} when text in ["", "*"] -> :ok
      {:ok, :any} -> {:error, :tier}
      {:ok, {_tier, _value, port}} when port != nil -> {:error, :port}
      {:ok, parsed} -> if tier(parsed) in @match_host_tiers, do: :ok, else: {:error, :tier}
      {:error, :syntax} -> {:error, :syntax}
    end
  end

  def validate_match_host(_pattern), do: {:error, :syntax}

  @doc """
  What to tell the user about a Host field `validate_match_host/1` refused.
  """
  @spec match_host_message(String.t(), :syntax | :tier | :port) :: String.t()
  def match_host_message(pattern, :port) do
    "#{inspect(pattern)} names a port: write the host alone and match the port " <>
      "with a Port condition"
  end

  def match_host_message(pattern, :tier) do
    "#{inspect(pattern)} is not a host pattern: globs and regular expressions are " <>
      "not supported; use a host (api.example.com), *.example.com for every host " <>
      "below example.com, or * for any host"
  end

  def match_host_message(pattern, :syntax) do
    "#{inspect(pattern)} is not a host pattern: use a host (api.example.com), " <>
      "*.example.com for every host below example.com, or * for any host"
  end

  @doc "The tier of a parsed pattern."
  @spec tier(parsed()) :: tier()
  def tier(:any), do: :any
  def tier({tier, _, _}), do: tier

  @doc """
  Canonical text of a parsed pattern: `nil` for `:any`, otherwise text
  that `parse/1` reads back to an equivalent pattern. A glob is written as
  a glob again, and so is a regex of exactly the shape a glob compiles to.
  """
  @spec to_string(parsed()) :: String.t() | nil
  def to_string(:any), do: nil

  def to_string({:exact, host, port}) do
    if String.contains?(host, ":"),
      do: "[" <> host <> "]" <> port_text(port),
      else: host <> port_text(port)
  end

  def to_string({:suffix, suffix, port}), do: "*." <> suffix <> port_text(port)

  def to_string({:pattern, %Regex{} = regex, port}) do
    source = Regex.source(regex)

    case decode_glob(source) do
      {:ok, "*"} -> "*" <> port_text(port)
      {:ok, glob} -> glob <> port_text(port)
      :error -> source <> port_text(port)
    end
  end

  defp port_text(nil), do: ""
  defp port_text(port), do: ":" <> Integer.to_string(port)

  defp decode_glob("^" <> rest) do
    case :binary.split(rest, "$") do
      [body, ""] when body != "" -> decode_glob_body(body, "")
      _ -> :error
    end
  end

  defp decode_glob(_), do: :error

  defp decode_glob_body(<<>>, acc), do: {:ok, acc}
  defp decode_glob_body(<<"\\.", rest::binary>>, acc), do: decode_glob_body(rest, acc <> ".")
  defp decode_glob_body(<<".*", rest::binary>>, acc), do: decode_glob_body(rest, acc <> "*")

  defp decode_glob_body(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?0..?9 or c == ?-,
       do: decode_glob_body(rest, <<acc::binary, c>>)

  defp decode_glob_body(_, _acc), do: :error

  # ── from a URL ───────────────────────────────────────────────────────

  @doc """
  The exact pattern for the host of `url`, as a pipeline or test made from
  an exchange is seeded: the host lowercased, with `:port` when the URL
  names a port other than its scheme's default. An IPv6 literal is written
  in brackets. `nil` when the URL has no host.

      iex> AlterneraProxy.HostPattern.exact_for_url("https://API.example.com/x")
      "api.example.com"
      iex> AlterneraProxy.HostPattern.exact_for_url("http://localhost:8082/")
      "localhost:8082"
      iex> AlterneraProxy.HostPattern.exact_for_url("https://example.com:443/")
      "example.com"
  """
  @spec exact_for_url(String.t() | nil) :: String.t() | nil
  def exact_for_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port, scheme: scheme} when is_binary(host) and host != "" ->
        host = host |> String.downcase() |> bracket_ipv6()

        if is_nil(port) or port == URI.default_port(Kernel.to_string(scheme)),
          do: host,
          else: "#{host}:#{port}"

      _ ->
        nil
    end
  end

  def exact_for_url(_url), do: nil

  defp bracket_ipv6(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  @doc """
  `host` with its bytes in reverse order, the form a compiled pipelines
  module matches hosts in: an exact host is a literal and a `*.suffix` a
  binary prefix (`"moc.elpmaxe."` followed by at least one byte), which
  Elixir can pattern match where it cannot match a suffix.

      iex> AlterneraProxy.HostPattern.reverse("api.example.com")
      "moc.elpmaxe.ipa"
  """
  @spec reverse(String.t()) :: String.t()
  def reverse(host) when is_binary(host),
    do: host |> :binary.bin_to_list() |> :lists.reverse() |> :erlang.list_to_binary()

  # ── normalize / match ────────────────────────────────────────────────

  @doc """
  Normalises a request host: trim, strip `[]` and any `:port`, downcase,
  strip trailing dots, IPv6 in `:inet.ntoa/1` form. `nil` for a nil or
  empty host. Accepts a charlist (an SNI name).
  """
  @spec normalize(String.t() | charlist() | nil) :: String.t() | nil
  def normalize(host) do
    case split_host(host) do
      {nil, _port} -> nil
      {host, _port} -> host
    end
  end

  @doc """
  Whether `host` (with request `port`, `nil` when unknown) matches the
  pattern. A string pattern is parsed first; one that does not parse is
  logged and matches nothing.
  """
  @spec match?(parsed() | String.t() | nil, String.t() | charlist() | nil, port_number()) ::
          boolean()
  def match?(pattern, host, port \\ nil)

  def match?(:any, _host, _port), do: true

  def match?(pattern, host, port) when is_binary(pattern) or is_nil(pattern) do
    case parse(pattern) do
      {:ok, parsed} ->
        match?(parsed, host, port)

      {:error, reason} ->
        report_unusable("Host pattern", pattern, "does not parse (#{reason}); no match")
        false
    end
  end

  def match?(parsed, host, port) do
    case split_host(host) do
      {nil, _} -> false
      {host, host_port} -> match_normalized?(parsed, host, port || host_port)
    end
  end

  @doc false
  # `match?/3` for a host already normalised and a port already resolved.
  # `HostPattern.Index` calls it per entry.
  @spec match_normalized?(parsed(), String.t(), port_number()) :: boolean()
  def match_normalized?(:any, _host, _port), do: true

  def match_normalized?({_tier, _value, pattern_port}, _host, port)
      when pattern_port != nil and pattern_port != port,
      do: false

  def match_normalized?({:exact, exact, _}, host, _port), do: host == exact

  def match_normalized?({:suffix, suffix, _}, host, _port) do
    host_size = byte_size(host)
    suffix_size = byte_size(suffix)

    host_size > suffix_size + 1 and
      binary_part(host, host_size - suffix_size - 1, suffix_size + 1) == "." <> suffix
  end

  def match_normalized?({:pattern, regex, _}, host, _port),
    do: RegexCache.match_compiled?(regex, host)

  # ── host lists ───────────────────────────────────────────────────────

  @list_tiers [:exact, :suffix]

  @doc """
  Whether `host` matches any entry of a tenant host list: the ignored and
  recorded hosts, and the large-payload file-storage domains
  (`BodyStorage`). One implementation for all three, so the lists cannot
  drift apart. Matching is `match?/3`.

  `host` may carry a port (`api.example.com:443`, `[::1]:8443`). Both
  sides are compared lowercased, without a trailing dot. An entry is one of
  the two tiers a host list accepts (`validate/2` with
  `tiers: [:exact, :suffix]`, enforced on the tenant):

    * an exact host — `example.com` matches `example.com` and nothing
      else, not even `www.example.com`;
    * a wildcard `*.example.com` — every host below `example.com` at any
      depth, never `example.com` itself, and never a host that merely ends
      in the same letters (`forms.com` is not below `ms.com`).

  Either may name a port (`example.com:8443`), and then matches only a
  host that carries that port. Covering a domain and everything below it
  takes both entries, which is what the "Passthrough *.<domain>" actions write.
  An entry of any other tier (a glob such as `api-*.ms.com`, a regex, `*`)
  or one that does not parse matches nothing and is logged.
  """
  @spec host_in_list?(String.t() | nil, [String.t()] | nil) :: boolean()
  def host_in_list?(host, entries) when is_binary(host) and is_list(entries) do
    case split_host(host) do
      {nil, _port} ->
        false

      {normalized, port} ->
        Enum.any?(entries, &list_entry_matches?(&1, normalized, port))
    end
  end

  def host_in_list?(_host, _entries), do: false

  @doc """
  Whether one host-list entry matches `host` with request `port` (`nil`
  when unknown; a port the host carries is used then): `host_in_list?/2`
  for a single entry, the rule each entry of the list is held to. An
  entry outside the list tiers (`[:exact, :suffix]`) matches nothing.
  """
  @spec host_list_entry_match?(term(), String.t() | nil, pos_integer() | nil) :: boolean()
  def host_list_entry_match?(entry, host, port \\ nil) do
    case split_host(host) do
      {nil, _host_port} -> false
      {normalized, host_port} -> list_entry_matches?(entry, normalized, port || host_port)
    end
  end

  defp list_entry_matches?(entry, host, port) when is_binary(entry) do
    with {:ok, parsed} <- parse(entry),
         :ok <- validate(parsed, tiers: @list_tiers) do
      match_normalized?(parsed, host, port)
    else
      {:error, reason} ->
        report_unusable(
          "Tenant host-list entry",
          entry,
          "is not a host or *.domain (#{reason}); it matches nothing"
        )

        false
    end
  end

  defp list_entry_matches?(entry, _host, _port) do
    report_unusable(
      "Tenant host-list entry",
      entry,
      "is not a string; it matches nothing"
    )

    false
  end

  @doc false
  # `{normalised host | nil, port the host carried | nil}`.
  @spec split_host(String.t() | charlist() | nil) :: {String.t() | nil, port_number()}
  def split_host(nil), do: {nil, nil}

  def split_host(host) when is_list(host) do
    split_host(List.to_string(host))
  rescue
    ArgumentError -> {nil, nil}
  end

  # The common case, a Host header that is already normal: lowercase ASCII
  # letters, digits, `-` and `.`, no port, no trailing dot. The general
  # clause below trims, downcases and splits Unicode-aware, about six times
  # the cost, and returns the same host for these.
  def split_host(host) when is_binary(host) do
    if normal_host?(host, ?.), do: {host, nil}, else: split_host_slow(host)
  end

  def split_host(_other), do: {nil, nil}

  # `last` is the character before `rest`; starting it at `.` makes the
  # empty host not normal, so it takes the general clause like a trailing
  # dot does.
  defp normal_host?(<<>>, last), do: last != ?.

  defp normal_host?(<<c, rest::binary>>, _last)
       when c in ?a..?z or c in ?0..?9 or c in [?-, ?.],
       do: normal_host?(rest, c)

  defp normal_host?(_rest, _last), do: false

  defp split_host_slow(host) do
    trimmed = String.trim(host)

    {bare, port} =
      case HttpUtils.parse_host_port(trimmed) do
        {bare, port} when is_binary(bare) -> {bare, port}
        _ -> {trimmed, nil}
      end

    case bare |> String.downcase() |> String.trim_trailing(".") do
      "" -> {nil, port}
      normalized -> {canonical_ipv6(normalized), port}
    end
  end

  defp canonical_ipv6(host) do
    if String.contains?(host, ":") do
      case ipv6(host) do
        {:ok, address} -> address
        :error -> host
      end
    else
      host
    end
  end

  # A glob source is built from `[a-z0-9.*-]` only and always compiles; a
  # compile error here would be RegexCache's, and it must not crash a parse
  # on the request path.
  defp compile_pattern_regex(source) do
    case RegexCache.compile(source, "i") do
      {:ok, regex} ->
        {:ok, regex}

      {:error, reason} ->
        Logger.error("Host pattern regex #{inspect(source)} did not compile: #{inspect(reason)}")
        {:error, :syntax}
    end
  end

  @report_cap 1_000

  @doc """
  Log, about once per node, that a stored entry cannot be used: `subject` names
  where it lives ("Tenant host-list entry"), `detail` says why.

  Stored entries are checked on every request or dial, and one written
  before validation existed would otherwise log on each of them. The first
  report per subject and entry is remembered in `:persistent_term` (the
  check and the write are not atomic, so two processes reporting the same
  entry at once may both log, and the cap is soft by as much), whose
  every new key costs a global GC scan, so at most #{@report_cap} entries are
  remembered per node; past that, one warning says so and further unusable
  entries are no longer logged individually until restart.
  """
  @spec report_unusable(String.t(), term(), String.t()) :: :ok
  def report_unusable(subject, entry, detail) do
    key = {__MODULE__, :reported, subject, entry}

    cond do
      :persistent_term.get(key, false) ->
        :ok

      reports_remembered() >= @report_cap ->
        report_cap_reached()

      true ->
        :counters.add(report_counter(), 1, 1)
        :persistent_term.put(key, true)

        Logger.warning(
          "#{subject} #{inspect(entry)} #{detail} (reported once per node until restart)"
        )
    end
  end

  defp reports_remembered, do: :counters.get(report_counter(), 1)

  @doc """
  Create the node's report counter. Called once from
  `AlterneraProxy.Application.start/2`, so request processes never race to
  create it (each `:persistent_term.put/2` of a new value costs a global GC
  scan). Calling it again keeps the existing counter.
  """
  @spec init_report_counter() :: :ok
  def init_report_counter do
    if :persistent_term.get({__MODULE__, :report_counter}, nil) == nil do
      :persistent_term.put({__MODULE__, :report_counter}, :counters.new(1, [:atomics]))
    end

    :ok
  end

  # Created at application start; the fallback covers code that runs before
  # it (a test without the application) and creates it the same way.
  defp report_counter do
    case :persistent_term.get({__MODULE__, :report_counter}, nil) do
      nil ->
        init_report_counter()
        :persistent_term.get({__MODULE__, :report_counter})

      counter ->
        counter
    end
  end

  defp report_cap_reached do
    key = {__MODULE__, :report_cap_reached}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{@report_cap} unusable host entries reported on this node; " <>
          "further ones match nothing without being logged individually until restart"
      )
    end

    :ok
  end
end
