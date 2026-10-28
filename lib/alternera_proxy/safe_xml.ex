defmodule AlterneraProxy.SafeXml do
  @max_new_atoms 1_000

  @moduledoc """
  The one way a traffic body reaches `:xmerl_scan`.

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

  defp describe(:too_many_new_names),
    do: "it would create more than #{@max_new_atoms} new atoms"

  defp describe(:atom_budget_spent),
    do:
      "the atom budget for XML is spent " <>
        "(#{:erlang.system_info(:atom_count)} of #{:erlang.system_info(:atom_limit)} atoms in use)"
end
