defmodule AlterneraProxy.Matching.PathTemplate do
  @moduledoc """
  A path condition's `template` (spec 056 S3): literal segments and named
  parameters, `/orders/{id}/lines/{line}`.

    * A parameter is a whole segment, `{name}`, its name a letter or `_`
      followed by up to 63 letters, digits or `_`. It matches exactly one
      non-empty segment; there are no catch-all segments.
    * Literal segments compare case-sensitively, as the request holds them.
    * One trailing slash, on the template or the path, is ignored.
    * A parameter's value is its segment percent-decoded (`URI.decode/1`:
      `%2F` is `/`, `+` stays `+`). A segment with a malformed escape, one
      that decodes to a control character (`%0D%0A`, `%00`; anything below
      0x20, and 0x7F), or one that does not decode to UTF-8 (`%FF`) does
      not match: a value a step writes into a header or a URL never
      carries a line break, and a variable or a recorded execution can
      always hold it as JSON text.

  `match/2`, which runs per request, parses a template once and caches the
  result in `:pipelines_cache` beside `AlterneraProxy.RegexCache`'s entries.
  `parse/1`, `names/1` and `literal_prefix/1` do not cache: validation, the
  editor and the compiler call them with templates that may never be saved,
  and a cache keyed by every string typed would only grow. A stored
  template that does not parse (one saved before validation existed)
  matches nothing and is logged at warning level once, when its failed
  parse is cached. The matcher stays boolean (`Matching.Conditions`); the
  values come from the same parse when a pipeline is applied
  (`Pipelines.Runner.cascade_step/2`).
  """

  require Logger

  @table :pipelines_cache
  @param_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  @typedoc "A parsed template: its segments in order."
  @type t :: [{:literal, String.t()} | {:param, String.t()}]

  @doc """
  Parses `template`: `{:ok, segments}`, or `{:error, message}` saying what
  is wrong, for a write to refuse (`Pipelines.Condition`).
  """
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(template) when is_binary(template), do: do_parse(template)
  def parse(_template), do: {:error, "the template must be text"}

  @doc "The parameter names of `template`, in order; `[]` for one that does not parse."
  @spec names(term()) :: [String.t()]
  def names(template) do
    case parse(template) do
      {:ok, segments} -> for {:param, name} <- segments, do: name
      {:error, _message} -> []
    end
  end

  @doc """
  The literal path before the first parameter, without its leading `/`
  and with a trailing `/` when a parameter follows (`/a/b/{id}` gives
  `"a/b/"`), or nil for a template that starts with a parameter or does
  not parse. A compiled head bakes it as a prefix
  (`Matching.Heads`).
  """
  @spec literal_prefix(term()) :: String.t() | nil
  def literal_prefix(template) do
    case parse(template) do
      {:ok, segments} ->
        {literals, rest} = Enum.split_while(segments, &match?({:literal, _}, &1))
        text = Enum.map_join(literals, "/", fn {:literal, literal} -> literal end)

        cond do
          literals == [] -> nil
          rest == [] -> text
          true -> text <> "/"
        end

      {:error, _message} ->
        nil
    end
  end

  @doc """
  Matches `path` against `template`: `{:ok, params}` (names to decoded
  values) or `:no_match`. A template that does not parse matches nothing.
  """
  @spec match(term(), term()) :: {:ok, %{String.t() => String.t()}} | :no_match
  def match(path, template) when is_binary(path) do
    case cached_parse(template) do
      {:ok, segments} -> match_segments(segments, split(path), %{})
      {:error, _message} -> :no_match
    end
  end

  def match(_path, _template), do: :no_match

  # -- parsing ------------------------------------------------------------------

  defp do_parse("/" <> _ = template) do
    template
    |> split()
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn segment, {:ok, acc, seen} ->
      case parse_segment(segment) do
        {:ok, {:param, name}} ->
          if MapSet.member?(seen, name),
            do: {:halt, {:error, "the template names {#{name}} twice"}},
            else: {:cont, {:ok, [{:param, name} | acc], MapSet.put(seen, name)}}

        {:ok, literal} ->
          {:cont, {:ok, [literal | acc], seen}}

        {:error, _message} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, segments, _seen} -> {:ok, Enum.reverse(segments)}
      {:error, _message} = error -> error
    end
  end

  defp do_parse(_template), do: {:error, "the template must start with /"}

  defp parse_segment(""), do: {:error, "the template has an empty segment (//)"}
  defp parse_segment("{}"), do: {:error, "a parameter in the template needs a name ({})"}

  defp parse_segment("{" <> rest = segment) do
    with true <- String.ends_with?(rest, "}"),
         name = String.trim_trailing(rest, "}"),
         false <- String.contains?(name, ["{", "}"]) do
      if Regex.match?(@param_name, name) do
        {:ok, {:param, name}}
      else
        {:error,
         "#{segment} in the template is not a parameter name " <>
           "(a letter or _, then up to 63 letters, digits or _)"}
      end
    else
      _ -> {:error, whole_segment(segment)}
    end
  end

  defp parse_segment(segment) do
    if String.contains?(segment, ["{", "}"]),
      do: {:error, whole_segment(segment)},
      else: {:ok, {:literal, segment}}
  end

  defp whole_segment(segment),
    do: "a parameter in the template must be a whole segment, {name} (got #{segment})"

  # -- matching -----------------------------------------------------------------

  defp match_segments([], [], params), do: {:ok, params}

  defp match_segments([{:literal, literal} | rest], [literal | segments], params),
    do: match_segments(rest, segments, params)

  defp match_segments([{:param, _name} | _rest], ["" | _segments], _params), do: :no_match

  defp match_segments([{:param, name} | rest], [segment | segments], params) do
    case decode(segment) do
      {:ok, value} -> match_segments(rest, segments, Map.put(params, name, value))
      :error -> :no_match
    end
  end

  defp match_segments(_template, _segments, _params), do: :no_match

  @control_bytes Enum.map(Enum.to_list(0..31) ++ [127], &<<&1>>)

  defp decode(segment) do
    value = URI.decode(segment)

    if String.valid?(value) and :binary.match(value, @control_bytes) == :nomatch,
      do: {:ok, value},
      else: :error
  rescue
    ArgumentError -> :error
  end

  # The segments after one leading `/`, one trailing `/` ignored: "/" and
  # "" are no segments, "/a/" is ["a"], "/a//b" is ["a", "", "b"].
  defp split(path) do
    path =
      case path do
        "/" <> rest -> rest
        path -> path
      end

    path =
      if String.ends_with?(path, "/"),
        do: binary_part(path, 0, byte_size(path) - 1),
        else: path

    case path do
      "" -> []
      path -> String.split(path, "/")
    end
  end

  # -- cache --------------------------------------------------------------------

  # The parse `match/2` uses. A failure is cached too, so it is logged once
  # per template while the entry lives, not on every request.
  defp cached_parse(template) when is_binary(template) do
    key = {:path_template, template}

    case lookup(key) do
      {:ok, parsed} ->
        parsed

      :miss ->
        parsed = do_parse(template)

        with {:error, message} <- parsed do
          Logger.warning(
            "[PathTemplate] Path template #{inspect(template)} does not parse, so its " <>
              "condition matches nothing: #{message}"
          )
        end

        store(key, parsed)
        parsed
    end
  end

  defp cached_parse(_template), do: {:error, "the template must be text"}

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, parsed}] -> {:ok, parsed}
      [] -> :miss
    end
  rescue
    # The table is created at application start; a pure test may run before.
    ArgumentError -> :miss
  end

  defp store(key, parsed) do
    :ets.insert(@table, {key, parsed})
  rescue
    ArgumentError -> :ok
  end
end
