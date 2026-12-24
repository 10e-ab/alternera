defmodule Alternera.Proxy.Streaming.H1ChunkedDecoder do
  @moduledoc false
  # Streaming chunked-transfer-encoding parser used by `H1Connection.recv_body_to/3`.
  #
  # Two modes:
  #
  #   * Default (`new/0`): does NOT decode chunks into a single body — its
  #     job is to find the chunked-encoding terminator so the worker can
  #     forward bytes verbatim to the inbound socket. `consumed` includes
  #     both framing (size lines, CRLFs, terminator) and data. Used by the
  #     H1→H1 streaming path where the wire stays chunked end-to-end.
  #
  #   * Unwrap (`new(unwrap: true)`): strips framing so `consumed` is
  #     ONLY the decoded chunk-body bytes. Used by the H2→H1 bridge,
  #     which needs raw body bytes to relay as H2 DATA frames — H2 has
  #     no chunked transfer encoding.

  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.Http1Head

  defstruct phase: :size_line,
            size_buf: <<>>,
            remaining: 0,
            trailer_buf: <<>>,
            # How much of `trailer_buf` has already been validated, in bytes.
            # Always a line boundary, so each feed re-scans only the bytes it
            # actually added instead of the whole section from offset 0 (the
            # section can reach @max_trailer_bytes, and rescanning it per feed
            # is quadratic in the number of feeds).
            trailer_scan_pos: 0,
            crlf_seen: 0,
            unwrap?: false

  # Framing-buffer ceilings. A legitimate chunk-size line is tens of bytes
  # (hex size + optional extensions) and a trailer section a few KiB at most —
  # but a peer that never completes the terminating CRLF would otherwise grow
  # `size_buf`/`trailer_buf` without bound (memory-exhaustion DoS), the same
  # attack class the request-head reader caps with @max_request_head_size.
  @max_size_line_bytes 4 * 1024
  @max_trailer_bytes 16 * 1024

  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    %__MODULE__{unwrap?: Keyword.get(opts, :unwrap, false)}
  end

  @type trailer :: {name :: binary(), value :: binary()}

  @spec feed(t(), binary()) ::
          {:done, consumed :: binary(), leftover :: binary(), [trailer()]}
          | {:more, consumed :: binary(), t()}
          | {:error, term()}
  def feed(decoder, <<>>), do: {:more, <<>>, decoder}
  def feed(decoder, bytes) when is_binary(bytes), do: do_feed(decoder, bytes, <<>>)

  # ── size line ──────────────────────────────────────────────────────────

  # Match the CRLF against the buffer-plus-new-bytes so the state machine
  # makes progress under byte-at-a-time input (e.g. a chunk-size boundary
  # split across two socket reads). Otherwise the `\r` and `\n` arrive in
  # separate calls, `:binary.match(<<\r>>, "\r\n")` and
  # `:binary.match(<<\n>>, "\r\n")` both return `:nomatch`, and the
  # decoder stalls in `:size_line` accumulating everything into `size_buf`
  # forever. This was masked in the legacy framing-on mode because all
  # bytes were forwarded verbatim; the unwrap mode (FR-024 H2→H1 bridge)
  # surfaces it as silently-dropped chunk data → broken gzip downstream.
  defp do_feed(%__MODULE__{phase: :size_line} = d, bytes, consumed) do
    full = d.size_buf <> bytes

    case :binary.match(full, "\r\n") do
      :nomatch when byte_size(full) > @max_size_line_bytes ->
        {:error, :chunk_size_line_too_long}

      # An incomplete size line is HELD, not handed back as consumed. The
      # pass-through mode used to return these bytes at once, and the caller
      # writes `consumed` to the other hop: up to @max_size_line_bytes went
      # out before `parse_chunk_size/1` had seen them. A body of
      # `0\n\nPOST /x HTTP/1.1\n...` with no CRLF anywhere was therefore
      # forwarded verbatim, and a next hop that takes a bare LF as a line
      # ending read a finished chunked body and then a second request this
      # proxy never parsed. The line goes out from `complete_size_line/5`,
      # whole, once it has parsed.
      #
      # A bare CR or LF can never become part of a valid line, so it is
      # refused now rather than after the peer's own timeout (the same early
      # answer the trailer section gives, `scan_trailer_line/1`).
      :nomatch ->
        if bare_cr_or_lf?(trim_pending_cr(full)) do
          {:error, :invalid_chunk_size}
        else
          {:more, consumed, %{d | size_buf: full}}
        end

      # The cap has to be checked HERE too, not only on the branch above.
      # `@max_size_line_bytes` used to be enforced only while the line was
      # still arriving, so a peer that put the whole line AND its CRLF in one
      # write skipped it entirely: an 80 KB run of syntactically valid
      # `;a=b` extensions parsed fine and was forwarded. That is the F12
      # shape — a limit measured on the wrong side of a branch — and it made
      # `MAL-CHUNK-EXT-64K` depend on socket read boundaries, passing at one
      # door and not the other on the same build.
      {pos, 2} when pos > @max_size_line_bytes ->
        {:error, :chunk_size_line_too_long}

      {pos, 2} ->
        complete_size_line(d, consumed, full, pos)
    end
  end

  # ── chunk data ─────────────────────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :chunk_data, remaining: r} = d, bytes, consumed)
       when byte_size(bytes) < r do
    {:more, consumed <> bytes, %{d | remaining: r - byte_size(bytes)}}
  end

  defp do_feed(%__MODULE__{phase: :chunk_data, remaining: r} = d, bytes, consumed) do
    chunk = binary_part(bytes, 0, r)
    rest = binary_part(bytes, r, byte_size(bytes) - r)
    new_d = %{d | phase: :chunk_data_crlf, remaining: 0, crlf_seen: 0}
    do_feed(new_d, rest, consumed <> chunk)
  end

  # ── chunk-data trailing CRLF ───────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf} = d, <<>>, consumed) do
    {:more, consumed, d}
  end

  defp do_feed(
         %__MODULE__{phase: :chunk_data_crlf, crlf_seen: 0} = d,
         <<"\r\n", rest::binary>>,
         consumed
       ) do
    next_consumed = if d.unwrap?, do: consumed, else: consumed <> "\r\n"
    do_feed(%{d | phase: :size_line}, rest, next_consumed)
  end

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf, crlf_seen: 0} = d, <<"\r">>, consumed) do
    next_consumed = if d.unwrap?, do: consumed, else: consumed <> "\r"
    {:more, next_consumed, %{d | crlf_seen: 1}}
  end

  defp do_feed(
         %__MODULE__{phase: :chunk_data_crlf, crlf_seen: 1} = d,
         <<"\n", rest::binary>>,
         consumed
       ) do
    next_consumed = if d.unwrap?, do: consumed, else: consumed <> "\n"
    do_feed(%{d | phase: :size_line, crlf_seen: 0}, rest, next_consumed)
  end

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf}, _bytes, _consumed) do
    {:error, :missing_chunk_crlf}
  end

  # ── trailers / final terminator ────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :trailers} = d, bytes, consumed) do
    full = d.trailer_buf <> bytes
    scanned = d.trailer_scan_pos
    tail = binary_part(full, scanned, byte_size(full) - scanned)

    case scan_trailer_section(tail) do
      :error ->
        {:error, :malformed_trailer}

      # A field RFC 9110 §6.5.1 forbids in a trailer section. Separate from
      # `:malformed_trailer` because the line is well-formed — it is the field
      # IDENTITY we refuse — and an operator reading the log wants to know
      # which of the two it was.
      :forbidden_trailer_field ->
        {:error, :forbidden_trailer_field}

      {:ok, advanced} ->
        d = %{d | trailer_scan_pos: scanned + advanced}
        trailers_after_scan(d, bytes, consumed, full)
    end
  end

  defp trailers_after_scan(d, bytes, consumed, full) do
    cond do
      # No-trailers case: buffer starts with \r\n (the empty line terminator).
      byte_size(full) >= 2 and binary_part(full, 0, 2) == "\r\n" ->
        finish_trailers(d, bytes, consumed, full, 2, [])

      # Need more bytes to decide / find \r\n\r\n.
      terminator_pos(d, full) == :nomatch ->
        need_more_trailers(d, bytes, consumed, full)

      true ->
        {pos, 4} = terminator_pos(d, full)
        # `pos` indexes the start of \r\n\r\n. Header lines occupy [0, pos+2)
        # so the trailing `\r\n` of the last header is included; the empty
        # `\r\n` at the end is the section terminator.
        trailer_section = binary_part(full, 0, pos + 2)
        trailers = parse_trailer_lines(trailer_section)
        finish_trailers(d, bytes, consumed, full, pos + 4, trailers)
    end
  end

  # The section terminator, searched from just behind the validated boundary
  # rather than from offset 0. `trailer_scan_pos` sits at the start of the
  # empty line when the section is complete, so the `\r\n\r\n` begins at most
  # three bytes earlier; anything before that was already searched on an
  # earlier feed.
  defp terminator_pos(d, full) do
    from = max(0, d.trailer_scan_pos - 3)
    :binary.match(full, "\r\n\r\n", scope: {from, byte_size(full) - from})
  end

  # Emit `{:done, consumed, leftover, trailers}` once the trailer section
  # (`section_total` bytes of `full`) is complete.
  #
  # The cap is enforced HERE as well as in `need_more_trailers/4`: a section
  # whose terminator arrives inside a single feed never passes through the
  # "still arriving" branch, so checking only there made acceptance depend on
  # where the socket happened to split the read — the same wrong-side-of-the-
  # branch shape as the chunk-size line (F12).
  defp finish_trailers(_d, _bytes, _consumed, _full, section_total, _trailers)
       when section_total > @max_trailer_bytes do
    {:error, :trailer_section_too_long}
  end

  defp finish_trailers(d, bytes, consumed, full, section_total, trailers) do
    bytes_from_input = max(0, section_total - byte_size(d.trailer_buf))
    leftover = binary_part(full, section_total, byte_size(full) - section_total)
    from_input = take_from_input(bytes, bytes_from_input)
    {:done, advance_consumed(d.unwrap?, consumed, from_input), leftover, trailers}
  end

  # Not enough bytes yet to locate `\r\n\r\n`; buffer and ask for more (or fail
  # if the trailer section has grown past the cap).
  defp need_more_trailers(d, bytes, consumed, full) do
    if byte_size(full) > @max_trailer_bytes do
      {:error, :trailer_section_too_long}
    else
      {:more, advance_consumed(d.unwrap?, consumed, bytes), %{d | trailer_buf: full}}
    end
  end

  # `unwrap?` mode passes chunk-decoded bytes through without re-accumulating
  # the raw wire framing, so consumed is left untouched; otherwise the raw
  # bytes are appended.
  defp advance_consumed(true, consumed, _appended), do: consumed
  defp advance_consumed(false, consumed, appended), do: consumed <> appended

  defp take_from_input(_bytes, 0), do: <<>>
  defp take_from_input(bytes, n), do: binary_part(bytes, 0, n)

  # Parse the trailer section (everything from the start of trailers up to
  # and including the trailing \r\n of the last header). Splits on \r\n,
  # drops the final empty line, returns `{lowercased_name, value}` pairs
  # in arrival order. Malformed lines (no colon) are skipped.
  defp parse_trailer_lines(section) when is_binary(section) do
    section
    |> :binary.split("\r\n", [:global])
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(fn line ->
      case :binary.split(line, ":", [:global]) do
        [name, value | rest] ->
          full_value = Enum.join([value | rest], ":") |> String.trim()
          [{Alternera.HeaderUtils.entering_name(String.trim(name)), full_value}]

        _ ->
          []
      end
    end)
  end

  # The size line is complete: split it off `full`, work out how much of THIS
  # call's input the line accounted for, and move to the phase its size names.
  defp complete_size_line(d, consumed, full, pos) do
    # `pos` indexes into `full` (size_buf <> bytes). Nothing of the line has
    # been handed back yet (an incomplete line is held in `size_buf`), so the
    # pass-through mode emits the whole line, CRLF included, here.
    full_line = binary_part(full, 0, pos)
    section_end = pos + 2
    rest = binary_part(full, section_end, byte_size(full) - section_end)

    next_consumed =
      if d.unwrap?, do: consumed, else: consumed <> binary_part(full, 0, section_end)

    case parse_chunk_size(full_line) do
      {:ok, 0} ->
        new_d = %{d | phase: :trailers, size_buf: <<>>, trailer_buf: <<>>, trailer_scan_pos: 0}
        do_feed(new_d, rest, next_consumed)

      {:ok, n} ->
        new_d = %{d | phase: :chunk_data, size_buf: <<>>, remaining: n}
        do_feed(new_d, rest, next_consumed)

      {:error, reason} ->
        {:error, reason}

      :error ->
        {:error, :invalid_chunk_size}
    end
  end

  # RFC 9112 §7.1:
  #
  #     chunk          = chunk-size [ chunk-ext ] CRLF chunk-data CRLF
  #     chunk-size     = 1*HEXDIG
  #     chunk-ext      = *( BWS ";" BWS chunk-ext-name [ BWS "=" BWS chunk-ext-val ] )
  #     chunk-ext-name = token
  #     chunk-ext-val  = token / quoted-string
  #
  # 1*HEXDIG and nothing else: no sign, no padding, and the only thing that may
  # follow is a ";" chunk-ext. The previous implementation split on ";" and ran
  # `Integer.parse(String.trim(hex_part), 16)`, which leaked twice —
  # `String.trim/1` strips leading and trailing whitespace INCLUDING `\r`, so
  # `\t5`, `           0` and `2\r\r` were all valid sizes, and `Integer.parse/2`
  # accepts a leading sign, so `+5` and `-0` parsed (`-1` did not, only because
  # of the `n >= 0` guard).
  #
  # This matters because of what we do next: we accept the line and forward the
  # ORIGINAL bytes to the upstream unchanged. Accepting leniently and
  # re-emitting canonically would be safe; refusing would be safe; accepting and
  # forwarding verbatim hands the disagreement to the backend, which is the
  # whole of request smuggling. `trophy/03-cr-in-chunk-ext` is the proof: it
  # hides a second request behind a `2\r\r;a` chunk-size line, and all three
  # reference proxies answer 400.
  defp parse_chunk_size(line) do
    case :binary.split(line, ";") do
      [size] ->
        parse_hex_size(size)

      [size, ext] ->
        case parse_hex_size(size) do
          {:ok, n} ->
            if H1Grammar.chunk_ext?(ext), do: {:ok, n}, else: {:error, :invalid_chunk_ext}

          :error ->
            :error
        end
    end
  end

  defp parse_hex_size(<<>>), do: :error

  # 16 hex digits hold the largest length `H1Grammar.within_framing_length/1`
  # allows; a longer size, or a larger one, is refused. The line goes to the
  # next hop as written, and a hop that reads `10000000000000005` into a
  # 64-bit integer without an overflow check frames a 5-byte chunk.
  defp parse_hex_size(size) when byte_size(size) > 16, do: :error

  defp parse_hex_size(size) do
    if hexdigits_only?(size) do
      H1Grammar.within_framing_length(String.to_integer(size, 16))
    else
      :error
    end
  end

  defp hexdigits_only?(<<>>), do: true
  defp hexdigits_only?(<<c, rest::binary>>) when c in ?0..?9, do: hexdigits_only?(rest)
  defp hexdigits_only?(<<c, rest::binary>>) when c in ?a..?f, do: hexdigits_only?(rest)
  defp hexdigits_only?(<<c, rest::binary>>) when c in ?A..?F, do: hexdigits_only?(rest)
  defp hexdigits_only?(_), do: false

  # The extension grammar is parsed in full by `H1Grammar.chunk_ext?/1`. It was
  # deliberately NOT, until 2026-08-24: the argument was that nothing
  # downstream reads extensions and a strict parser would refuse real clients
  # for no gain, so only a control character inside the extension — the part
  # that can move the line ending — was refused. What that missed is the
  # comment three functions up: we forward the size line's ORIGINAL bytes. A
  # malformed extension we accept is a malformed extension the upstream may
  # refuse, and the disagreement is the smuggling. The RFC grammar is small,
  # and the one extension deployed at scale (AWS `;chunk-signature=<hex>`) is
  # token "=" token, so the "refuses real clients" cost did not materialise.
  # Closed `SMUG-CHUNK-BARE-SEMICOLON` and `SMUG-CHUNK-EXT-INVALID-TOKEN` at
  # both front doors.

  # ── trailer-section shape ──────────────────────────────────────────────

  # The trailer reader looks for `\r\n` (no trailers) or `\r\n\r\n` (end of the
  # section) and buffers whatever else arrives. That is a hang waiting to
  # happen: `0\r\n\n` terminates the message for a lenient peer but matches
  # NEITHER pattern here, so the decoder buffers a byte that will never be
  # followed by anything and the client waits out its own timeout
  # (`SMUG-CHUNK-LF-TRAILER`, red at both doors and RFC-MAY). The 16 KiB cap
  # never fires, because nothing more is sent.
  #
  # So decide as soon as the bytes cannot become a valid section. A trailer
  # field line starts with a `tchar` (obs-fold is deprecated by RFC 9112 §5.2,
  # so a leading SP/HTAB is refused too) and ends with `\r\n`; the section ends
  # with an empty line. A bare CR or LF anywhere else is exactly the byte one
  # hop reads as a line ending and the next does not — refuse it here rather
  # than forward it.
  #
  # Returns `:ok` for "valid so far, possibly incomplete" — a partial line, or
  # a trailing `\r` whose `\n` has not arrived, is not yet an error.
  # Returns `{:ok, validated}` — how many bytes from the START of `bin` are
  # fully validated and end on a line boundary — or `:error`. The caller keeps
  # that offset so the next feed resumes there.
  defp scan_trailer_section(<<>>), do: {:ok, 0}
  defp scan_trailer_section(<<"\r\n", _rest::binary>>), do: {:ok, 0}
  defp scan_trailer_section(<<"\r">>), do: {:ok, 0}

  defp scan_trailer_section(<<c, _rest::binary>> = bin) do
    if H1Grammar.tchar?(c), do: scan_trailer_line(bin), else: :error
  end

  # A COMPLETE trailer field line must also parse as a field line, by the same
  # grammar `Http1Head.invalid_field_line?/1` applies to the header section:
  # a colon is required, the name must be a token (so no space before the
  # colon) and the value may hold no C0 control but HTAB, nor DEL.
  #
  # Line-ending shape alone was not enough. `parse_trailer_lines/1` DROPS a
  # colon-less line and the H1 -> H1 path replays the raw chunked stream —
  # trailers included — to the other hop, so an accepted-but-unparsed line was
  # forwarded while recording, rules and mocks never saw it, and a NUL in a
  # trailer value reached the recorder as a byte it cannot store. That is the
  # F7 representation gap at the trailer: refuse what we cannot faithfully
  # represent. (Only the H1 -> H2 bridge was covered, by TrailerTranslator.)
  defp scan_trailer_line(bin) do
    case :binary.match(bin, "\r\n") do
      :nomatch ->
        # The line has not arrived in full yet, so nothing here is validated:
        # a trailing lone `\r` may still become the terminator, any other bare
        # CR or LF never can.
        if bare_cr_or_lf?(trim_pending_cr(bin)), do: :error, else: {:ok, 0}

      {pos, 2} ->
        line = binary_part(bin, 0, pos)
        rest = binary_part(bin, pos + 2, byte_size(bin) - pos - 2)
        scan_complete_trailer_line(line, rest, pos)
    end
  end

  # Split out of `scan_trailer_line/1` only to keep each function under the
  # cyclomatic-complexity bar; the decision order is unchanged.
  defp scan_complete_trailer_line(line, rest, pos) do
    cond do
      bare_cr_or_lf?(line) or Http1Head.invalid_field_line?(line) ->
        :error

      # RFC 9110 §6.5.1 forbids framing, routing, request-modifier, auth
      # and payload-processing fields in a trailer section. The H1 -> H1
      # path replays the raw chunked stream — trailers included — so we
      # cannot drop the field the way the H2 bridge's `TrailerTranslator`
      # does; forwarding it lets a trailer-merging next hop re-derive
      # framing from the trailer and desync from this one, which is the
      # smuggling / response-splitting primitive. Refuse what we cannot
      # faithfully represent, the answer F25 already gave the malformed
      # trailer section. Its own tag so the failure names itself rather
      # than hiding inside `:malformed_trailer`.
      H1Grammar.forbidden_trailer_field?(line) ->
        :forbidden_trailer_field

      true ->
        case scan_trailer_section(rest) do
          :error -> :error
          :forbidden_trailer_field -> :forbidden_trailer_field
          {:ok, validated} -> {:ok, pos + 2 + validated}
        end
    end
  end

  defp trim_pending_cr(bin) do
    size = byte_size(bin)

    if size > 0 and :binary.at(bin, size - 1) == ?\r do
      binary_part(bin, 0, size - 1)
    else
      bin
    end
  end

  defp bare_cr_or_lf?(bin) do
    :binary.match(bin, ["\r", "\n"]) != :nomatch
  end
end
