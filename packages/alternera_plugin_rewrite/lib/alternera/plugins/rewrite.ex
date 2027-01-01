defmodule Alternera.Plugins.Rewrite do
  @moduledoc """
  Changes the head of the request before it is forwarded, or of the
  response before it is returned. Settings (`settings_schema/0`, cast by
  the SDK, `Alternera.Plugin.Settings`):

      %{"direction" => "request", "rewrites" => [%{"type" => "headers", "set" => %{"X-Env" => "staging"}}]}

  On the request a step takes the types `protocol`, `rewrite_host`,
  `rewrite_url`, `headers`, `path`, `rewrite` and `query`. On the response
  it takes `headers` only: a response has no host, path or query of its own.
  A body action belongs in a Transform step (`Plugins.Transform`).

  `call/3` turns each rewrite, in order, into writes (`Plugin.Location`):
  a header added or set is a value, a removed one `:remove`, a modified one
  `{:put_if_present, value}`; a path, host, scheme or whole URL is a write
  to that part of `url`, which the `writes_url: true` trait allows. Each
  write goes into the step's inputs (`Inputs.with_write/3`), so each
  rewrite sees what the ones before it wrote, and the step returns them:
  the runner adopts them as the exchange, records the writes as the step's
  `written`, and makes the `Host` header follow a host write.

  The schema also checks the two things a rewrite writes into a
  message head as they stand: a rewritten path, which may carry neither a
  space nor a control character (a `pattern`), and, in `settings_opts/1`,
  header names, which must be field names (RFC 9110 §5.1 tokens). Either
  would change where a line of the head ends or what it means to the
  upstream that reads it. A `rewrite_url` target must be an absolute
  `http` or `https` URL with a host, for the same reason (a `pattern`). A
  `protocol` rewrite's `target_protocol` and a `path` rewrite's `action`
  must be values this plugin applies (`protocols/0`, `path_actions/0`):
  any other would do nothing. A step stored before a check existed is
  loaded leniently (the SDK's `load/1`): a rewrite the schema or
  `settings_opts/1` refuses (a request-only type on the response, a header
  name) is skipped, logged and recorded on the step's outcome, and the
  others apply at their stored places; a step with no usable rewrite is
  unavailable. `H1PoolForwarder` applies the header and path checks when it
  rebuilds a request.
  """

  use Alternera.Plugin,
    id: "rewrite",
    directional: true,
    writes_url: true,
    name: "Rewrite",
    description:
      "Changes the head of the request before it is forwarded, or of the response before it is returned: headers, and on the request path, query, host and protocol.",
    settings: :cast,
    inline: true

  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings

  @request_types ~w(protocol rewrite_host rewrite_url headers path rewrite query)
  @response_types ~w(headers)
  @protocols ~w(http https)
  @path_actions ~w(prefix strip_prefix rewrite)
  @upstream %{in: :upstream, name: "url"}
  # The headers that frame the body: the proxy sets them (`Plugin.Location`).
  @framing_headers ["content-length", "transfer-encoding"]
  # A path a rewrite writes: no space or control character.
  @path_pattern "^[^\\x00-\\x20\\x7F]*$"
  # An absolute http or https URL with a host, without spaces or control
  # characters.
  @url_pattern "^(?i)https?://[^\\x00-\\x20\\x7F/?#]+([/?#][^\\x00-\\x20\\x7F]*)?$"

  @doc "The rewrite types a step takes on `direction`."
  @spec types(String.t()) :: [String.t()]
  def types("request"), do: @request_types
  def types("response"), do: @response_types

  @doc "The schemes a `protocol` rewrite switches to (`target_protocol`)."
  @spec protocols() :: [String.t()]
  def protocols, do: @protocols

  @doc "The actions of a `path` rewrite."
  @spec path_actions() :: [String.t()]
  def path_actions, do: @path_actions

  # The prepared settings keep the rewrites the cast kept, and `indexed`,
  # each with its place in the stored list (`Settings.rows/2`): the place
  # its templates have in the step's signature (`["rewrites", index,
  # "set", name]`). A lenient load that left every stored rewrite out
  # leaves the step nothing to do: it is unavailable, as before.
  @impl true
  def settings_opts(%Settings{} = cast) do
    indexed = Settings.rows(cast, ["rewrites"])

    stored? = match?(%{"rewrites" => [_ | _]}, cast.raw)

    case Enum.flat_map(indexed, fn {rewrite, index} -> problems(rewrite, index) end) do
      [] when indexed == [] and stored? ->
        {:error, ["no rewrite is usable"]}

      [] ->
        opts = %{
          direction: cast.side,
          answer?: cast.direction == :answer,
          rewrites: Enum.map(indexed, &elem(&1, 0))
        }

        {:ok, prepared(opts, indexed)}

      errors ->
        {:error, errors}
    end
  end

  # What a step reads and writes beside the templates its schema derives:
  # the headers, query parameters and URL parts its rewrites name.
  @impl Alternera.Plugin
  def signature(settings, derived) do
    direction = Atom.to_string(derived.direction || :request)

    {reads, writes} =
      settings
      |> Map.get("rewrites")
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(&places(&1, direction))
      |> Enum.split_with(&match?({:read, _location}, &1))

    %{
      derived
      | reads: derived.reads ++ entries(reads),
        writes: derived.writes ++ entries(writes)
    }
  end

  defp entries(places) do
    places
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.map(&%{location: &1, at: []})
  end

  defp places(%{"type" => "headers"} = rewrite, direction) do
    kind = if direction == "response", do: :response_headers, else: :request_headers

    for key <- ~w(add set modify remove),
        name <- names(Map.get(rewrite, key)),
        not framing?(name),
        do: {:write, Location.header(kind, name)}
  end

  defp places(_rewrite, "response"), do: []

  defp places(%{"type" => "query"} = rewrite, _direction) do
    for key <- ~w(add modify remove),
        name <- names(Map.get(rewrite, key)),
        do: {:write, %{in: :query, name: name}}
  end

  defp places(%{"type" => type}, _direction) when type in ["path", "rewrite"],
    do: [{:read, url("path")}, {:write, url("path")}]

  defp places(%{"type" => "rewrite_host"}, _direction),
    do: [
      {:read, url("scheme")},
      {:write, url("host")},
      {:write, url("port")},
      {:write, url("scheme")}
    ]

  defp places(%{"type" => "rewrite_url"}, _direction), do: [{:write, url(nil)}]

  defp places(%{"type" => "protocol"}, _direction),
    do: [
      {:read, url("port")},
      {:read, @upstream},
      {:read, url(nil)},
      {:write, url("scheme")},
      {:write, url("port")}
    ]

  defp places(_rewrite, _direction), do: []

  defp names(%{} = values), do: Enum.map(Map.keys(values), &to_string/1)
  defp names(names) when is_list(names), do: Enum.filter(names, &is_binary/1)
  defp names(_none), do: []

  defp url(part), do: %{in: :url, name: part}

  # Each rewrite in order, each seeing what the ones before it wrote: every
  # write goes into the step's scratch (`Inputs.with_write/3`) before the
  # next rewrite reads or resolves, as the rewrites were applied to the
  # message one by one before the port, and the scratch is the step's
  # result, which the runner adopts.
  @impl true
  def call(inputs, %{indexed: indexed} = opts, _context) do
    direction = Atom.to_string(opts.direction)

    result =
      Enum.reduce_while(indexed, {:ok, inputs}, fn {rewrite, index}, {:ok, inputs} ->
        with {:ok, writes} <- writes(rewrite, index, inputs, direction, opts),
             {:ok, inputs} <- scratch(inputs, writes) do
          {:cont, {:ok, inputs}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, inputs} -> {:ok, inputs, Map.get(opts, :summary, %{})}
      {:error, reason} -> {:error, "write_refused", reason}
    end
  end

  # The body is sent with the framing the proxy sets, so a header rewrite
  # leaves `Content-Length` and `Transfer-Encoding` alone (`rewrite_writes/4`
  # writes neither) and names them in the step's summary, where they show
  # as skipped; the door once kept the upstream's in silence.
  # Once, when the step is prepared: the rewrites with their places, and
  # the summary every run gives (the framing headers it leaves out).
  defp prepared(opts, indexed) do
    Map.merge(opts, %{
      indexed: indexed,
      summary: framing_skipped(indexed),
      header_places: header_places(indexed, opts.direction)
    })
  end

  # Each header rewrite's places, by its index: `{key, name, location}` in
  # the order the writes are made (add, set, remove, modify), the framing
  # headers left out. Built here, when the step is prepared, so each
  # header location carries its lower-case name (`Location.header/2`) and
  # no run lower-cases a name again.
  defp header_places(indexed, direction) do
    kind = if direction == :response, do: :response_headers, else: :request_headers

    for {%{"type" => "headers"} = rewrite, index} <- indexed, into: %{} do
      places =
        for key <- ~w(add set remove modify),
            name <- header_names(rewrite, key),
            location = Location.header(kind, name),
            not framing_location?(location),
            do: {key, name, location}

      {index, places}
    end
  end

  defp header_names(rewrite, "remove"), do: rewrite |> Map.get("remove") |> names()

  defp header_names(rewrite, key) do
    case Map.get(rewrite, key) do
      %{} = values -> values |> Map.keys() |> Enum.map(&to_string/1)
      _none -> []
    end
  end

  defp framing_location?(%{lower: lower}), do: lower in @framing_headers

  # A prepared step's header rewrite uses the places built for it; a step
  # prepared before `header_places` existed builds them on the run.
  defp writes(%{"type" => "headers"} = rewrite, index, inputs, direction, opts) do
    places =
      case opts do
        %{header_places: %{^index => places}} ->
          places

        _unprepared ->
          Map.get(header_places([{rewrite, index}], String.to_existing_atom(direction)), index)
      end

    value = &Inputs.resolve(inputs, ["rewrites", index, &1, &2])

    {:ok,
     Enum.map(places, fn
       {"remove", _name, location} -> {location, :remove}
       {"modify", name, location} -> {location, {:put_if_present, value.("modify", name)}}
       {key, name, location} -> {location, value.(key, name)}
     end)}
  end

  defp writes(rewrite, index, inputs, direction, _opts),
    do: rewrite_writes(rewrite, index, inputs, direction)

  defp framing_skipped(indexed) do
    skipped =
      for {%{"type" => "headers"} = rewrite, _index} <- indexed,
          key <- ~w(add set modify remove),
          name <- names(Map.get(rewrite, key)),
          framing?(name),
          uniq: true,
          do: %{action: name, reason: "frames the body and is set by the proxy"}

    if skipped == [], do: %{}, else: %{skipped: skipped}
  end

  # The length rules out nearly every other name without a downcase, and a
  # name already in lower case is matched as it is.
  defp framing?(name) when byte_size(name) in [14, 17],
    do: name in @framing_headers or String.downcase(name) in @framing_headers

  defp framing?(_name), do: false

  defp scratch(inputs, writes) do
    Enum.reduce_while(writes, {:ok, inputs}, fn {location, value}, {:ok, inputs} ->
      case Inputs.with_write(inputs, location, value) do
        {:ok, inputs} -> {:cont, {:ok, inputs}}
        {:error, reason} -> {:halt, {:error, "the #{Location.describe(location)}: #{reason}"}}
      end
    end)
  end

  # The writes of one rewrite, `{location, value | op}` (`Location.write/3`);
  # a header rewrite's are `writes/5`'s.
  defp rewrite_writes(%{"type" => "query"} = rewrite, index, inputs, _direction) do
    value = &Inputs.resolve(inputs, ["rewrites", index, &1, &2])

    {:ok,
     named(rewrite, "add", &{%{in: :query, name: &1}, value.("add", &1)}) ++
       removed(rewrite, &{%{in: :query, name: &1}, :remove}) ++
       named(rewrite, "modify", &{%{in: :query, name: &1}, value.("modify", &1)})}
  end

  defp rewrite_writes(%{"type" => "path", "action" => action} = rewrite, _index, inputs, _dir) do
    current = read_text(inputs, url("path")) || "/"
    value = Map.get(rewrite, "value") || ""

    new_path =
      case action do
        "prefix" -> value <> current
        "strip_prefix" -> String.replace_prefix(current, value, "")
        "rewrite" -> if(value == "", do: "/", else: value)
      end

    path_write(origin_form(new_path))
  end

  defp rewrite_writes(%{"type" => "rewrite"} = rewrite, _index, _inputs, _direction) do
    case Map.get(rewrite, "new_path") do
      path when is_binary(path) and path != "" -> path_write(origin_form(path))
      _none -> {:ok, []}
    end
  end

  # Another host: the port the target names, or the scheme's default; the
  # scheme kept unless the target is an internal name on a TLS port
  # (`host_scheme/3`). The `Host` header follows (`Pipelines.Runner`).
  defp rewrite_writes(%{"type" => "rewrite_host"} = rewrite, _index, inputs, _direction) do
    case Map.get(rewrite, "target_host") do
      target when is_binary(target) and target != "" ->
        {name, port} = split_host(target)
        current = read_text(inputs, url("scheme")) || "http"
        port_write = if port, do: [], else: [{url("port"), :remove}]
        scheme = host_scheme(name, port, current)
        scheme_write = if scheme == current, do: [], else: [{url("scheme"), scheme}]
        {:ok, [{url("host"), target}] ++ port_write ++ scheme_write}

      _none ->
        {:ok, []}
    end
  end

  defp rewrite_writes(%{"type" => "rewrite_url", "target_url" => target}, _index, _inputs, _dir)
       when is_binary(target),
       do: {:ok, [{url(nil), target}]}

  # Another scheme: a port that was the old scheme's default becomes the new
  # one's (80 and 443). Not on a reverse site, where the request's port is
  # the one the client came in on, not where the request goes: there the
  # scheme alone changes, and the door dials the site's upstream host and
  # port with it.
  defp rewrite_writes(%{"type" => "protocol", "target_protocol" => protocol}, _i, inputs, _dir)
       when protocol in @protocols do
    port_write =
      case {protocol, reverse_site?(inputs) || Inputs.read(inputs, url("port"))} do
        {_protocol, true} -> []
        {"https", {:ok, 80}} -> [{url("port"), 443}]
        {"http", {:ok, 443}} -> [{url("port"), 80}]
        _other -> []
      end

    {:ok, [{url("scheme"), protocol}] ++ port_write}
  end

  defp rewrite_writes(_rewrite, _index, _inputs, _direction), do: {:ok, []}

  defp named(rewrite, key, write) do
    case Map.get(rewrite, key) do
      %{} = values ->
        values
        |> Map.keys()
        |> Enum.map(&to_string/1)
        |> Enum.map(write)

      _none ->
        []
    end
  end

  # A query parameter's: the framing headers (`framing?/1`) are no concern
  # of a query, so a parameter named `content-length` is written as any.
  defp removed(rewrite, write),
    do: rewrite |> Map.get("remove") |> names() |> Enum.map(write)

  # A reverse site's door sets the request's upstream; elsewhere
  # `upstream.url` reads the request's own URL (`Plugin.Location`), so a
  # different one means the request is on a reverse site.
  defp reverse_site?(inputs) do
    case read_text(inputs, @upstream) do
      nil -> false
      upstream -> upstream != read_text(inputs, url(nil))
    end
  end

  defp read_text(inputs, location) do
    case Inputs.read(inputs, location) do
      {:ok, value} when is_binary(value) -> value
      _other -> nil
    end
  end

  # A path with a dot segment is refused: an upstream that resolves it
  # would serve what lies past the prefix a rewrite put in front (prefix
  # `/customers/acme` and `/../globex/x`), so the step fails
  # `write_refused` rather than send it. Segments are read as the
  # reverse door reads a client's path (`H1Grammar.ambiguous_path?/1`): set
  # off by `/` or an encoded one (`..%2F`, which a server that decodes
  # before it resolves reads as `../`), before any `;parameters` (`..;`,
  # which Tomcat and its kin resolve), and compared decoded, so `%2e%2e`
  # counts.
  defp path_write(path) do
    if dot_segment?(path),
      do: {:error, "the path #{inspect(path)} holds a dot segment (`.` or `..`)"},
      else: {:ok, [{url("path"), path}]}
  end

  defp dot_segment?(path) do
    path
    |> :binary.split("?")
    |> hd()
    |> :binary.split(["/", "%2F", "%2f"], [:global])
    |> Enum.any?(fn segment ->
      segment |> :binary.split(";") |> hd() |> decoded_segment() |> then(&(&1 in [".", ".."]))
    end)
  end

  defp decoded_segment(segment) do
    URI.decode(segment)
  rescue
    ArgumentError -> segment
  end

  # A path is sent in origin form: a rewrite that leaves it without its
  # leading `/` (a prefix without one, a strip that took it) gets one.
  defp origin_form("/" <> _rest = path), do: path
  defp origin_form(path), do: "/" <> path

  defp split_host(target) do
    case Regex.run(~r/^(\[[^\]]*\]|[^:\[\]]+)(?::(\d+))?$/, target) do
      [_whole, name, port] -> {name, String.to_integer(port)}
      [_whole, name] -> {name, nil}
      nil -> {target, nil}
    end
  end

  # The upstream scheme after a host rewrite. An unambiguous TLS port (443
  # or an `x443` port like 8443) on an internal name means https; otherwise
  # the request's scheme stays, never guessed: forcing http on an internal
  # host's other ports broke TLS listeners like a local gateway's 8112.
  defp host_scheme(name, port, current) do
    if internal_host?(name) and https_port?(port), do: "https", else: current
  end

  defp internal_host?(name),
    do: name == "localhost" or String.ends_with?(name, [".internal", ".local"])

  defp https_port?(443), do: true
  defp https_port?(port) when is_integer(port) and port > 8000, do: rem(port, 1000) == 443
  defp https_port?(_port), do: false

  @impl true
  def editor, do: {:builtin, :transform}

  @doc ~s{"Rewrite (<direction>): N rewrite(s)", or "Rewrite (<direction>): none".}
  @impl true
  def describe(settings) when is_map(settings) do
    direction =
      case Map.get(settings, "direction") do
        direction when direction in ["request", "response", "answer"] -> direction
        _other -> "no direction"
      end

    count =
      case Map.get(settings, "rewrites") do
        [_one] -> "1 rewrite"
        [_ | _] = list -> "#{length(list)} rewrites"
        _none -> "none"
      end

    "Rewrite (#{direction}): #{count}"
  end

  def describe(_settings), do: "Rewrite: none"

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        required: true,
        allows: [:request, :response, :answer],
        description:
          "The message the step changes, and so the one phase it runs in; an Implementation's (answer) changes the request, and its writes may reach the response its flow makes."
      },
      %{
        key: "rewrites",
        configurable: false,
        type: :list,
        required: false,
        default: [],
        item_label: "rewrite",
        description:
          "The rewrites, applied in order. Each names its type; a response step takes headers only.",
        item: %{tag: "type", variants: Enum.map(@request_types, &variant/1)}
      }
    ]
  end

  # One variant per type `types("request")` lists; a type taken on the
  # request only says so. A type without a clause here fails the schema
  # test rather than going undocumented.
  defp variant(type) do
    # An Implementation's own step (answer) changes the request too.
    only =
      if type in @response_types,
        do: %{},
        else: %{only: %{"direction" => ["request", "answer"]}}

    {description, fields} = type_schema(type)
    Map.merge(%{value: type, description: description, fields: fields}, only)
  end

  defp type_schema("protocol") do
    {"Switches the request to another scheme; the port follows when it is the old scheme's default.",
     [
       %{
         key: "target_protocol",
         type: :enum,
         required: true,
         values: @protocols,
         description: "The scheme to send the request with."
       }
     ]}
  end

  defp type_schema("rewrite_host") do
    {"Sends the request to another host; the Host header follows.",
     [
       %{
         key: "target_host",
         type: :string,
         required: false,
         description: "`host` or `host:port`."
       }
     ]}
  end

  defp type_schema("rewrite_url") do
    {"Sends the request to another URL: scheme, host, port, path and query all come from it.",
     [
       %{
         key: "target_url",
         type: :string,
         required: true,
         pattern: @url_pattern,
         description: "An absolute `http` or `https` URL with a host, without spaces."
       }
     ]}
  end

  defp type_schema("headers") do
    {"Adds, sets, changes or removes headers. Names are matched without regard to case and keep the case they are written in.",
     [
       header_map("add", "Headers to add, name to value."),
       header_map("set", "Headers to set, name to value, replacing any of the same name."),
       header_map(
         "modify",
         "Headers to change, name to value; a header the message does not carry is not added."
       ),
       %{
         key: "remove",
         type: :list,
         required: false,
         item: :string,
         description: "Names of headers to remove."
       }
     ]}
  end

  defp type_schema("path") do
    {"Changes the path by an action.",
     [
       %{
         key: "action",
         type: :enum,
         required: true,
         values: @path_actions,
         description:
           "`prefix` puts `value` in front of the path, `strip_prefix` removes it from the front, `rewrite` replaces the path with it."
       },
       %{
         key: "value",
         type: :string,
         required: false,
         pattern: @path_pattern,
         description: "The prefix or the new path, without spaces or control characters."
       }
     ]}
  end

  defp type_schema("rewrite") do
    {"Replaces the path.",
     [
       %{
         key: "new_path",
         type: :string,
         required: false,
         pattern: @path_pattern,
         description:
           "The new path, without spaces or control characters; a leading `/` is added when missing."
       }
     ]}
  end

  defp type_schema("query") do
    {"Adds, changes or removes query parameters.",
     [
       %{
         key: "add",
         type: :map,
         required: false,
         role: :template,
         secrecy: :upstream,
         template_label: "query",
         description:
           "Parameters to add, name to value. A value may hold tenant variables, `{{NAME}}` and `{{secret.NAME}}`."
       },
       %{
         key: "modify",
         type: :map,
         required: false,
         role: :template,
         secrecy: :upstream,
         template_label: "query",
         description:
           "Parameters to set, name to value. A value may hold tenant variables, `{{NAME}}` and `{{secret.NAME}}`."
       },
       %{
         key: "remove",
         type: :list,
         required: false,
         item: :string,
         description: "Names of parameters to remove."
       }
     ]}
  end

  defp header_map(key, description) do
    %{
      key: key,
      type: :map,
      required: false,
      role: :template,
      secrecy: :upstream,
      template_label: "header",
      description:
        description <>
          " Names must be valid header names; a value may use `${client_ip}`, `${request_id}`, `${timestamp}`, `${method}`, `${path}`, `${allowed_methods}` (on the request only), `${var.<name>}` (or a value inside it, `${var.<name>.<path>}`) and tenant variables, `{{NAME}}` and, on the request, `{{secret.NAME}}`."
    }
  end

  # What the schema cannot say of one rewrite (the cast checked its type,
  # fields, enums, path and URL, and a request-only type by its variant's
  # `only`): header names, map keys no schema field describes.
  defp problems(%{"type" => "headers"} = rewrite, index),
    do: header_name_problems(rewrite, ["rewrites", index])

  defp problems(_rewrite, _index), do: []

  defp header_name_problems(rewrite, at) do
    named =
      for key <- ["add", "set", "modify"],
          %{} = headers <- [Map.get(rewrite, key)],
          name <- Map.keys(headers),
          do: {key, name}

    removed = for name <- List.wrap(Map.get(rewrite, "remove")), do: {"remove", name}

    case Enum.find(named ++ removed, fn {_key, name} -> not Location.header_name?(name) end) do
      nil ->
        []

      {key, name} ->
        [SettingError.new(at ++ [key], "#{key}: #{inspect(name)} is not a valid header name")]
    end
  end

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
