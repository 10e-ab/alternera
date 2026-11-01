defmodule AlterneraProxy.Plugins.Script.XmlRecordStream do
  @moduledoc """
  Splits an XML document that arrives in pieces into the child elements of
  its root (the records) and the bytes around them, so a Script's
  `each(record)` can work on a large document an element at a time. Pieces
  may be cut anywhere, inside a tag, a comment or a CDATA section included.

  `feed/2` hands back, in document order, `{:text, bytes}` for what passes
  through as it came (the prolog, the root's start and end tags, and the
  text, comments, processing instructions and CDATA sections between the
  records) and `{:record, text}` for each complete child element of the
  root, from its `<` to the `>` that closes it. The caller decodes a record
  (`Script.Xml.decode/1`), which judges it; the scanner judges the
  document's shape: only whitespace, comments and processing instructions
  before and after the root, no `DOCTYPE` (as `Script.Xml` refuses one), a
  root end tag that names the root, and a body that ends inside the root.

  A body whose first byte that is not whitespace (after a UTF-8 byte order
  mark) is not `<` is no XML: `feed/2` answers `{:not_xml, bytes}` with
  every byte fed so far, for the caller to send on as it came. Memory is
  bounded by the largest record, or the largest tag, comment or text run
  outside one, which is held until it is complete; past
  `:max_element_bytes` (default #{16 * 1024 * 1024} bytes, as
  `JsonArrayStream`) what is held is refused with `:element_too_large`.
  """

  defstruct phase: :start,
            buf: <<>>,
            root: nil,
            record: [],
            record_bytes: 0,
            resume: nil,
            depth: 0,
            max: 16 * 1024 * 1024

  @type t :: %__MODULE__{}
  @type piece :: {:text, binary()} | {:record, binary()}

  @ws ~c" \t\n\r"
  @bom <<0xEF, 0xBB, 0xBF>>

  @doc "A scanner before the first byte (`max_element_bytes:` to change the cap)."
  @spec new(keyword()) :: t()
  def new(opts \\ []),
    do: %__MODULE__{max: Keyword.get(opts, :max_element_bytes, %__MODULE__{}.max)}

  @doc """
  The next piece: `{:ok, pieces, scanner}` with what it completed,
  `{:not_xml, bytes}` for a body that is no XML (every byte fed so far), or
  `{:error, reason}`.
  """
  @spec feed(t(), binary()) :: {:ok, [piece()], t()} | {:not_xml, binary()} | {:error, atom()}
  def feed(%__MODULE__{phase: :start} = st, bytes) do
    buf = st.buf <> bytes

    case skip_ws(strip_bom(buf)) do
      <<>> -> held(%{st | buf: buf}, [])
      <<"<", _rest::binary>> -> scan(%{st | phase: :prolog, buf: buf}, [])
      _other -> if bom_prefix?(buf), do: {:ok, [], %{st | buf: buf}}, else: {:not_xml, buf}
    end
  end

  def feed(%__MODULE__{} = st, bytes), do: scan(%{st | buf: st.buf <> bytes}, [])

  @doc "Whether the root element's start tag has been read."
  @spec opened?(t()) :: boolean()
  def opened?(%__MODULE__{phase: phase}), do: phase not in [:start, :prolog]

  @doc """
  After the last piece: `{:ok, []}` when the root was closed (everything
  after it went out with the pieces), `:not_xml` for a body that was empty or only
  whitespace, `{:error, reason}` for one that ended inside the root or the
  prolog.
  """
  @spec finish(t()) :: {:ok, [piece()]} | :not_xml | {:error, atom()}
  def finish(%__MODULE__{phase: :start}), do: :not_xml
  def finish(%__MODULE__{phase: :epilog, buf: <<>>}), do: {:ok, []}
  def finish(%__MODULE__{phase: :epilog}), do: {:error, :not_well_formed}
  def finish(%__MODULE__{phase: :prolog}), do: {:error, :no_root}
  def finish(%__MODULE__{}), do: {:error, :root_not_closed}

  # One markup construct or text run at a time, until the buffer holds only
  # an incomplete one.
  defp scan(%{buf: <<>>} = st, pieces), do: held(st, pieces)

  defp scan(%{phase: :record} = st, pieces) do
    case take(st.buf, st.resume) do
      {:more, resume} ->
        held(%{st | resume: resume}, pieces)

      {:error, _reason} = error ->
        error

      {kind, token, rest} ->
        depth = st.depth + depth_change(kind)
        record = [st.record, token]
        st = %{st | record_bytes: st.record_bytes + byte_size(token), resume: nil}

        if depth == 0,
          do:
            scan(
              %{st | phase: :content, buf: rest, record: [], record_bytes: 0, depth: 0},
              [{:record, IO.iodata_to_binary(record)} | pieces]
            ),
          else: scan(%{st | buf: rest, record: record, depth: depth}, pieces)
    end
  end

  defp scan(st, pieces) do
    case take(st.buf, st.resume) do
      {:more, resume} -> held(%{st | resume: resume}, pieces)
      {:error, _reason} = error -> error
      {kind, token, rest} -> outside(kind, token, %{st | buf: rest, resume: nil}, pieces)
    end
  end

  # A token outside any record: in the prolog, the root's content or the
  # epilog.
  defp outside(:text, token, %{phase: :prolog} = st, pieces) do
    if blank?(strip_bom(token)),
      do: scan(st, [{:text, token} | pieces]),
      else: {:error, :text_before_root}
  end

  defp outside(:text, token, %{phase: :epilog} = st, pieces) do
    if blank?(token), do: scan(st, [{:text, token} | pieces]), else: {:error, :text_after_root}
  end

  defp outside(kind, _token, %{phase: phase}, _pieces)
       when kind in [:cdata, :end] and phase in [:prolog, :epilog],
       do: {:error, :not_well_formed}

  defp outside(kind, _token, %{phase: :epilog}, _pieces) when kind in [:start, :empty],
    do: {:error, :text_after_root}

  defp outside(kind, token, %{phase: :prolog} = st, pieces) when kind in [:start, :empty] do
    phase = if kind == :empty, do: :epilog, else: :content
    scan(%{st | phase: phase, root: tag_name(token)}, [{:text, token} | pieces])
  end

  defp outside(:end, token, %{phase: :content} = st, pieces) do
    if tag_name(token) == st.root,
      do: scan(%{st | phase: :epilog}, [{:text, token} | pieces]),
      else: {:error, :bad_nesting}
  end

  defp outside(:start, token, %{phase: :content} = st, pieces),
    do:
      scan(
        %{st | phase: :record, record: [token], record_bytes: byte_size(token), depth: 1},
        pieces
      )

  defp outside(:empty, token, %{phase: :content} = st, pieces),
    do: scan(st, [{:record, token} | pieces])

  defp outside(_kind, token, st, pieces), do: scan(st, [{:text, token} | pieces])

  # What waits for the next piece: an incomplete construct, and the record
  # it may belong to.
  defp held(st, pieces) do
    if byte_size(st.buf) + st.record_bytes > st.max,
      do: {:error, :element_too_large},
      else: {:ok, Enum.reverse(pieces), st}
  end

  defp depth_change(:start), do: 1
  defp depth_change(:end), do: -1
  defp depth_change(_kind), do: 0

  # The next construct at the start of `buf`: `{kind, token, rest}`, or
  # `{:more, resume}` when it is not complete yet, `resume` saying where the
  # search stopped so the next piece goes on from there instead of
  # rescanning the construct from its start (the buffer only grows at its
  # end until a token is taken). Text runs to the next `<`; at the end of
  # the buffer it is taken whole (the next piece may add to it, a text
  # token is never judged by its end).
  defp take(<<"<!--", _rest::binary>> = buf, resume), do: until(buf, "-->", 4, :comment, resume)

  defp take(<<"<![CDATA[", _rest::binary>> = buf, resume),
    do: until(buf, "]]>", 9, :cdata, resume)

  defp take(<<"<?", _rest::binary>> = buf, resume), do: until(buf, "?>", 2, :pi, resume)
  defp take(<<"<!DOCTYPE", _rest::binary>>, _resume), do: {:error, :doctype}
  defp take(<<"<!", rest::binary>>, _resume) when byte_size(rest) < 7, do: {:more, nil}
  defp take(<<"<!", _rest::binary>>, _resume), do: {:error, :not_well_formed}
  defp take(<<"<">>, _resume), do: {:more, nil}
  defp take(<<"</", _rest::binary>> = buf, resume), do: tag(buf, :end, resume)
  defp take(<<"<", _rest::binary>> = buf, resume), do: tag(buf, :start, resume)

  defp take(buf, _resume) do
    case :binary.match(buf, "<") do
      :nomatch -> {:text, buf, <<>>}
      {at, 1} -> {:text, binary_part(buf, 0, at), binary_part(buf, at, byte_size(buf) - at)}
    end
  end

  # The mark may straddle the old end of the buffer: the search resumes
  # just before it.
  defp until(buf, mark, from, kind, resume) do
    from =
      case resume do
        {:until, searched} -> max(from, searched - byte_size(mark) + 1)
        _none -> from
      end

    case :binary.match(buf, mark, scope: {from, byte_size(buf) - from}) do
      :nomatch ->
        {:more, {:until, byte_size(buf)}}

      {at, len} ->
        cut = at + len
        {kind, binary_part(buf, 0, cut), binary_part(buf, cut, byte_size(buf) - cut)}
    end
  end

  # A start or end tag up to its `>`, past any `>` inside a quoted
  # attribute value.
  defp tag(buf, kind, resume) do
    {at, quote} =
      case resume do
        {:tag, at, quote} -> {at, quote}
        _none -> {1, nil}
      end

    case tag_end(buf, at, quote) do
      {:more, _at, _quote} = more ->
        {:more, put_elem(more, 0, :tag)}

      {:error, _reason} = error ->
        error

      cut ->
        token = binary_part(buf, 0, cut)
        kind = if kind == :start and String.ends_with?(token, "/>"), do: :empty, else: kind
        {kind, token, binary_part(buf, cut, byte_size(buf) - cut)}
    end
  end

  defp tag_end(buf, at, quote) when at >= byte_size(buf), do: {:more, at, quote}

  defp tag_end(buf, at, quote) do
    case :binary.at(buf, at) do
      byte when quote == nil and byte in [?", ?'] -> tag_end(buf, at + 1, byte)
      ^quote -> tag_end(buf, at + 1, nil)
      ?> when quote == nil -> at + 1
      ?< when quote == nil -> {:error, :not_well_formed}
      _byte -> tag_end(buf, at + 1, quote)
    end
  end

  defp tag_name(token) do
    token
    |> String.trim_leading("</")
    |> String.trim_leading("<")
    |> String.split(["/", ">", " ", "\t", "\n", "\r"], parts: 2)
    |> hd()
  end

  defp blank?(text), do: skip_ws(text) == <<>>

  defp strip_bom(<<@bom, rest::binary>>), do: rest
  defp strip_bom(buf), do: buf

  # The first bytes of a byte order mark, its rest not here yet.
  defp bom_prefix?(buf), do: byte_size(buf) < 3 and String.starts_with?(@bom, buf)

  defp skip_ws(<<byte, rest::binary>>) when byte in @ws, do: skip_ws(rest)
  defp skip_ws(rest), do: rest
end
