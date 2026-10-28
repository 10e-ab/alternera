defmodule AlterneraProxy.Matching.Heads do
  @moduledoc """
  Which facts a compiled clause head may prove for a list of conditions
  (`specs/044-unified-matching-master/contracts/matching.md` §3).

  Both compilers call `heads/3` and render their clause heads from the map
  it returns; the conditions it does not list in `covered` stay in the
  clause body, where the compiled module calls the interpreted evaluator
  (`AlterneraProxy.Matching`) by name. A head fact is therefore always
  NECESSARY for its condition to hold, and a covered condition's fact is
  also SUFFICIENT — the head proves exactly what
  `AlterneraProxy.Matching.Conditions` would answer for it.

  ## Runtime slots the head is compared against

  The compilers derive these from the request; a head literal only means
  what `Matching.Conditions` means when the slot is derived this way.

    * `method` — the upcased request method.
    * `path` — the request path with its leading `/` run trimmed
      (`Operators.paths_equal?/2` and `path_starts_with?/2` reduce to the
      trimmed form: raw equality implies trimmed equality, and a raw prefix
      implies a trimmed prefix).
    * `host` — the request host, `HostPattern.normalize/1`d (downcased,
      trailing dot and brackets stripped; `""` when there is none).
    * `port` — the request port (`HttpUtils.extract_port_from_request/1`,
      which reads `:port` first). A host pattern's `:port`, else the first
      bakeable port condition, fills it.
    * `header` — the normalised headers (downcased names).
    * `query` — the parsed query parameters.
    * `url` — the normalised request URL (`Matching.URL`), with or without
      its query.

  A path `equals` bakes the pattern's path without its `?query`. A path
  `equals_with_query` bakes the same `{:equals, path}` and is never
  covered: the query string is compared in the clause body.

  A path `template` bakes `{:starts_with, prefix}`, the literal segments
  before its first parameter (`Matching.PathTemplate.literal_prefix/1`),
  and is never covered: the prefix is necessary, the template stays in the
  clause body. A template that starts with a parameter bakes nothing.

  ## Never baked

  A condition that is not a map, is disabled (`"enabled"` falsy), is
  negated (`Pipelines.Matcher.negated?/1`), or carries `{{` in `value`,
  `pattern` or `expected_value` (a variable substituted at evaluation time)
  is never baked and never covered.

  ## Indexes

  `covered` holds positions in the `conditions` list as given, counting
  every entry (skipped ones too), so a compiler drops exactly the covered
  positions from the same list to get its residual conditions.
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Matching.{Conditions, PathTemplate, URL}
  alias AlterneraProxy.Pipelines

  @type slot :: :method | :path | :host | :port | :header | :query | :url

  @type head :: %{
          method: :any | {:exact, String.t()},
          path:
            :any
            | {:equals, String.t()}
            | {:starts_with, String.t()}
            | {:prefilter_equals, String.t()}
            | {:prefilter_starts_with, String.t()},
          host: :any | {:exact, String.t()} | {:suffix, String.t()} | {:prefilter, String.t()},
          port: :any | {:exact, integer()},
          header: [{String.t(), String.t()}],
          query: [{String.t(), String.t()}],
          url:
            nil
            | {:nurl_equals | :nurl_nq_equals | :nurl_starts_with, String.t()},
          host_proven?: boolean(),
          covered: MapSet.t(non_neg_integer())
        }

  @variable_fields ["value", "pattern", "expected_value"]
  @url_operators ["equals", "equals_without_query", "starts_with"]

  @doc """
  The head for `conditions` (a list; anything else has no conditions) and a
  pipeline's `host_pattern` (`nil` for mocks and spies, which have none).

  Options: `:slots` — the slots the caller renders (default: all). A slot
  not listed is never filled and its conditions are never covered.
  `:suffix_hosts` — the caller can render a `*.suffix` host pattern
  (`{:suffix, suffix}`: every host ending in `"." <> suffix`, never the
  suffix itself), so it is proven in the head; otherwise it is left to the
  clause body. Default false.

  `host_pattern` is read with `AlterneraProxy.HostPattern.parse/1`.
  `host_proven?` says whether the head alone proves it: true for no
  pattern, the any-host tier and an exact host (with its `:port` when one
  is given); false for the suffix and pattern tiers and for a pattern that
  does not parse, which the clause body re-checks with the interpreted host
  matcher.
  """
  @spec heads(term(), String.t() | nil, keyword()) :: head()
  def heads(conditions, host_pattern, opts \\ []) do
    slots = Keyword.get(opts, :slots, [:method, :path, :host, :port, :header, :query, :url])

    indexed = bakeable_indexed(conditions)

    {pattern_host, pattern_port, host_proven?} =
      host_pattern_head(host_pattern, slots, Keyword.get(opts, :suffix_hosts, false))

    {method, method_covered} = if :method in slots, do: method_head(indexed), else: {:any, []}
    {path, path_covered} = if :path in slots, do: path_head(indexed), else: {:any, []}

    {host, host_covered} = pattern_slot_head(:host, pattern_host, indexed, slots)
    {port, port_covered} = pattern_slot_head(:port, pattern_port, indexed, slots)

    {header, header_covered} =
      if :header in slots, do: map_equals_head(indexed, :header), else: {[], []}

    {query, query_covered} =
      if :query in slots, do: map_equals_head(indexed, :query), else: {[], []}

    {url, url_covered, host, path} =
      if :url in slots, do: url_head(indexed, host, path, slots), else: {nil, [], host, path}

    %{
      method: method,
      path: path,
      host: host,
      port: port,
      header: header,
      query: query,
      url: url,
      host_proven?: host_proven?,
      covered:
        MapSet.new(
          method_covered ++
            path_covered ++
            host_covered ++ port_covered ++ header_covered ++ query_covered ++ url_covered
        )
    }
  end

  # -- bakeable ---------------------------------------------------------------

  defp bakeable_indexed(conditions) when is_list(conditions) do
    conditions
    |> Enum.with_index()
    |> Enum.filter(fn {condition, _index} -> bakeable?(condition) end)
  end

  defp bakeable_indexed(_conditions), do: []

  defp bakeable?(condition) when is_map(condition) do
    Map.get(condition, "enabled", true) not in [false, nil] and
      not Pipelines.Matcher.negated?(condition) and
      not carries_variable?(condition)
  end

  defp bakeable?(_condition), do: false

  defp carries_variable?(condition) do
    Enum.any?(@variable_fields, fn field ->
      case Map.get(condition, field) do
        value when is_binary(value) -> String.contains?(value, "{{")
        _ -> false
      end
    end)
  end

  # The stored operator, else the legacy "comparison", else "equals" — the
  # reading `Matching.Conditions` uses.
  defp operator(condition) do
    Map.get(condition, "operator") || Map.get(condition, "comparison") || "equals"
  end

  defp of_type(indexed, types) do
    Enum.filter(indexed, fn {condition, _index} -> Map.get(condition, "type") in types end)
  end

  # -- host_pattern (pipelines' column) ----------------------------------------

  # `HostPattern.parse/1` is the grammar the interpreted matcher
  # (`Pipelines.Matcher.host_matches?/2`) reads. An exact host is already
  # normalised (downcased, trailing dot stripped, IPv6 canonical), the form
  # of the `HostPattern.normalize/1`d host slot, so the head literal proves
  # it — with its `:port` on the port slot. A `*.suffix` is proven as
  # `{:suffix, suffix}` when the caller renders one (`:suffix_hosts`);
  # otherwise it, and every pattern-tier host, is left to the clause body
  # (`Pipelines.Matcher.compiled_host_matches?/2`).
  # A pattern that does not parse matches no host in the interpreted
  # matcher; the head leaves it unproven, so the clause body's host check
  # answers false (the pipelines compiler drops such an entry outright).
  defp host_pattern_head(nil, _slots, _suffix?), do: {:any, :any, true}

  defp host_pattern_head(pattern, slots, suffix?) when is_binary(pattern) do
    case HostPattern.parse(pattern) do
      {:ok, :any} ->
        {:any, :any, true}

      {:ok, {:exact, host, port}} ->
        proven_host_head({:exact, host}, port, slots)

      {:ok, {:suffix, suffix, port}} when suffix? ->
        proven_host_head({:suffix, suffix}, port, slots)

      {:ok, {tier, _value, _port}} when tier in [:suffix, :pattern] ->
        {:any, :any, false}

      {:error, _reason} ->
        {:any, :any, false}
    end
  end

  defp host_pattern_head(_pattern, _slots, _suffix?), do: {:any, :any, false}

  # The head proves the host only when the caller renders the host slot, and
  # the port slot too when the pattern names a port.
  defp proven_host_head(host, port, slots) do
    if :host in slots and (port == nil or :port in slots),
      do: {host, port_head(port), true},
      else: {:any, :any, false}
  end

  # A host or port the pattern proves fills its slot; otherwise the slot
  # takes a host or port condition's literal, when the caller renders it.
  defp pattern_slot_head(slot, :any, indexed, slots) do
    if slot in slots, do: condition_slot_head(slot, indexed), else: {:any, []}
  end

  defp pattern_slot_head(_slot, pattern_head, _indexed, _slots), do: {pattern_head, []}

  defp condition_slot_head(:host, indexed), do: host_condition_head(indexed)
  defp condition_slot_head(:port, indexed), do: port_condition_head(indexed)

  defp port_head(nil), do: :any
  defp port_head(port) when is_integer(port), do: {:exact, port}

  # -- method -----------------------------------------------------------------

  # A single method with operator equals: the evaluator compares the upcased
  # request method against the upcased value. Lists stay residual.
  defp method_head(indexed) do
    indexed
    |> of_type(["method"])
    |> Enum.find_value({:any, []}, fn {condition, index} ->
      case Map.get(condition, "value") do
        method when is_binary(method) ->
          if operator(condition) == "equals", do: {{:exact, String.upcase(method)}, [index]}

        _ ->
          nil
      end
    end)
  end

  # -- path -------------------------------------------------------------------

  defp path_head(indexed) do
    indexed
    |> of_type(["path"])
    |> Enum.find_value({:any, []}, fn {condition, index} ->
      pattern = Map.get(condition, "pattern") || Map.get(condition, "value")

      case operator(condition) do
        "equals" when is_binary(pattern) ->
          {{:equals, pattern |> URL.strip_query_params() |> String.trim_leading("/")}, [index]}

        # The path before the `?` is necessary; the query string stays in
        # the clause body, so its index is not covered.
        "equals_with_query" when is_binary(pattern) ->
          {{:equals, pattern |> URL.strip_query_params() |> String.trim_leading("/")}, []}

        "starts_with" when is_binary(pattern) ->
          {{:starts_with, String.trim_leading(pattern, "/")}, [index]}

        # The literal segments before the first parameter narrow the head;
        # the template itself stays residual, so its index is not covered.
        "template" ->
          case PathTemplate.literal_prefix(pattern) do
            prefix when is_binary(prefix) and prefix != "" -> {{:starts_with, prefix}, []}
            _none -> nil
          end

        _ ->
          nil
      end
    end)
  end

  # -- host condition ---------------------------------------------------------

  # Host equals compares `HostPattern.normalize/1`d hosts
  # (`Conditions.host_equal?/2`); the runtime slot is the normalised host, so
  # the literal is the normalised value. A value that carries a port never
  # equals the (port-less) request host and is left to the clause body.
  defp host_condition_head(indexed) do
    indexed
    |> of_type(["host"])
    |> Enum.find_value({:any, []}, fn {condition, index} ->
      with "equals" <- Conditions.canonical_operator("host", operator(condition)),
           {host, nil} when is_binary(host) <-
             HostPattern.split_host(Conditions.host_pattern(condition)) do
        {{:exact, host}, [index]}
      else
        _ -> nil
      end
    end)
  end

  # -- port condition ---------------------------------------------------------

  # A port condition compares its `value` with the request port whatever
  # its operator (`Conditions` reads `equals` only): an integer, or a string
  # that is all digits, is that port, so the port slot literal proves it.
  defp port_condition_head(indexed) do
    indexed
    |> of_type(["port"])
    |> Enum.find_value({:any, []}, fn {condition, index} ->
      case port_value(Map.get(condition, "value")) do
        nil -> nil
        port -> {{:exact, port}, [index]}
      end
    end)
  end

  defp port_value(port) when is_integer(port), do: port

  defp port_value(port) when is_binary(port) do
    case Integer.parse(port) do
      {value, ""} -> value
      _ -> nil
    end
  end

  defp port_value(_port), do: nil

  # -- header / query ---------------------------------------------------------

  # equals with a concrete non-empty value is proven by a map pattern on the
  # normalised headers / parsed query. A blank value asks for presence and a
  # `*` name is a prefix scan — neither can be baked. A name baked twice
  # cannot appear in one map pattern, so the first is baked and the others
  # stay residual.
  defp map_equals_head(indexed, kind) do
    types = if kind == :header, do: ["header", "headers"], else: ["query"]

    {pairs, covered} =
      indexed
      |> of_type(types)
      |> Enum.flat_map(fn {condition, index} ->
        name = Conditions.field_name(condition, kind)
        value = Map.get(condition, "value")

        if operator(condition) == "equals" and is_binary(name) and
             not String.contains?(name, "*") and is_binary(value) and value != "" do
          key = if kind == :header, do: String.downcase(name), else: name
          [{{key, value}, index}]
        else
          []
        end
      end)
      |> Enum.uniq_by(fn {{key, _value}, _index} -> key end)
      |> Enum.unzip()

    {Enum.sort(pairs), covered}
  end

  # -- url --------------------------------------------------------------------

  # The first url condition with equals / equals_without_query / starts_with
  # is proven in full: its pattern is normalised here with the functions the
  # evaluator applies at match time, and the head compares it with the
  # normalised request URL. Its host and path are also necessary-only
  # prefilters, used when no condition proves a host or path:
  #   equals / equals_without_query pin host and path;
  #   starts_with pins the path prefix, and the host only when the pattern
  #   continues past the host (otherwise a longer hostname could prefix-match).
  defp url_head(indexed, host, path, slots) do
    found =
      indexed
      |> of_type(["url"])
      |> Enum.find_value(fn {condition, index} ->
        pattern = Map.get(condition, "pattern") || Map.get(condition, "value")
        operator = Conditions.canonical_operator("url", operator(condition))

        if is_binary(pattern) and operator in @url_operators do
          {String.trim(pattern), operator, index}
        end
      end)

    case found do
      {pattern, operator, index} ->
        prefilters = url_prefilters(pattern, operator)

        {url_promotion(operator, URL.normalize_url(pattern)), [index],
         prefilter_host(host, prefilters[:host], slots),
         prefilter_path(path, prefilters[:path], slots)}

      nil ->
        {nil, [], host, path}
    end
  end

  # A url condition's host and path narrow the head only where no condition
  # already proved one, and only in a slot the compiler renders.
  # The prefilter is normalised like the host slot.
  defp prefilter_host(:any, prefilter, slots) when is_binary(prefilter) and prefilter != "" do
    case HostPattern.normalize(prefilter) do
      host when is_binary(host) -> if :host in slots, do: {:prefilter, host}, else: :any
      nil -> :any
    end
  end

  defp prefilter_host(host, _prefilter, _slots), do: host

  defp prefilter_path(:any, {op, prefilter}, slots) do
    if :path in slots, do: {:"prefilter_#{op}", prefilter}, else: :any
  end

  defp prefilter_path(path, _prefilter, _slots), do: path

  defp url_promotion("equals", normalized), do: {:nurl_equals, normalized}
  defp url_promotion("starts_with", normalized), do: {:nurl_starts_with, normalized}

  defp url_promotion("equals_without_query", normalized),
    do: {:nurl_nq_equals, URL.strip_query_params(normalized)}

  defp url_prefilters(pattern, operator) do
    case URI.parse(pattern) do
      %URI{host: host, path: path} when is_binary(host) and host != "" ->
        has_path? = is_binary(path) and path != ""

        %{
          host: if(operator != "starts_with" or has_path?, do: host),
          path: url_path_prefilter(operator, path, has_path?)
        }

      _ ->
        %{}
    end
  end

  defp url_path_prefilter(_operator, _path, false), do: nil

  # An empty request path normalises to "/" during url evaluation; the root
  # path is not baked.
  defp url_path_prefilter(_operator, "/", _has_path), do: nil

  # The path slot is the leading-slash-trimmed request path. URL equality
  # implies raw path equality, which implies trimmed equality; a raw prefix
  # implies a trimmed prefix.
  defp url_path_prefilter("starts_with", path, _has_path),
    do: {:starts_with, String.trim_leading(path, "/")}

  defp url_path_prefilter(_equals, path, _has_path),
    do: {:equals, String.trim_leading(path, "/")}
end
