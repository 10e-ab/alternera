defmodule AlterneraProxy.YamlFormat do
  @moduledoc """
  A YAML text laid out the one way, comments kept: the Format button of a
  stored schema's and an API definition's document editor, and the
  assistant's `format_yaml` tool.

  It goes line by line and changes only what sits around the values:

    * a nested mapping or sequence is indented two spaces under its
      parent, a sequence under a key included (`key:` then `  - a`);
    * `key:   value` becomes `key: value`, `-   a` becomes `- a`;
    * trailing spaces go, runs of blank lines become one, blank lines at
      the start go and the end has the newline it had;
    * a comment line takes the indentation of the line after it, unless
      it was written deeper than that line, at the end of a block: then
      it stays with the level it was written at, as a comment after the
      last line does;
    * a block scalar's lines (`|`, `>`) move with their key, their own
      indentation inside kept, tabs and trailing spaces included; one
      with an explicit indentation indicator (`|2`) moves by exactly what
      its key moved, and one that keeps its trailing blank lines (`|+`)
      keeps them all;
    * a flow collection or quoted scalar over several lines, and a plain
      scalar continued on the next lines, move by what their first line
      moved and are otherwise left as written;
    * a document marker (`---`) starts again at the left; what follows it
      on its line (`--- |`, `--- &a`) is read as a root value.

  Values, quotes, flow collections on one line, anchors, tags and the
  order of keys are left as written. The result is read back, every
  document of it, and compared with the text's own reading: a layout this
  does not understand would change the data, so it is refused (`:changed`,
  logged) and the text stays as it was.
  """

  require Logger

  alias AlterneraProxy.YamlValues

  @typedoc """
  `:invalid`: the text is not YAML that reads. `:changed`: the formatted
  text would read as other data. `:too_large`: the text is longer than
  `max_bytes/0`. `:failed`: the formatter crashed (logged).
  """
  @type error :: :invalid | :changed | :too_large | :failed

  # The longest text a save takes (an API definition's source,
  # `Pipelines.ApiDefinition`, 4 MiB); a schema's is shorter.
  @max_bytes 4_194_304

  @block_header ~r/^(?:[&!]\S*\s+)*[|>]([1-9][-+]?|[-+][1-9]?)?\s*(?:#.*)?$/
  @opener ~r/^(?:[&!]\S*(?:\s+[&!]\S*)*)?\s*(?:#.*)?$/

  @doc """
  The text formatted, or why it is left as it is. A blank text is
  returned as it is.
  """
  @spec format(String.t()) :: {:ok, String.t()} | {:error, error()}
  def format(text) when is_binary(text) do
    cond do
      byte_size(text) > @max_bytes -> {:error, :too_large}
      String.trim(text) == "" -> {:ok, text}
      true -> reformat(text)
    end
  end

  @doc "The longest text `format/1` takes, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "What an error says, for a person or the assistant."
  @spec message(error()) :: String.t()
  def message(:invalid), do: "The YAML does not read, so it was left as it is."

  def message(:changed),
    do: "The YAML is laid out in a way the formatter does not handle, so it was left as it is."

  def message(:too_large),
    do: "The YAML is longer than #{div(@max_bytes, 1_048_576)} MiB, so it was left as it is."

  def message(:failed), do: "The formatter could not run, so the YAML was left as it is."

  defp reformat(text) do
    with {:ok, data} <- read(text, :invalid) do
      formatted = layout(text)

      case read(formatted, :changed) do
        {:ok, ^data} ->
          {:ok, formatted}

        _other ->
          Logger.warning(
            "YamlFormat: formatting would change what the text reads as; left as it is"
          )

          {:error, :changed}
      end
    end
  rescue
    exception ->
      Logger.error(
        "YamlFormat: could not format: " <> Exception.format(:error, exception, __STACKTRACE__)
      )

      {:error, :failed}
  end

  # Every document of the text, so a change in one after a `---` is seen
  # too; the alias count (`YamlValues`) first, as every reader of YAML a
  # user gives does.
  defp read(text, error) do
    with nil <- YamlValues.problem(text),
         {:ok, documents} <- YamlElixir.read_all_from_string(text) do
      {:ok, unlined(documents)}
    else
      _problem -> {:error, error}
    end
  end

  # The parser reads a merge key (`<<: *base`) as `"<<"` and its line
  # (`"<<4"`): a key moved to another line is still the same key.
  defp unlined(%{} = map) do
    Map.new(map, fn {key, value} -> {merge_key(key), unlined(value)} end)
  end

  defp unlined(list) when is_list(list), do: Enum.map(list, &unlined/1)
  defp unlined(value), do: value

  defp merge_key("<<" <> line = key) do
    if line != "" and String.match?(line, ~r/^\d+$/), do: "<<", else: key
  end

  defp merge_key(key), do: key

  ## The layout

  defp layout(text) do
    newline? = String.ends_with?(text, "\n")

    state = %{
      out: [],
      stack: [],
      opens: nil,
      delta: 0,
      block: nil,
      flow: nil,
      comments: [],
      blank?: false
    }

    lines = text |> String.replace("\r\n", "\n") |> String.split("\n")
    # The text's last newline ends its last line: it is put back below.
    lines = if newline?, do: Enum.drop(lines, -1), else: lines

    state = lines |> Enum.reduce(state, &line/2) |> finish()
    body = state.out |> Enum.reverse() |> Enum.join("\n")

    if newline?, do: body <> "\n", else: body
  end

  # A document marker at the left ends a block scalar or a flow collection
  # of the document before it.
  defp line(<<"---", rest::binary>> = raw, state)
       when rest == "" or binary_part(rest, 0, 1) in [" ", "\t"],
       do: plain_line(raw, end_block(state))

  defp line("..." = raw, state), do: plain_line(raw, end_block(state))

  defp line(raw, %{block: block} = state) when block != nil, do: block_line(raw, block, state)
  defp line(raw, %{flow: flow} = state) when flow != nil, do: flow_line(raw, flow, state)
  defp line(raw, state), do: plain_line(raw, state)

  defp end_block(%{block: %{keep?: true, blanks: blanks}} = state) do
    out = Enum.reduce(blanks, state.out, fn _blank, out -> ["" | out] end)
    %{state | out: out, block: nil, flow: nil}
  end

  defp end_block(state), do: %{state | block: nil, flow: nil}

  # A block scalar's line: blank lines wait for the next one, which says
  # whether they are the scalar's or the gap after it.
  defp block_line(raw, block, state) do
    indent = indent(raw)

    cond do
      String.trim(raw) == "" ->
        %{state | block: %{block | blanks: [raw | block.blanks]}}

      indent > block.parent ->
        base = block.base || indent
        shift = block.shift || block.base_new - base

        # A blank line's spaces past the scalar's indentation are its
        # text, as a line's trailing spaces are: both kept.
        state =
          block.blanks
          |> Enum.reverse()
          |> Enum.reduce(state, fn blank, acc ->
            spaces = indent(blank)

            line =
              if spaces > base,
                do: pad(spaces + shift) <> String.trim_leading(blank, " "),
                else: ""

            %{acc | out: [line | acc.out]}
          end)

        # Only the indentation's spaces go: a tab after them is text.
        text = pad(indent + shift) <> String.trim_leading(raw, " ")
        %{state | out: [text | state.out], block: %{block | base: base, shift: shift, blanks: []}}

      # A keeping scalar (`|+`) holds the blank lines after it.
      block.keep? ->
        state =
          Enum.reduce(block.blanks, state, fn _blank, acc -> %{acc | out: ["" | acc.out]} end)

        plain_line(raw, %{state | block: nil})

      true ->
        plain_line(raw, %{state | block: nil, blank?: block.blanks != []})
    end
  end

  # A line of a flow collection or quoted scalar that started above.
  defp flow_line(raw, flow, state) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      emit(state, "")
    else
      state = emit(state, pad(indent(raw) + state.delta) <> trimmed)
      %{state | flow: walk(trimmed, flow)}
    end
  end

  defp plain_line(raw, state) do
    trimmed = String.trim(raw)
    indent = indent(raw)

    cond do
      trimmed == "" ->
        %{state | blank?: state.out != [] or state.comments != []}

      String.starts_with?(trimmed, "#") ->
        %{state | comments: [{indent, trimmed, state.blank?} | state.comments], blank?: false}

      marker?(trimmed) ->
        marker(trimmed, state)

      true ->
        content(trimmed, indent, state)
    end
  end

  defp marker?(trimmed) do
    trimmed in ["---", "..."] or String.starts_with?(trimmed, ["--- ", "%"])
  end

  # A document marker, at the left; what follows `--- ` on its line is the
  # document's root value: a block scalar's header, an anchor or a tag
  # over the block below, or a value of its own. The root level is -1, so
  # the lines under it are its children at 0.
  defp marker(trimmed, state) do
    state =
      state
      |> lead(0, 0, state.stack)
      |> Map.merge(%{stack: [], opens: nil, delta: 0})

    case trimmed do
      "--- " <> rest ->
        rest = String.trim(rest)
        state = emit(state, "--- " <> rest)
        root_value(rest, state)

      _marker ->
        emit(state, trimmed)
    end
  end

  defp root_value(value, state) do
    cond do
      Regex.match?(@block_header, value) ->
        # A root scalar's lines stay where they are.
        block = %{parent: -1, base_new: 0, base: nil, shift: 0, blanks: [], keep?: keep?(value)}
        %{state | block: block}

      Regex.match?(@opener, value) ->
        root = %{orig: -1, new: -2, compact: false}
        %{state | stack: [root], opens: %{orig: -1, new: -2, kind: :dash}}

      true ->
        %{state | flow: start_flow(value)}
    end
  end

  defp content(body, i, state) do
    dash? = dash?(body)
    # The levels as they were before this line closed any: a comment
    # written at the end of a block takes its level from them.
    open = state.stack

    case place(body, i, dash?, state) do
      {:continue, n} ->
        state = state |> lead(n, i, open) |> emit(pad(n) <> body)
        %{state | opens: nil}

      {:level, n, state} ->
        state = lead(state, n, i, open)
        {text, state} = structural(body, i, n, %{state | opens: nil})
        emit(state, pad(n) <> text)
    end
  end

  # Where a line goes: under the block the line above opened, beside a
  # level already on the stack, or, indented past the level it is in, as
  # the continuation of the line above.
  defp place(_body, i, _dash?, %{stack: []} = state),
    do: {:level, 0, %{state | opens: nil, stack: [%{orig: i, new: 0, compact: false}]}}

  defp place(_body, i, dash?, %{opens: %{} = opens} = state)
       when i > opens.orig or (i == opens.orig and dash? and opens.kind == :key) do
    level = %{orig: i, new: opens.new + 2, compact: i == opens.orig}
    {:level, level.new, %{state | stack: [level | state.stack]}}
  end

  defp place(_body, i, dash?, %{stack: [top | _]} = state) do
    if i > top.orig do
      {:continue, max(0, i + state.delta)}
    else
      case pop(state.stack, i, dash?) do
        [%{orig: ^i, new: n} | _] = stack ->
          {:level, n, %{state | stack: stack}}

        _below ->
          {:continue, max(0, i + state.delta)}
      end
    end
  end

  defp pop([top | rest], i, dash?) when top.orig > i, do: pop(rest, i, dash?)

  defp pop([%{orig: i, compact: true} | rest], i, false), do: pop(rest, i, false)

  defp pop(stack, _i, _dash?), do: stack

  # A line that is part of the structure, at its new indentation `n`.
  defp structural(body, i, n, state) do
    if dash?(body) do
      rest = binary_part(body, 1, byte_size(body) - 1)
      item = String.trim_leading(rest)

      if item == "" do
        {"-", %{state | opens: %{orig: i, new: n, kind: :dash}, delta: n - i}}
      else
        col = i + 1 + byte_size(rest) - byte_size(item)
        {text, state} = item(item, {i, n}, col, state)
        {"- " <> text, state}
      end
    else
      case split_key(body) do
        {key, value} ->
          text = if value == "", do: key <> ":", else: key <> ": " <> value
          {text, value(value, {i, n}, :key, %{state | delta: n - i})}

        nil ->
          {body, value(body, {i, n}, :key, %{state | delta: n - i})}
      end
    end
  end

  # What follows a sequence entry's dash, at column `col`: a nested entry
  # or a mapping opens a level at that column.
  defp item(body, {i, n}, col, state) do
    if dash?(body) or split_key(body) != nil do
      level = %{orig: col, new: n + 2, compact: false}
      structural(body, col, n + 2, %{state | stack: [level | state.stack]})
    else
      {body, value(body, {i, n}, :dash, %{state | delta: n + 2 - col})}
    end
  end

  # A key's or an entry's value: one that opens a block under it, a block
  # scalar's header, or a value that may go on over the next lines. `{i,
  # n}` is the key's or the dash's indentation, before and after.
  defp value(value, {i, n}, kind, state) do
    cond do
      Regex.match?(@block_header, value) ->
        [_ | indicator] = Regex.run(@block_header, value)
        explicit? = Enum.any?(indicator, &String.match?(&1, ~r/\d/))
        shift = if explicit?, do: n - i

        block = %{
          parent: i,
          base_new: n + 2,
          base: nil,
          shift: shift,
          blanks: [],
          keep?: keep?(value)
        }

        %{state | block: block}

      Regex.match?(@opener, value) ->
        %{state | opens: %{orig: i, new: n, kind: kind}}

      true ->
        %{state | flow: start_flow(value)}
    end
  end

  defp keep?(header) do
    [_ | indicator] = Regex.run(@block_header, header)
    Enum.any?(indicator, &String.contains?(&1, "+"))
  end

  # `key: value` split at the colon that ends the key, or nil.
  defp split_key(body) do
    case :binary.first(body) do
      quote when quote in [?", ?'] ->
        with {:ok, close} <- closing_quote(body, quote, 1),
             key = binary_part(body, 0, close + 1),
             after_key = binary_part(body, close + 1, byte_size(body) - close - 1),
             <<?:, rest::binary>> <- String.trim_leading(after_key),
             true <- rest == "" or String.match?(rest, ~r/^\s/) do
          {key, String.trim(rest)}
        else
          _ -> nil
        end

      first when first in ~c"[{?&!*|>#%@`" ->
        nil

      _plain ->
        plain_key(body)
    end
  end

  defp plain_key(body) do
    with [{at, 1} | _] <- Regex.run(~r/:(?=\s|$)/, body, return: :index),
         key = binary_part(body, 0, at),
         false <- String.contains?(key, " #") do
      rest = binary_part(body, at + 1, byte_size(body) - at - 1)
      {String.trim_trailing(key), String.trim(rest)}
    else
      _ -> nil
    end
  end

  # The byte offset of the quote that closes the one at offset 0.
  defp closing_quote(<<_open, rest::binary>>, quote, at), do: close(rest, quote, at)

  defp close(<<?\\, _escaped, rest::binary>>, ?", at), do: close(rest, ?", at + 2)
  defp close(<<?', ?', rest::binary>>, ?', at), do: close(rest, ?', at + 2)
  defp close(<<quote, _rest::binary>>, quote, at), do: {:ok, at}
  defp close(<<_byte, rest::binary>>, quote, at), do: close(rest, quote, at + 1)
  defp close(<<>>, _quote, _at), do: :error

  defp dash?("-"), do: true
  defp dash?(<<?-, c, _::binary>>) when c in [?\s, ?\t], do: true
  defp dash?(_body), do: false

  ## Flow collections and quoted scalars over several lines

  # A value that starts a quoted scalar or a flow collection is walked to
  # see whether it ends on its line; nil when it does (or is plain).
  defp start_flow(<<first, _::binary>> = value) when first in ~c"\"'[{",
    do: walk(value, %{depth: 0, quote: nil})

  defp start_flow(_value), do: nil

  defp walk(text, flow) do
    flow = scan(text, flow, true, true)
    if flow.depth <= 0 and flow.quote == nil, do: nil, else: flow
  end

  defp scan(<<>>, flow, _token?, _space?), do: flow

  defp scan(<<?\\, _escaped, rest::binary>>, %{quote: ?"} = flow, _t, _s),
    do: scan(rest, flow, false, false)

  defp scan(<<?", rest::binary>>, %{quote: ?"} = flow, _t, _s),
    do: scan(rest, %{flow | quote: nil}, false, false)

  defp scan(<<?', ?', rest::binary>>, %{quote: ?'} = flow, _t, _s),
    do: scan(rest, flow, false, false)

  defp scan(<<?', rest::binary>>, %{quote: ?'} = flow, _t, _s),
    do: scan(rest, %{flow | quote: nil}, false, false)

  defp scan(<<_byte, rest::binary>>, %{quote: q} = flow, _t, _s) when q != nil,
    do: scan(rest, flow, false, false)

  defp scan(<<c, rest::binary>>, flow, token?, _space?) when c in [?\s, ?\t],
    do: scan(rest, flow, token?, true)

  defp scan(<<?#, _rest::binary>>, flow, _token?, true), do: flow

  defp scan(<<c, rest::binary>>, flow, _t, _s) when c in [?[, ?{],
    do: scan(rest, %{flow | depth: flow.depth + 1}, true, false)

  defp scan(<<c, rest::binary>>, flow, _t, _s) when c in [?], ?}],
    do: scan(rest, %{flow | depth: flow.depth - 1}, false, false)

  defp scan(<<c, rest::binary>>, flow, _t, _s) when c in [?,, ?:],
    do: scan(rest, flow, true, false)

  defp scan(<<q, rest::binary>>, flow, true, _s) when q in [?", ?'],
    do: scan(rest, %{flow | quote: q}, false, false)

  defp scan(<<_byte, rest::binary>>, flow, _t, _s), do: scan(rest, flow, false, false)

  ## Output

  # The comments waiting for the line at `i` (written there, `n` once
  # laid out), and the blank line before it. A comment written deeper
  # than the line ends the block above it, so it keeps the level it was
  # written at among the levels open before the line (`open`).
  defp lead(state, n, i, open) do
    state =
      state.comments
      |> Enum.reverse()
      |> Enum.reduce(state, fn {indent, text, blank?}, acc ->
        acc |> gap(blank?) |> emit(pad(comment_at(open, indent, i, n)) <> text)
      end)

    state |> gap(state.blank?) |> Map.merge(%{comments: [], blank?: false})
  end

  # A comment at `indent` before the line at `i` (laid out at `n`): with
  # the level it was written in when that level is deeper than the line's
  # (it closed a block), else with the line.
  defp comment_at(open, indent, i, n) do
    case Enum.find(open, &(&1.orig <= indent)) do
      %{orig: orig, new: new} when orig > i -> max(new, 0)
      _line -> n
    end
  end

  # The new indentation of the deepest open level at or left of `indent`.
  defp level_of(stack, indent, default) do
    case Enum.find(stack, &(&1.orig <= indent)) do
      %{new: new} -> max(new, 0)
      nil -> default
    end
  end

  defp gap(state, true) when state.out != [], do: emit(state, "")
  defp gap(state, _blank?), do: state

  # A keeping scalar's blank lines at the end of the text, and the comments
  # after the last line, each at the level it was written at.
  defp finish(%{block: %{keep?: true, blanks: blanks}} = state) when blanks != [] do
    out = Enum.reduce(blanks, state.out, fn _blank, out -> ["" | out] end)
    finish(%{state | out: out, block: nil})
  end

  defp finish(%{comments: []} = state), do: state

  defp finish(state) do
    state.comments
    |> Enum.reverse()
    |> Enum.reduce(%{state | comments: []}, fn {indent, text, blank?}, acc ->
      acc |> gap(blank?) |> emit(pad(level_of(state.stack, indent, 0)) <> text)
    end)
  end

  defp emit(state, text), do: %{state | out: [String.trim_trailing(text, " ") | state.out]}

  defp indent(raw), do: byte_size(raw) - byte_size(String.trim_leading(raw, " "))

  defp pad(n) when n > 0, do: String.duplicate(" ", n)
  defp pad(_n), do: ""
end
