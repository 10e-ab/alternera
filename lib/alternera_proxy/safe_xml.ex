defmodule AlterneraProxy.SafeXml do
  @max_new_atoms 1_000

  @moduledoc """
  The one way a traffic body reaches `:xmerl_scan`, and the one way an XPath
  expression reaches `:xmerl_xpath` (`xpath/3`).

  XPath matching and the XML pretty-printer need xmerl's record tree, and
  `:xmerl_scan` is not safe on input it did not write:

    * a `DOCTYPE` makes it read the path or URI the document names, and
      parse whatever declarations the document carries;
    * every element name, attribute name, namespace URI, processing
      instruction target and declared encoding becomes an atom. Atoms are
      never collected, and a full atom table stops the VM.

  `scan/2` therefore reads the document first with `:xmerl_sax_parser`,
  which creates no atoms and is told to fetch nothing, and hands it to
  `:xmerl_scan` only when all of this holds:

    * it is well-formed, in an encoding the SAX parser knows;
    * it has no `DOCTYPE`, so there is nothing to fetch and no entity to
      expand;
    * it would create at most #{@max_new_atoms} atoms that do not exist yet;
    * those new atoms fit the node's budget: XML may fill the atom table to
      half of `:erlang.system_info(:atom_limit)`, no further.

  Once the budget is spent, a document whose names are all known atoms is
  still parsed and any other is refused until the node restarts. That is
  the price of keeping xmerl: the alternative to refusing is the VM
  stopping for every tenant.
  """

  require Logger

  @type reason ::
          :malformed | :doctype | :too_many_new_names | :atom_budget_spent

  @doc """
  Parses `body` into xmerl's record tree, or says why it was not parsed.

  `:malformed` is the ordinary answer for a body that is not XML and is not
  logged; the three refusals of a well-formed document are.

  `opts[:atom_ceiling]` replaces the node's atom budget, for tests.
  """
  @spec scan(binary(), keyword()) :: {:ok, tuple()} | {:error, reason()}
  def scan(body, opts \\ []) when is_binary(body) do
    with {:ok, new_atoms} <- count_new_atoms(body),
         :ok <- check_budget(new_atoms, opts) do
      xmerl_scan(body)
    else
      {:error, :malformed} = malformed ->
        malformed

      {:error, reason} = refused ->
        Logger.warning("[SafeXml] #{byte_size(body)} B document not parsed: #{describe(reason)}")

        refused
    end
  end

  @max_xpath_bytes 4_096
  # Room for a long namespaced path that matches nothing in the document:
  # each `prefix:local` step counts up to three names (see
  # `count_new_xpath_atoms/1`), so twenty unseen steps fit.
  @max_new_xpath_atoms 64

  @type xpath_reason ::
          :xpath_too_long | :too_many_new_names | :atom_budget_spent | :invalid_xpath

  @doc """
  Evaluates `xpath` against a tree `scan/2` returned: the one way an XPath
  expression reaches `:xmerl_xpath`.

  The expression is as untrusted as the document. A user writes it in a test
  or a condition, and `:xmerl_xpath` turns every element name, prefix,
  variable and function name in it into an atom, so a few megabytes of
  `//n1|//n2|…` filled the atom table and stopped the VM for every tenant.
  The names are therefore read first, without creating any, and the
  expression is evaluated only when it is at most #{@max_xpath_bytes} bytes,
  would create at most #{@max_new_xpath_atoms} atoms that do not exist yet,
  and those fit the same node budget documents draw on.

  XPath 2.0 namespace wildcards are rewritten first
  (`AlterneraProxy.XPathUtils.normalize_namespace_wildcards/1`). An
  expression `:xmerl_xpath` cannot parse answers `{:error, :invalid_xpath}`.

  `opts[:atom_ceiling]` replaces the node's atom budget, for tests.
  """
  @spec xpath(tuple(), String.t(), keyword()) :: {:ok, list() | term()} | {:error, xpath_reason()}
  def xpath(document, xpath, opts \\ []) when is_tuple(document) and is_binary(xpath) do
    with :ok <- check_xpath_length(xpath),
         xpath = AlterneraProxy.XPathUtils.normalize_namespace_wildcards(xpath),
         {:ok, new_atoms} <- count_new_xpath_atoms(xpath),
         :ok <- check_budget(new_atoms, opts) do
      evaluate_xpath(document, xpath)
    else
      {:error, reason} = refused ->
        Logger.warning(
          "[SafeXml] #{byte_size(xpath)} B XPath expression not evaluated: " <>
            describe_xpath(reason)
        )

        refused
    end
  end

  # An expression has a limit of its own on new names; the other reasons read
  # as they do for a document.
  defp describe_xpath(:too_many_new_names),
    do: "it would create more than #{@max_new_xpath_atoms} new atoms"

  defp describe_xpath(reason), do: describe(reason)

  defp check_xpath_length(xpath) when byte_size(xpath) > @max_xpath_bytes,
    do: {:error, :xpath_too_long}

  # Text that is not UTF-8 is no expression, and the name count below (a
  # Unicode pattern, a charlist) raises on it.
  defp check_xpath_length(xpath) do
    if String.valid?(xpath), do: :ok, else: {:error, :invalid_xpath}
  end

  # Deliberately wider than the scanner's own tokens: string literals are
  # dropped (they never become atoms), and every run of name characters left
  # counts, whole and by its parts. `:xmerl_xpath_scan` makes `local`,
  # `prefix:local` and, for a function, `prefix ++ local`. Counting a number
  # or an axis name too costs nothing, since those already exist or are few.
  #
  # A name character is what the scanner itself takes for one
  # (`:xmerl_lib.is_namechar/1`: letters and digits, `.`, `-`, `_`, `:`, and
  # the combining and extender characters). A class of our own that left one
  # out split `a·b` into `a` and `b`, two atoms that exist, while the
  # scanner made the atom `a·b`: names it never counted.
  defp count_new_xpath_atoms(xpath) do
    new_atoms =
      Regex.replace(~r/"[^"]*"|'[^']*'/u, xpath, " ")
      |> String.to_charlist()
      |> Enum.chunk_by(&:xmerl_lib.is_namechar/1)
      |> Enum.filter(fn [char | _] -> :xmerl_lib.is_namechar(char) end)
      |> Enum.flat_map(&xpath_atom_candidates(List.to_string(&1)))
      |> Enum.uniq()
      |> Enum.count(&(not atom?(String.to_charlist(&1))))

    if new_atoms > @max_new_xpath_atoms,
      do: {:error, :too_many_new_names},
      else: {:ok, new_atoms}
  end

  defp xpath_atom_candidates(token) do
    parts = String.split(token, ":", trim: true)
    Enum.reject([token, Enum.join(parts) | parts], &(&1 == ""))
  end

  defp evaluate_xpath(document, xpath) do
    {:ok, :xmerl_xpath.string(String.to_charlist(xpath), document)}
  rescue
    error -> invalid_xpath(xpath, error)
  catch
    kind, reason -> invalid_xpath(xpath, {kind, reason})
  end

  # Logged with what `:xmerl_xpath` raised or threw, so a fault of ours in the
  # evaluation does not read as a user's bad expression.
  defp invalid_xpath(xpath, failure) do
    Logger.warning(
      "[SafeXml] #{byte_size(xpath)} B XPath expression not evaluated: " <>
        "#{describe(:invalid_xpath)} (#{inspect(failure, limit: 20, printable_limit: 200)})"
    )

    {:error, :invalid_xpath}
  end

  # -- First read: no atoms, nothing fetched ---------------------------------

  defp count_new_atoms(body) do
    options = [
      {:event_fun, &sax_event/3},
      {:event_state, {MapSet.new(), 0}},
      {:external_entities, :none},
      :disallow_entities
    ]

    case :xmerl_sax_parser.stream(body, options) do
      {:ok, {_seen, new_atoms}, _rest} -> {:ok, new_atoms}
      {:refused, _location, reason, _end_tags, _state} -> {:error, reason}
      _fatal_error -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _kind, _reason -> {:error, :malformed}
  end

  # A throw of `{tag, reason}` stops the parser, which returns it as
  # `{tag, location, reason, end_tags, state}`.
  defp sax_event({:startDTD, _name, _public_id, _system_id}, _location, _state),
    do: throw({:refused, :doctype})

  # `<!DOCTYPE r>` — no subset and no external id — has no `startDTD`.
  defp sax_event(:endDTD, _location, _state), do: throw({:refused, :doctype})

  defp sax_event({:startElement, _uri, _local, qname, attributes}, _location, state) do
    Enum.reduce(attributes, note(state, qualified(qname)), fn
      {_uri, prefix, name, _value}, state -> note(state, qualified({prefix, name}))
    end)
  end

  # xmerl_scan sees the declaration as an attribute and keeps its URI as an
  # atom too.
  defp sax_event({:startPrefixMapping, prefix, uri}, _location, state) do
    attribute = if prefix == [], do: ~c"xmlns", else: ~c"xmlns:" ++ prefix
    state |> note(attribute) |> note(uri)
  end

  defp sax_event({:processingInstruction, target, _data}, _location, state),
    do: note(state, target)

  defp sax_event(_event, _location, state), do: state

  defp qualified({[], local}), do: local
  defp qualified({prefix, local}), do: prefix ++ ~c":" ++ local

  defp note({seen, new_atoms} = state, name) do
    cond do
      MapSet.member?(seen, name) -> state
      atom?(name) -> {MapSet.put(seen, name), new_atoms}
      new_atoms < @max_new_atoms -> {MapSet.put(seen, name), new_atoms + 1}
      true -> throw({:refused, :too_many_new_names})
    end
  end

  defp atom?(name) do
    _ = :erlang.list_to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  defp check_budget(0, _opts), do: :ok

  defp check_budget(new_atoms, opts) do
    ceiling = Keyword.get_lazy(opts, :atom_ceiling, &atom_ceiling/0)

    if :erlang.system_info(:atom_count) + new_atoms > ceiling,
      do: {:error, :atom_budget_spent},
      else: :ok
  end

  defp atom_ceiling, do: div(:erlang.system_info(:atom_limit), 2)

  # -- Second read: the tree --------------------------------------------------

  # The document's own encoding declaration decides how it is decoded, so
  # xmerl is fed bytes. The first read let no DOCTYPE through; the two
  # options say the same thing to xmerl itself.
  defp xmerl_scan(body) do
    options = [quiet: true, allow_entities: false, fetch_fun: &refuse_fetch/2]

    case :xmerl_scan.string(:binary.bin_to_list(body), options) do
      {document, _rest} when is_tuple(document) -> {:ok, document}
      _ -> {:error, :malformed}
    end
  rescue
    _ -> {:error, :malformed}
  catch
    _kind, _reason -> {:error, :malformed}
  end

  defp refuse_fetch(_uri, _scanner), do: {:error, :external_fetch_refused}

  defp describe(:doctype), do: "it has a DOCTYPE"
  defp describe(:xpath_too_long), do: "it is longer than #{@max_xpath_bytes} bytes"
  defp describe(:invalid_xpath), do: "it is not a valid XPath 1.0 expression"

  defp describe(:too_many_new_names),
    do: "it would create more than #{@max_new_atoms} new atoms"

  defp describe(:atom_budget_spent),
    do:
      "the atom budget for XML is spent " <>
        "(#{:erlang.system_info(:atom_count)} of #{:erlang.system_info(:atom_limit)} atoms in use)"
end
