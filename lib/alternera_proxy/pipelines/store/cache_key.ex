defmodule AlterneraProxy.Pipelines.Store.CacheKey do
  @moduledoc """
  A cache container's key (spec 062, contracts/cache-node.md): a template
  of its own grammar, because a key that reads something absent must not
  quietly become a key shared by every exchange (Q1). A placeholder that
  does not resolve makes the whole key unresolved, and the container
  bypasses (`key_unresolved`).

    * `${method}`, `${path}` (without the query), `${query}` (the query
      string, `""` when there is none), `${host}` (without the port),
      `${port}` (the port the request is addressed to, the scheme's
      default when it names none), `${scheme}` (`http` or `https`) and
      `${client_ip}`: the request as the walk stands;
    * `${header.<name>}`: a request header, any case; absent is
      unresolved (a header sent more than once reads its values joined
      with `", "`);
    * `${var.<name>}`, with an optional path after it: a variable;
      a variable no step set is unresolved;
    * `${steps.<id>.<output>}` and `${input.<name>}`, with an optional
      path: an earlier step's output, an input of the call; absent is
      unresolved;
    * `${path.<name>}`: a value of the pipeline's path template;
    * `${body}` and `${body.<path>}`: the body, which only a container that
      waits for the body has (`reads_body?/1`);
    * `{{NAME}}`: a tenant variable. A secret reference is refused: a key
      is shown in the stores view and recorded.

  `${…}` values go in as text: a string as it is, any other value as JSON.

  **One key, one request shape.** Values come from the client, so a value
  must not be able to pass for the template's own text: with the key
  `${header.a}:${header.b}`, `a: "x:y", b: "z"` and `a: "x", b: "y:z"`
  would otherwise both make `x:y:z` and share an entry. So in each value
  every character the template's literal text holds, and `%`, is
  percent-encoded (`:` as `%3A`), and two placeholders need literal text
  between them (`error/1`). The key then splits back into its parts one
  way only, and a key whose values hold none of those characters (the
  default `GET /rates?`) reads as it is. A tenant variable is part of the
  literal text: it is expanded there only, never in a value, and its
  value is never read as a placeholder.
  """

  require Logger

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.HttpUtils
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.StepOutputs

  # One default for the proxy's caches and a Response cache step's editor.
  @default AlterneraProxy.Plugin.Provisional.ResponseCache.default_key()
  @entry_prefix "$cache/"
  @placeholder ~r/\$\{([^}]*)\}/
  @name "[A-Za-z_][A-Za-z0-9_-]*"
  # The grammar's references, kept with the default key in the SDK so the
  # Key fields suggest exactly what is accepted here.
  @simple AlterneraProxy.Plugin.Provisional.ResponseCache.key_facts()
  @kinds AlterneraProxy.Plugin.Provisional.ResponseCache.key_kinds()
  @dotted Regex.compile!("\\A(#{Enum.join(@kinds, "|")})\\.(.+)\\z", "s")
  @named ~r/\A#{@name}/
  @step_named ~r/\A#{@name}\.#{@name}/
  @simple_refs Map.new(@simple, &{&1, String.to_atom(&1)})

  @typedoc """
  A key template parsed once (`compile/1`), what a prepared cache keeps:
  its parts in order, each placeholder with the reference it reads, and,
  when its text holds no tenant variable, the characters a value is
  escaped for and whether its placeholders are apart (`resolve/3`).
  """
  @type t :: %__MODULE__{
          template: String.t(),
          parts: [{:text, String.t()} | {:placeholder, String.t(), term()}],
          tenant_vars?: boolean(),
          reserved: {[String.t()], MapSet.t(String.t())} | nil,
          separated?: boolean() | nil
        }
  defstruct [:template, :parts, :reserved, :separated?, tenant_vars?: false]

  @doc """
  The key a container uses when it sets none: the request with its origin
  (scheme, host and port), since one pipeline may match many origins (the
  forward proxy, a wildcard host or site) and what its steps did for one
  is not what they would do for another: `localhost:9999` and
  `localhost:10007`, or `http` and `https` of one host, are different
  servers. `GET https example.com 443 /rates?`.
  """
  @spec default() :: String.t()
  def default, do: @default

  @doc """
  The key a container's entry is stored under. A container's own entries
  (`{:private, …}`) are its alone, and the key is used as it is. In a
  named store the key follows `$cache/<container id>/`: containers with
  the same id share the entries, as copies of one cache in two pipelines
  do, while another container, or a Store step or a script writing the
  same text, never reads or overwrites them (`reserved?/1` keeps those
  writers out of the prefix). A container id holds no `/`, so no two ids
  make the same prefix.
  """
  @spec entry_key(AlterneraProxy.Pipelines.Store.store_ref(), term(), String.t()) ::
          String.t()
  def entry_key({:named, _name}, container_id, key),
    do: @entry_prefix <> to_string(container_id) <> "/" <> key

  def entry_key(_own, _container_id, key), do: key

  @doc """
  Whether `key` is in the space cache entries take in a named store
  (`entry_key/3`): a Store step or a script may read or delete such a
  key, never write it.
  """
  @spec reserved?(term()) :: boolean()
  def reserved?(key) when is_binary(key), do: String.starts_with?(key, @entry_prefix)
  def reserved?(_key), do: false

  @doc """
  Why `template` is not a key, or nil: not text, empty, a placeholder
  outside the grammar, two placeholders with nothing between them, or a
  secret reference.
  """
  @spec error(term()) :: String.t() | nil
  def error(template) when is_binary(template) do
    cond do
      String.trim(template) == "" ->
        "the key is empty"

      bad = Enum.find(placeholders(template), &(not known?(&1))) ->
        "the key's ${#{bad}} is not one of method, path, query, host, port, scheme, client_ip, " <>
          "header.<name>, var.<name>, steps.<id>.<output>, input.<name>, path.<name>, body"

      String.contains?(template, "{{secret.") ->
        "the key may not hold a secret reference: keys are shown and recorded"

      adjacent?(template) ->
        "the key's parts need text between them (`${a}:${b}`, not `${a}${b}`): " <>
          "without it two requests can make the same key"

      true ->
        nil
    end
  end

  def error(_template), do: "the key must be text"

  @doc "Whether `template` reads the body."
  @spec reads_body?(String.t() | nil) :: boolean()
  def reads_body?(template) when is_binary(template),
    do: Enum.any?(placeholders(template), &(&1 == "body" or String.starts_with?(&1, "body.")))

  def reads_body?(_template), do: false

  @doc "The variable names `template` reads (`${var.<name>}`)."
  @spec vars(String.t() | nil) :: [String.t()]
  def vars(template) when is_binary(template) do
    for "var." <> rest <- placeholders(template),
        [name] <- [Regex.run(@named, rest)],
        uniq: true,
        do: name
  end

  def vars(_template), do: []

  @doc """
  `template` parsed once, for `resolve/3` to make keys from without
  parsing it again: a prepared cache keeps it (`Runner.Prepare`). The
  template is not checked (`error/1` is); a placeholder outside the
  grammar never resolves, and neither does a key that is not text (one
  that skipped the save check), so its cache bypasses rather than its
  pipeline failing to prepare.
  """
  @spec compile(String.t() | term()) :: t()
  def compile(template) when not is_binary(template) do
    Logger.error("Cache key is not text, so it never resolves: #{inspect(template)}")
    invalid = [{:placeholder, "", :invalid}]
    %__MODULE__{template: template, parts: invalid, reserved: reserved([]), separated?: true}
  end

  def compile(template) when is_binary(template) do
    parts =
      @placeholder
      |> Regex.split(template, include_captures: true)
      |> Enum.map(fn part ->
        case Regex.run(@placeholder, part) do
          [^part, inner] -> {:placeholder, inner, reference(inner)}
          _text -> {:text, part}
        end
      end)

    if Enum.any?(parts, fn
         {:text, text} -> TenantVars.references?(text)
         _placeholder -> false
       end) do
      # The text is known only once the tenant's variables are.
      %__MODULE__{template: template, parts: parts, tenant_vars?: true}
    else
      %__MODULE__{
        template: template,
        parts: parts,
        reserved: reserved(parts),
        separated?: separated?(parts)
      }
    end
  end

  @doc """
  The key `template` (a template, or one `compile/1` parsed) makes on
  `data`: `%{request, vars, steps, input, path_params, body, tenant_vars}`
  (a body handle or text; nil when the body is not there). `overrides`
  give placeholders a value of their own (`"path" => "/a"`), what a Store
  step's invalidate passes. `{:ok, key}` or `:unresolved`.
  """
  @spec resolve(t() | String.t(), map(), %{String.t() => String.t()}) ::
          {:ok, String.t()} | :unresolved
  def resolve(template, data, overrides \\ %{})

  def resolve(%__MODULE__{} = template, data, overrides) do
    with {:ok, parts, {chars, set}} <- literal_parts(template, data) do
      reserved = {:binary.compile_pattern(chars), set}

      parts
      |> Enum.reduce_while([], &resolve_part(&1, &2, data, overrides, reserved))
      |> case do
        :unresolved -> :unresolved
        parts -> {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary()}
      end
    end
  end

  def resolve(template, data, overrides) when is_binary(template),
    do: resolve(compile(template), data, overrides)

  @doc "Whether `template`'s text reads a tenant variable (`{{NAME}}`)."
  @spec tenant_vars?(t()) :: boolean()
  def tenant_vars?(%__MODULE__{tenant_vars?: tenant_vars?}), do: tenant_vars?

  # The parts with tenant variables expanded, and the characters a value
  # may not hold as they are. A template without tenant variables has both
  # from `compile/1`.
  defp literal_parts(%__MODULE__{tenant_vars?: false} = template, _data) do
    if template.separated?,
      do: {:ok, template.parts, template.reserved},
      else: :unresolved
  end

  defp literal_parts(%__MODULE__{parts: parts}, data) do
    parts
    |> Enum.reduce_while({:ok, []}, fn
      {:text, text}, {:ok, acc} ->
        case resolve_tenant_vars(text, data) do
          {:ok, text} -> {:cont, {:ok, [{:text, text} | acc]}}
          :unresolved -> {:halt, :unresolved}
        end

      placeholder, {:ok, acc} ->
        {:cont, {:ok, [placeholder | acc]}}
    end)
    |> case do
      {:ok, parts} ->
        parts = Enum.reverse(parts)
        if separated?(parts), do: {:ok, parts, reserved(parts)}, else: :unresolved

      :unresolved ->
        :unresolved
    end
  end

  # `error/1` refuses two placeholders with nothing between them; a tenant
  # variable that expands to nothing can still leave them so. Such a key
  # does not resolve: two requests could otherwise make the same one.
  defp separated?(parts) do
    not (parts
         |> Enum.reject(&match?({:text, ""}, &1))
         |> Enum.chunk_every(2, 1, :discard)
         |> Enum.any?(&match?([{:placeholder, _, _}, {:placeholder, _, _}], &1)))
  end

  # The characters a value may not hold as they are: the literal text's,
  # and `%`, the escape itself. Kept twice: as a list, compiled into a byte
  # pattern once per key (`resolve/3`) for the one search most values need
  # (`escape/2`), and as a set for the values that hold one. Not the
  # compiled pattern itself: a prepared pipeline is written into a compiled
  # module's source as a literal, and a pattern is a reference.
  defp reserved(parts) do
    chars =
      Enum.uniq(["%" | for({:text, text} <- parts, char <- String.codepoints(text), do: char)])

    {chars, MapSet.new(chars)}
  end

  # One piece of the split template: text as it is, a placeholder by its
  # override or its value, escaped; one that does not resolve stops the
  # key.
  defp resolve_part({:text, text}, acc, _data, _overrides, _reserved), do: {:cont, [text | acc]}

  defp resolve_part({:placeholder, inner, reference}, acc, data, overrides, reserved) do
    case placeholder_value(inner, reference, data, overrides) do
      {:ok, value} -> {:cont, [escape(value, reserved) | acc]}
      :error -> {:halt, :unresolved}
    end
  end

  # Most values hold none of the reserved characters and go in as they are.
  # UTF-8 never holds one character's bytes inside another's, so a byte
  # match finds exactly the characters.
  defp escape(value, {pattern, chars}) do
    if :binary.match(value, pattern) == :nomatch,
      do: value,
      else: escape_chars(value, chars)
  end

  defp escape_chars(value, reserved) do
    value
    |> String.codepoints()
    |> Enum.map(fn char ->
      if MapSet.member?(reserved, char),
        do: for(<<byte <- char>>, into: "", do: "%" <> Base.encode16(<<byte>>)),
        else: char
    end)
    |> IO.iodata_to_binary()
  end

  # Two placeholders with no text between them.
  defp adjacent?(template) do
    # Text and placeholders alternate, text first (possibly empty).
    @placeholder
    |> Regex.split(template, include_captures: true)
    |> Enum.drop(1)
    |> Enum.chunk_every(3, 2, :discard)
    |> Enum.any?(fn [first, between, second] ->
      between == "" and Regex.match?(@placeholder, first) and Regex.match?(@placeholder, second)
    end)
  end

  defp placeholder_value(inner, reference, data, overrides) do
    case Map.fetch(overrides, inner) do
      {:ok, value} -> {:ok, value}
      :error -> value(reference, data)
    end
  end

  defp resolve_tenant_vars(template, data) do
    if TenantVars.references?(template) do
      {:ok,
       TenantVars.resolve!(template, Map.get(data, :tenant_vars), [allow_secret?: false], & &1)}
    else
      {:ok, template}
    end
  rescue
    _error -> :unresolved
  end

  defp placeholders(template),
    do: @placeholder |> Regex.scan(template) |> Enum.map(fn [_whole, inner] -> inner end)

  defp known?(inner) when inner in @simple, do: true

  defp known?(inner) do
    case Regex.run(@dotted, inner) do
      [_, "steps", rest] -> Regex.match?(@step_named, rest)
      [_, kind, rest] when kind in ~w(header var input path) -> Regex.match?(@named, rest)
      [_, "body", _rest] -> true
      _other -> false
    end
  end

  # What a placeholder reads, parsed once (`compile/1`): a bare fact as
  # an atom, a dotted one as a tuple; `:invalid` never resolves.
  defp reference(inner) do
    case Map.fetch(@simple_refs, inner) do
      {:ok, fact} ->
        fact

      :error ->
        case Regex.run(@dotted, inner) do
          [_, kind, rest] -> dotted_reference(kind, rest)
          _other -> :invalid
        end
    end
  end

  defp dotted_reference("header", name), do: {:header, String.downcase(name)}
  defp dotted_reference("path", name), do: {:path_param, name}
  defp dotted_reference("body", path), do: {:body, JsonPath.segments(path)}

  defp dotted_reference("steps", rest) do
    case String.split(rest, ".", parts: 3) do
      [id, output | path] -> {:steps, id, output, JsonPath.segments(Enum.join(path))}
      _other -> :invalid
    end
  end

  defp dotted_reference("var", rest), do: named_reference(:var, rest)
  defp dotted_reference("input", rest), do: named_reference(:input, rest)
  defp dotted_reference(_kind, _rest), do: :invalid

  defp named_reference(kind, rest) do
    {name, path} = split(rest)
    {kind, name, JsonPath.segments(path)}
  end

  defp value(:method, data), do: {:ok, HttpUtils.request_fact(:method, request(data))}
  defp value(:path, data), do: {:ok, HttpUtils.request_fact(:path, request(data))}
  defp value(:client_ip, data), do: {:ok, HttpUtils.request_fact(:client_ip, request(data))}
  defp value(:query, data), do: {:ok, query(request(data))}
  defp value(:host, data), do: {:ok, to_string(Map.get(request(data), :host) || "")}
  defp value(:scheme, data), do: {:ok, scheme(request(data))}
  defp value(:port, data), do: {:ok, port(request(data))}

  defp value(:body, data) do
    case body(data) do
      nil -> :error
      text -> {:ok, text}
    end
  end

  defp value({:header, lower}, data), do: header(request(data), lower)
  defp value({:var, name, path}, data), do: named(Map.get(data, :vars) || %{}, name, path)
  defp value({:input, name, path}, data), do: input(Map.get(data, :input), name, path)

  defp value({:steps, id, output, path}, data),
    do: step(Map.get(data, :steps) || %{}, id, output, path)

  defp value({:path_param, name}, data),
    do: present(Map.get(Map.get(data, :path_params) || %{}, name))

  defp value({:body, path}, data), do: body_at(data, path)
  defp value(:invalid, _data), do: :error

  defp request(data), do: Map.get(data, :request) || %{}

  defp scheme(request) do
    case Map.get(request, :scheme) do
      nil -> (url_part(request, :scheme) || "http") |> String.downcase()
      scheme -> scheme |> to_string() |> String.downcase()
    end
  end

  # A request names no port only when it is the scheme's default (the
  # codecs fill it in, a preview's URL may leave it out): `http://h` and
  # `http://h:80` are one origin and make one key.
  defp port(request) do
    case Map.get(request, :port) || url_part(request, :port) do
      port when is_integer(port) -> Integer.to_string(port)
      port when is_binary(port) and port != "" -> port
      _none -> if scheme(request) == "https", do: "443", else: "80"
    end
  end

  defp url_part(request, part) do
    case Map.get(request, :url) do
      url when is_binary(url) -> Map.get(URI.parse(url), part)
      _none -> nil
    end
  end

  defp query(request) do
    case Map.get(request, :query_string) do
      query when is_binary(query) ->
        query

      _none ->
        case Map.get(request, :url) do
          url when is_binary(url) -> URI.parse(url).query || ""
          _none -> ""
        end
    end
  end

  # `lower` is lower case already (`compile/1`); the request's names are
  # compared as they are spelled.
  defp header(request, lower) do
    values =
      for {key, value} <- Map.get(request, :headers) || [],
          HeaderUtils.lower?(to_string(key), lower),
          value <- List.wrap(value),
          do: value

    case values do
      [] -> :error
      values -> {:ok, Enum.map_join(values, ", ", &to_string/1)}
    end
  end

  defp named(map, name, path) do
    with {:ok, value} <- Map.fetch(map, name),
         {:ok, value} <- JsonPath.dig(value, path) do
      text(value)
    else
      _missing -> :error
    end
  end

  defp input(inputs, name, path) do
    case CallInputs.fetch(inputs, name, path) do
      {:ok, value} -> text(value)
      _missing -> :error
    end
  end

  defp step(scope, id, output, path) do
    case StepOutputs.fetch(scope, {id, output}, path) do
      {:ok, value} -> text(value)
      :error -> :error
    end
  end

  defp body(data) do
    case Map.get(data, :body) do
      nil -> nil
      text when is_binary(text) -> text
      handle -> Body.read(handle)
    end
  end

  defp body_at(data, path) do
    case body(data) do
      nil ->
        :error

      text ->
        case JsonPath.dig(text, path) do
          {:ok, value} -> text(value)
          :error -> :error
        end
    end
  end

  defp split(rest) do
    case String.split(rest, ".", parts: 2) do
      [name, path] -> {name, path}
      [name] -> {name, ""}
    end
  end

  defp present(nil), do: :error
  defp present(value), do: text(value)

  defp text(nil), do: :error
  defp text(value) when is_binary(value), do: {:ok, value}
  # A value JSON cannot hold (a tuple, a struct without an encoder) does
  # not resolve, so the container bypasses rather than fails.
  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> :error
    end
  end
end
