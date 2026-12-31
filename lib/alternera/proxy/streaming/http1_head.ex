defmodule Alternera.Proxy.Streaming.Http1Head do
  @moduledoc """
  The HTTP/1.x request-head grammar shared by every component that has to
  decide "can these bytes ever become a servable request?".

  Two callers must agree byte-for-byte or the proxy misbehaves:

    * `H1PoolForwarder` — the path that actually serves the head.
    * `HttpProxyServer.peek_request_headers/1` — the auth peek that runs
      BEFORE dispatch to find `proxy-authorization`.

  When the peek is stricter than the forwarder it refuses heads the proxy
  would happily serve; when it is more lenient it holds heads the forwarder
  would reject. Feature 030 (D15) hit the second form, and the first fix
  kept the two in step by copying the forwarder's private helpers. Copies
  drift, so the grammar lives here instead and parity is by construction —
  the same reason rule matching shares `ConditionEvaluator`.
  """

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.Streaming.H1Grammar

  @doc """
  True when the first line is COMPLETE and can never begin a servable
  request, so waiting for more bytes is pointless.

  Two ways that happens:

    * The line is terminated by a bare LF. Head reading everywhere in this
      stack splits on `\\r\\n\\r\\n`, so an LF-only head never completes no
      matter how many bytes arrive — RFC 9112 permits a recipient to accept
      bare LF, this stack does not, and pretending otherwise leaves the
      client waiting out the whole head deadline for a 400 it could have
      had immediately.
    * The line carries no `HTTP/x.y` version token (an HTTP/0.9-shaped
      request). `:erlang.decode_packet` accepts `GET /x\\r\\n` as HTTP/0.9
      and then waits forever for headers that the client will never send.
  """
  @spec malformed_first_line?(binary()) :: boolean()
  def malformed_first_line?(buffer) do
    case first_line_terminator(buffer) do
      :incomplete -> false
      :lf -> true
      {:crlf, pos} -> not http_versioned_request_line?(binary_part(buffer, 0, pos))
    end
  end

  @doc """
  Split a head's header block into `{downcased_key, value}` pairs.

  Deliberately lenient: a line without a colon is DROPPED rather than
  fatal, because that is what the serving path does. Keys are downcased so
  callers can look up `"proxy-authorization"` regardless of client casing.
  """
  @spec parse_headers(binary()) :: [{binary(), binary()}]
  def parse_headers(bin), do: bin |> header_lines() |> parse_header_lines()

  @doc """
  The non-empty lines of a header block.

  Exposed separately so a caller that needs to know how many lines the
  client actually sent — a header-count limit, say — can count them
  BEFORE `parse_header_lines/1` drops the colon-less ones.
  """
  @spec header_lines(binary()) :: [binary()]
  def header_lines(bin), do: :binary.split(bin, HeaderUtils.crlf(), [:global, :trim_all])

  @doc """
  Parse already-split header lines. See `parse_headers/1`.

  ## The names are lower case, and that is the one lower-casing

  Every name of the list this returns is lower case. This is where a head's
  names are lower-cased, once, and the list is the lower-cased form every
  later reader uses: `parsed.headers` of a request, the headers of an
  upstream's response head. A reader of that list **must match its names
  as they are** (`{"host", value}`, `name == "content-length"`,
  `List.keyfind/3`) and **must not lower-case them again**: a request head
  was lower-cased about 300 times on its way through before this was held
  to, by helpers that each lower-cased every name to find one.

  The spelling the client sent is not lost and never changed: it stays in
  the head's raw block (`headers_block`), which is what the upstream is
  sent, and a header a step sets goes out as the step spelled it. Code
  that reads a name spelled either way (a line of the raw block, a
  recorded head, a step's headers) compares it with
  `Alternera.HeaderUtils.lower?/2`, `lower_in?/2` or `lower_among/2`,
  which lower-case nothing unless the sizes agree, and never by comparing
  what `String.downcase/1` gives for it
  (`test/alternera/proxy/header_name_case_test.exs` holds the proxy's
  modules to that).
  """
  @spec parse_header_lines([binary()]) :: [{binary(), binary()}]
  def parse_header_lines(lines) do
    Enum.flat_map(lines, fn line ->
      case header_line(line) do
        {_name, lower, value} -> [{lower, value}]
        nil -> []
      end
    end)
  end

  # One field line: `{name_as_sent, lower_case_name, value}`, both sides
  # OWS-trimmed, or nil for a line without a colon. The one place a line is
  # cut and its name lower-cased, for both parses.
  defp header_line(line) do
    case H1Grammar.field_name_size(line) do
      nil ->
        header_line_split(line)

      size ->
        <<name::binary-size(^size), ?:, value::binary>> = line
        {name, HeaderUtils.entering_name(name), H1Grammar.trim_ows(value)}
    end
  end

  # A line whose name is no token, or that has no colon.
  defp header_line_split(line) do
    case :binary.split(line, HeaderUtils.colon()) do
      [k, v] ->
        name = H1Grammar.trim_ows(k)
        {name, HeaderUtils.entering_name(name), H1Grammar.trim_ows(v)}

      _ ->
        nil
    end
  end

  @doc """
  `parse_header_lines/1`, and the head's spelling map from the same pass:
  `%{lower_case_name => name_as_sent}`, the first spelling winning when a
  name comes more than once.

  A head that is sent on, or recorded, in its own spelling needs this map,
  and building it here is what keeps the lower-casing to one: the map takes
  each name's lower-case form from the parse instead of lower-casing the raw
  block's names a second time.
  """
  @spec parse_header_lines_with_case([binary()]) ::
          {[{binary(), binary()}], %{optional(binary()) => binary()}}
  def parse_header_lines_with_case(lines) do
    {headers, case_map} =
      Enum.reduce(lines, {[], %{}}, fn line, {headers, case_map} ->
        case header_line(line) do
          {name, lower, value} ->
            {[{lower, value} | headers], Map.put_new(case_map, lower, name)}

          nil ->
            {headers, case_map}
        end
      end)

    {Enum.reverse(headers), case_map}
  end

  @doc """
  The configured request-head size limits, in one place.

  `:max_header_count` and `:max_header_size_bytes` are the pre-auth
  header-bomb guards (Apache-shaped defaults, `config/config.exs`, overridable
  by env var); `max_head_bytes/0` is the total head cap. Read through here
  rather than inline so the peek and the serving path cannot enforce different
  numbers — the whole reason this module exists.
  """
  @spec max_header_count() :: pos_integer()
  def max_header_count, do: security_config(:max_header_count, 100)

  @doc "See `max_header_count/0`."
  @spec max_header_size_bytes() :: pos_integer()
  def max_header_size_bytes, do: security_config(:max_header_size_bytes, 8192)

  @doc "See `max_header_count/0`."
  @spec max_head_bytes() :: pos_integer()
  def max_head_bytes, do: 64 * 1024

  @doc """
  Why a head blew `max_head_bytes/0`: the HEADER FIELDS (`431`) or the
  REQUEST LINE (`400`/`414`).

  `:erlang.decode_packet` hands the forward door string methods and the
  reverse door atoms for the methods it knows, and the two doors had grown
  their own copies of this classification that disagreed — a request line
  longer than the cap read as "header fields too large" at one door and
  "request line too large" at the other. One rule, one answer.
  """
  @spec head_too_large_kind(binary()) :: :header_fields | :request_line
  def head_too_large_kind(buffer) do
    case :binary.match(buffer, "\r\n") do
      # The request line ended INSIDE the cap, so it is the fields that grew.
      {pos, 2} -> if pos < max_head_bytes(), do: :header_fields, else: :request_line
      :nomatch -> :request_line
    end
  end

  @doc """
  True when the request target is asterisk-form (`*`) with a method other
  than `OPTIONS` (RFC 9112 §3.2.4).

  Accepts the method as an atom or a binary, because the two doors' parsers
  hand it over differently.
  """
  @spec asterisk_form_misuse?(term(), term()) :: boolean()
  def asterisk_form_misuse?(method, "*"), do: not options_method?(method)
  def asterisk_form_misuse?(_method, _target), do: false

  @doc "True for `OPTIONS` as either an atom or a binary."
  @spec options_method?(term()) :: boolean()
  def options_method?(:OPTIONS), do: true
  def options_method?("OPTIONS"), do: true
  def options_method?(_), do: false

  defp security_config(key, default) do
    proxy = Application.get_env(:alternera, :proxy, [])
    defaults = Application.get_env(:alternera, :proxy_defaults, [])

    Keyword.get(proxy, key, Keyword.get(defaults, key, default))
  end

  @doc """
  Enforce the header-bomb limits on an assembled head.

  Takes the RAW lines and the parsed pairs because the two limits count
  different things: the count limit counts LINES the client sent (counting
  surviving pairs would let a bomb dodge it entirely by padding with
  colon-less junk, which the lenient parse discards before it is ever
  counted), while the size limit measures the parsed name+value.

  **Call this where the head is ASSEMBLED, not only where it is still
  incomplete.** Both front doors used to check their caps inside the
  "keep reading" branch of the read loop, so a head that arrived complete —
  in one `recv`, or split so that the terminator landed in the second — was
  never measured at all. Writing the head in two packets was enough to walk
  a 10,000-header request straight past a limit the operator had configured.
  """
  @spec validate_head_limits([binary()], [{binary(), binary()}]) ::
          :ok | {:error, :too_many_headers | :header_too_large}
  def validate_head_limits(lines, headers) do
    cond do
      length(lines) > max_header_count() ->
        {:error, :too_many_headers}

      oversized_field?(headers, max_header_size_bytes()) ->
        {:error, :header_too_large}

      true ->
        :ok
    end
  end

  defp oversized_field?(headers, max_size) do
    Enum.any?(headers, fn {k, v} -> byte_size(k) + byte_size(v) > max_size end)
  end

  @doc """
  True when a RAW header line is one we must not forward.

  Three shapes, one principle — **never emit a line we cannot faithfully
  represent** (F7):

    * **No colon.** `parse_header_lines/1` DROPS such a line, and the pool
      path then sends the original `headers_block` bytes upstream. So the
      line is absent from what we record, absent from what rules and mocks
      match, absent from what the operator sees in the monitor — and present
      on the wire. A client that can put a line on the wire that we drop and
      the origin honours has a header-injection primitive, and an
      interception proxy that shows you one request while sending another has
      failed at the one job it exists for.
    * **A field name that is not a token.** Whitespace before the colon is
      the dangerous member: `parse_header_lines/1` trims the name, so
      `Content-Length : 34` reads as `content-length` HERE and as a junk line
      at any hop that follows RFC 9112 §5.1 — we wait for a 34-byte body
      nobody is sending, and that is a request-boundary disagreement. Check
      the RAW name for exactly that reason; the trimmed one cannot see it.
      (The same trap as `strip_port/1` and the raw `Host` value in F9.)
    * **A C0 control or DEL in the value.** CR and LF are response-splitting
      primitives. NUL additionally cannot be RECORDED — Postgres text rejects
      it, so those exchanges were quarantined as poison rows and lost
      entirely, which is the case you most want in the log.

  obs-text (`0x80`-`0xFF`) in a VALUE stays legal, per RFC 9110 §5.5 — this
  is not an ASCII check, and refusing it would break real clients.
  """
  @spec invalid_field_line?(binary()) :: boolean()
  def invalid_field_line?(line) do
    case H1Grammar.field_name_size(line) do
      nil ->
        true

      size ->
        <<_name::binary-size(^size), ?:, value::binary>> = line
        H1Grammar.control_char?(value)
    end
  end

  defdelegate token?(bin), to: Alternera.Proxy.Streaming.H1Grammar

  @doc """
  True when the request line carries an `HTTP/x.y` version token.
  """
  @spec http_versioned_request_line?(binary()) :: boolean()
  def http_versioned_request_line?(line) do
    case String.split(line, " ", parts: 3) do
      [_method, _target, "HTTP/" <> _] -> true
      _ -> false
    end
  end

  # Locate the end of the first line by the first LF, then classify how it
  # was terminated. Matching on LF (not CRLF) is what lets the bare-LF case
  # be recognised at all: searching for "\r\n" in an LF-only head simply
  # never matches, which is exactly how such heads used to reach the head
  # deadline.
  defp first_line_terminator(buffer) do
    case :binary.match(buffer, "\n") do
      :nomatch -> :incomplete
      {0, 1} -> :lf
      {pos, 1} -> if binary_part(buffer, pos - 1, 1) == "\r", do: {:crlf, pos - 1}, else: :lf
    end
  end
end
