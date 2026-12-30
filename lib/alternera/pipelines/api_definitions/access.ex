defmodule Alternera.Pipelines.ApiDefinitions.Access do
  @moduledoc """
  Who may call an API's operations: what each operation asks for, who
  holds it, and the check a request to an API that checks access
  (`ApiDefinition.access_check`) passes before any pipeline runs
  (`ApiDefinitions.AccessTable`, `Pipelines.Engine`).

  **What an operation asks for** is its OpenAPI `security`, the
  operation's or else the document's (`Operations.list/1`): a list of
  requirement objects, any one of which is enough, each naming the
  scopes it needs under its schemes, all of them. A requirement that
  names a scheme with no scopes (`{bearerAuth: []}`) asks for a signed-in
  client and nothing more. An empty requirement (`{}`) or an empty
  `security` asks for nothing; so does an operation with no `security`
  anywhere.

  **Who holds a scope** is the API's `scope_holders`, scope =>
  `%{"groups" => [names], "clients" => [ids]}`: a client holds the scope
  when it is listed or one of its groups is. A client signed in with a
  token holds the token's scopes as well (`auth_info.scopes`).

  **The check** (`decide/2`): a request to one of the API's hosts whose
  path is under its base path (its case ignored) must be one of the
  document's operations (a HEAD the GET at its path; an OPTIONS any
  operation at its path, for a browser's preflight, which carries no
  credentials). An operation that asks for nothing passes; one that asks
  for something needs a signed-in client (401 `unauthenticated` without
  one) holding every scope of one requirement (403 `forbidden`
  otherwise). A path that is no operation is 403 `forbidden`, and so,
  at any of an API's hosts, is a path an upstream could read as another:
  a `.` or `..` segment (`..;x` too), an empty one, or one that decodes
  to a slash or backslash. The host is read as the reverse door reads it:
  its case and a trailing dot ignored. Several APIs at one host: the one
  with the longest base path the request is under decides.

  Only a request granted by a scope it holds (`{:granted, entry}`) is
  decided for the pipelines too, whose own access blocks then step
  aside; one that passes an open operation, a preflight or a
  requirement any signed-in client meets (`:pass`) still meets them.

  **The grid** (`grid/2`, `put_requirements/3`) shows and writes the
  common shape, one scope per requirement ("any one of these"), under one
  scheme: the document's only security scheme, else `alternera`, an
  OAuth 2 client-credentials scheme added for the purpose, whose scopes
  list is kept to the ones the document's operations name. A requirement
  of another shape (two scopes that must all be held, two schemes) is
  shown as written and left as it is.
  """

  alias Alternera.Matching.Heads
  alias Alternera.Matching.PathTemplate
  alias Alternera.Pipelines.ApiDefinitions.BasePath
  alias Alternera.Pipelines.ApiDefinitions.Drift
  alias Alternera.Pipelines.ApiDefinitions.Operations
  alias Alternera.Pipelines.ApiDefinitions.SourceText
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.YamlSource
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.RegexCache

  @scheme "alternera"
  @max_scopes 64
  @max_holders 100
  # RFC 6749 scope-token, as a client's token_scopes takes it.
  @scope ~r/^[\x21\x23-\x5B\x5D-\x7E]{1,128}$/
  # A percent sign that starts no escape (`unsafe_path?/1`).
  @bad_escape ~r/%(?![0-9A-Fa-f]{2})/
  # A client's group name (`Client.groups`).
  @group ~r/^[a-z0-9][a-z0-9._-]{0,63}$/

  @typedoc """
  What an operation asks for: any one of these scope lists (`[]` a
  signed-in client), or nothing.
  """
  @type requirements :: :open | [[String.t()]]

  @typedoc "An operation as the check reads it."
  @type operation :: %{method: String.t(), path: String.t(), requires: requirements()}

  @typedoc "An API as the check reads it (`entry/2`)."
  @type entry :: %{
          id: String.t(),
          name: String.t(),
          hosts: [String.t()],
          base_path: String.t() | nil,
          operations: [operation()],
          holders: map()
        }

  # ---- What an operation asks for ----------------------------------------------

  @doc """
  What `security` (an operation's, as `Operations.list/1` gives it) asks
  for: `:open`, or the scope lists any one of which is enough.
  """
  @spec requirements([map()] | nil) :: requirements()
  def requirements(security) when is_list(security) do
    case for(%{} = requirement <- security, do: requirement) do
      [] ->
        :open

      requirements ->
        if Enum.any?(requirements, &(map_size(&1) == 0)),
          do: :open,
          else: requirements |> Enum.map(&scope_list/1) |> Enum.uniq()
    end
  end

  def requirements(_security), do: :open

  defp scope_list(requirement) do
    requirement
    |> Map.values()
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  An API as the check reads it: `definition` (an `ApiDefinition`, or a
  revision of one, with atom keys: `id`, `name`, `base_path`, `document`,
  `scope_holders`) at `hosts`.
  """
  @spec entry(map(), [String.t()]) :: entry()
  def entry(definition, hosts) do
    # Paths as `decide/2` reads a request's: an escaped unreserved
    # character is that character.
    %{
      id: to_string(definition.id),
      name: definition.name,
      hosts: hosts,
      base_path: definition.base_path && H1Grammar.normalize_target(definition.base_path),
      operations:
        definition.document
        |> Operations.list()
        |> Enum.map(
          &%{
            method: &1.method,
            path: H1Grammar.normalize_target(&1.path),
            requires: requirements(&1.security)
          }
        ),
      holders: Map.get(definition, :scope_holders) || %{}
    }
  end

  # ---- Who holds a scope -------------------------------------------------------

  @doc """
  The scopes the client of `auth_info` holds at the API whose holders are
  `holders`: the ones it or one of its groups is listed under, and its
  token's. Empty for a request no client signed in.
  """
  @spec held(map(), map() | nil) :: MapSet.t(String.t())
  def held(holders, auth_info) do
    if signed_in?(auth_info) do
      client_id = Map.get(auth_info, :client_id)
      groups = Map.get(auth_info, :groups) || []

      granted =
        for {scope, %{} = who} <- holders || %{},
            (is_binary(client_id) and client_id in List.wrap(who["clients"])) or
              Enum.any?(groups, &(&1 in List.wrap(who["groups"]))),
            do: scope

      MapSet.new(granted ++ List.wrap(Map.get(auth_info, :scopes)))
    else
      MapSet.new()
    end
  end

  @doc "Whether a client signed in to make the request of `auth_info`."
  @spec signed_in?(map() | nil) :: boolean()
  def signed_in?(%{client_id: id}) when is_binary(id), do: true
  def signed_in?(%{method: :jwt, subject: subject}) when is_binary(subject), do: true
  def signed_in?(_auth_info), do: false

  @doc """
  The resource change that stores `scope_holders` normalized
  (`normalize_holders/1`), or refuses it in words.
  """
  @spec put_holders(Ash.Changeset.t(), map()) :: Ash.Changeset.t()
  def put_holders(changeset, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :scope_holders) do
      case normalize_holders(Ash.Changeset.get_attribute(changeset, :scope_holders)) do
        {:ok, holders} ->
          Ash.Changeset.force_change_attribute(changeset, :scope_holders, holders)

        {:error, message} ->
          Ash.Changeset.add_error(changeset, field: :scope_holders, message: message)
      end
    else
      changeset
    end
  end

  @doc """
  The holders `holders` in the stored shape, `{:ok, holders}` (a scope
  nobody holds dropped, names trimmed, none twice), or `{:error,
  message}` in words.
  """
  @spec normalize_holders(term()) :: {:ok, map()} | {:error, String.t()}
  def normalize_holders(nil), do: {:ok, %{}}

  def normalize_holders(%{} = holders) do
    normalized =
      for {scope, who} <- holders, into: %{} do
        who = if is_map(who), do: who, else: %{}

        {to_string(scope),
         %{
           "groups" => who |> list("groups", :groups) |> Enum.map(&String.trim/1) |> Enum.uniq(),
           "clients" => who |> list("clients", :clients) |> Enum.uniq()
         }}
      end
      |> Map.reject(fn {_scope, who} -> who["groups"] == [] and who["clients"] == [] end)

    with :ok <- check_scopes(Map.keys(normalized)),
         :ok <- check_groups(normalized),
         :ok <- check_clients(normalized) do
      {:ok, normalized}
    end
  end

  def normalize_holders(_holders),
    do: {:error, "is a map of scope => {\"groups\": [...], \"clients\": [...]}"}

  # Holders arrive with string keys from a form or a document, atom keys
  # from code.
  defp list(who, key, atom_key) do
    case Map.get(who, key) || Map.get(who, atom_key) do
      values when is_list(values) -> Enum.map(values, &to_string/1)
      _other -> []
    end
  end

  defp check_scopes(scopes) do
    bad = Enum.reject(scopes, &RegexCache.match_compiled?(@scope, &1))

    cond do
      length(scopes) > @max_scopes ->
        {:error, "at most #{@max_scopes} scopes"}

      bad != [] ->
        {:error,
         "#{Enum.map_join(bad, ", ", &inspect/1)}: a scope is 1 to 128 printable characters, " <>
           "with no space, quote or backslash"}

      true ->
        :ok
    end
  end

  defp check_groups(holders) do
    bad =
      for {_scope, %{"groups" => groups}} <- holders,
          group <- groups,
          not RegexCache.match_compiled?(@group, group),
          uniq: true,
          do: group

    cond do
      Enum.any?(holders, fn {_s, who} -> length(who["groups"]) > @max_holders end) ->
        {:error, "at most #{@max_holders} groups to a scope"}

      bad != [] ->
        {:error,
         "#{Enum.map_join(bad, ", ", &inspect/1)}: a group name is lower-case letters, digits, " <>
           "'.', '_' and '-', starting with a letter or digit, up to 64 characters"}

      true ->
        :ok
    end
  end

  defp check_clients(holders) do
    bad =
      for {_scope, %{"clients" => clients}} <- holders,
          client <- clients,
          Ecto.UUID.cast(client) == :error,
          uniq: true,
          do: client

    cond do
      Enum.any?(holders, fn {_s, who} -> length(who["clients"]) > @max_holders end) ->
        {:error, "at most #{@max_holders} clients to a scope"}

      bad != [] ->
        {:error, "#{Enum.map_join(bad, ", ", &inspect/1)}: not a client id"}

      true ->
        :ok
    end
  end

  # ---- The check ---------------------------------------------------------------

  @doc """
  What the APIs `entries` say about `request` (`host`, `method`, `path`,
  `auth_info`): `{:granted, entry}` when a scope the client holds lets it
  call the operation, `:pass` when it is to none of them or passes
  without one (an open operation, a preflight, a requirement any
  signed-in client meets), else `{:refuse, error}` with the
  `Runner.Error` it stops with.
  """
  @spec decide([entry()], map()) :: :pass | {:granted, entry()} | {:refuse, Error.t()}
  def decide(entries, request) do
    # Escaped unreserved characters decoded (`%73hop` is `shop`, RFC 3986
    # §6.2.2.2): the reverse door has done it, the forward door forwards
    # what its client wrote, and the decision must be one at both.
    path = request |> Map.get(:path) |> path_only() |> H1Grammar.normalize_target()

    case hosted(entries, request) do
      [] ->
        :pass

      [first | _rest] = hosted ->
        if unsafe_path?(path) do
          {:refuse,
           forbidden(
             first,
             "#{path} has a '.' or '..' segment, an empty one or an encoded slash, " <>
               "which an upstream may read as another path"
           )}
        else
          case {under(hosted, path), under(hosted, without_parameters(path))} do
            {nil, nil} ->
              :pass

            {{entry, below}, {entry, _below}} ->
              check(entry, below, request)

            {_as_written, {entry, _below}} ->
              {:refuse,
               forbidden(
                 entry,
                 "#{path} has path parameters (';') in the base path, without which " <>
                   "it is under #{entry.base_path}"
               )}

            {{entry, below}, nil} ->
              check(entry, below, request)
          end
        end
    end
  end

  # `path` as a server that drops path parameters reads it (Tomcat, Jetty
  # and what runs on them): each segment up to its first `;`,
  # written or escaped (a server may decode first). No segment is only
  # parameters here: `unsafe_path?/1` refused that.
  @semicolons [";", "%3B", "%3b"]

  defp without_parameters(path) do
    if String.contains?(path, @semicolons) do
      path
      |> String.split("/")
      |> Enum.map_join("/", &hd(:binary.split(&1, @semicolons)))
    else
      path
    end
  end

  @doc "The APIs of `entries` at `request`'s host."
  @spec hosted([entry()], map()) :: [entry()]
  def hosted(entries, request) do
    host = request_host(request)
    Enum.filter(entries, &host_of?(&1, host))
  end

  @doc """
  The host of `request` as the check and the reverse door read it: no
  port, lower case, no trailing dot; nil without one.
  """
  @spec request_host(map()) :: String.t() | nil
  def request_host(request), do: request |> Map.get(:host) |> host_only()

  # The one with the longest base path `path` is under, its case ignored,
  # and the path below it.
  defp under(entries, path) do
    entries
    |> Enum.flat_map(fn entry ->
      case strip_folded(entry.base_path, path) do
        {:ok, below} -> [{entry, below}]
        :outside -> []
      end
    end)
    |> Enum.max_by(fn {entry, _path} -> byte_size(entry.base_path || "") end, fn -> nil end)
  end

  # `BasePath.strip/2`, the base path's case ignored: `/SHOP/admin` is
  # under `/shop` for an upstream that reads paths either way, and its
  # operation is then matched as written (`/admin`; `/Admin` is none).
  defp strip_folded(nil, path), do: {:ok, path}

  defp strip_folded(base, path) do
    case BasePath.strip(base, path) do
      {:ok, below} ->
        {:ok, below}

      :outside ->
        size = byte_size(base)

        with <<head::binary-size(^size), rest::binary>> <- path,
             true <- String.downcase(head) == String.downcase(base),
             true <- rest == "" or String.starts_with?(rest, "/") do
          {:ok, if(rest in ["", "/"], do: "/", else: rest)}
        else
          _outside -> :outside
        end
    end
  end

  @doc """
  Whether `path` has a segment an upstream may read as another path: `.`
  or `..` (also percent-encoded, also with path parameters: `..;x`), an
  empty one but the last, one that is only path parameters (`;x`, empty
  for a server that drops them), or one that decodes to a slash or a
  backslash, or does not decode.
  """
  @spec unsafe_path?(String.t()) :: boolean()
  def unsafe_path?(path) do
    segments =
      case String.split(path, "/") do
        ["" | rest] -> rest
        all -> all
      end

    last = length(segments) - 1

    segments
    |> Enum.with_index()
    |> Enum.any?(fn {segment, index} ->
      (segment == "" and index != last) or unsafe_segment?(segment)
    end)
  end

  # A `%` not followed by two hex digits: `URI.decode/1` leaves it as it
  # is, and an upstream may read it another way. A segment's path
  # parameters (`..;x`) are dropped first: Tomcat, Jetty and Spring read
  # `..;` as `..`.
  defp unsafe_segment?(segment) do
    if RegexCache.match_compiled?(@bad_escape, segment) do
      true
    else
      decoded = URI.decode(segment)
      [bare | params] = :binary.split(decoded, ";")

      bare in [".", ".."] or (bare == "" and params != []) or
        String.contains?(decoded, ["/", "\\"])
    end
  end

  defp check(entry, path, request) do
    method = request |> Map.get(:method) |> to_string() |> String.upcase()

    case operation(entry.operations, method, path) do
      nil ->
        {:refuse, forbidden(entry, "#{method} #{path} is not an operation of the API")}

      :preflight ->
        :pass

      %{} = operation ->
        case other_reading(entry.operations, operation, method, path) do
          nil ->
            require_of(entry, operation, request)

          other ->
            {:refuse,
             forbidden(
               entry,
               "#{method} #{path} is #{operation.method} #{operation.path} as written, and " <>
                 "#{other.method} #{other.path} for an upstream that drops path parameters " <>
                 "(';') or ignores case"
             )}
        end
    end
  end

  defp require_of(entry, operation, request) do
    case operation do
      %{requires: :open} ->
        :pass

      %{requires: lists} ->
        auth_info = Map.get(request, :auth_info)
        held = held(entry.holders, auth_info)

        cond do
          not signed_in?(auth_info) ->
            {:refuse, unauthenticated(entry, operation)}

          Enum.any?(lists, &granted?(&1, held)) ->
            {:granted, entry}

          [] in lists ->
            :pass

          true ->
            {:refuse,
             forbidden(
               entry,
               "#{operation.method} #{operation.path} asks for #{needs(lists)}, " <>
                 "which the client does not hold"
             )}
        end
    end
  end

  defp granted?([], _held), do: false
  defp granted?(scopes, held), do: Enum.all?(scopes, &MapSet.member?(held, &1))

  # The operation at `path` for `method`: of the templates that match and
  # have it, the one with the fewest parameters (`/users/me` before
  # `/users/{id}`, but `DELETE /users/{id}` for a `/users/me` with only a
  # GET).
  defp operation(operations, method, path) do
    at_path =
      operations
      |> Enum.filter(&(PathTemplate.match(trim(path), &1.path) != :no_match))
      |> Enum.sort_by(&param_count(&1.path))

    cond do
      found = Enum.find(at_path, &(&1.method == method)) -> found
      method == "HEAD" -> Enum.find(at_path, &(&1.method == "GET"))
      method == "OPTIONS" and at_path != [] -> :preflight
      true -> nil
    end
  end

  # An operation that `path` is for only when it is read without its path
  # parameters and without regard to case, and that asks for something else
  # than `matched`, the one it is for as written; or nil. The check matches
  # as written, so `/users/export;v=1` and `/users/EXPORT` are
  # `/users/{id}`, and so is `/users/exportall` where the document has
  # `/users/exportAll`; a server that reads them as the literal serves that
  # operation, and the request must not get there on what `/users/{id}`
  # asks for. A looser reading that brings in no such operation (an id with
  # a matrix parameter, an id in capitals) changes nothing.
  defp other_reading(operations, matched, method, path) do
    loose = path |> without_parameters() |> String.downcase()

    Enum.find(operations, fn operation ->
      operation.requires != matched.requires and
        not at?(operation, method, path) and
        at?(%{operation | path: String.downcase(operation.path)}, method, loose)
    end)
  end

  defp at?(operation, method, path) do
    (operation.method == method or (method == "HEAD" and operation.method == "GET")) and
      PathTemplate.match(trim(path), operation.path) != :no_match
  end

  defp needs(lists), do: Enum.map_join(lists, " or ", &need/1)

  defp need([]), do: "a signed-in client"
  defp need(scopes), do: Enum.join(scopes, " and ")

  defp forbidden(entry, detail) do
    Error.new("forbidden", "API #{entry.name}: #{detail}", status: 403)
  end

  defp unauthenticated(entry, operation) do
    Error.new(
      "unauthenticated",
      "API #{entry.name}: #{operation.method} #{operation.path} needs a signed-in client " <>
        "and none signed in",
      status: 401
    )
  end

  # `*.suffix` matches a subdomain at any depth, as the reverse door's site
  # lookup does (`SiteCache.match/1` tries every label suffix), so the API
  # check covers every host the site serves under that wildcard.
  defp host_of?(entry, host) when is_binary(host) do
    Enum.any?(entry.hosts, fn
      "*." <> suffix -> String.ends_with?(host, "." <> fold_host(suffix))
      exact -> fold_host(exact) == host
    end)
  end

  defp host_of?(_entry, _host), do: false

  # The host without its port, as the reverse door picks a site by it
  # (`Proxy.SiteCache.Matcher.normalize/1`): lower case, a trailing dot
  # dropped, so `api.shop.example.` is the API's host as it is the site's.
  defp host_only("[" <> _ = host) do
    case :binary.split(host, "]") do
      [address, _port] -> fold_host(address <> "]")
      _bracket_only -> fold_host(host)
    end
  end

  defp host_only(host) when is_binary(host),
    do: host |> String.split(":") |> hd() |> fold_host()

  defp host_only(_host), do: nil

  defp fold_host(host), do: host |> String.downcase() |> String.trim_trailing(".")

  defp path_only(path) when is_binary(path), do: path |> String.split("?") |> hd()
  defp path_only(_path), do: "/"

  defp trim("/"), do: "/"
  defp trim(path), do: String.trim_trailing(path, "/")

  defp param_count(template), do: template |> String.split("{") |> length() |> Kernel.-(1)

  # ---- A pipeline under an API ---------------------------------------------------

  @doc """
  How the APIs that check access (`entries`, `AccessTable.entries/2`)
  cover `pipeline` (its `host_pattern` and path condition): `{:all,
  entry}` when every request it can match is to `entry` (its host is one
  of the API's, its path under the base path), so the API decides them
  all and the pipeline's own access block never applies; `{:some, entry}`
  when some of them are; nil when none is.
  """
  @spec coverage([entry()], map()) :: {:all, entry()} | {:some, entry()} | nil
  def coverage(entries, pipeline) do
    covered =
      for entry <- entries,
          host = host_coverage(entry, Map.get(pipeline, :host_pattern)),
          host != :none,
          path = path_coverage(entry.base_path, pipeline),
          path != :none,
          do: {if(host == :all and path == :all, do: :all, else: :some), entry}

    Enum.find(covered, &match?({:all, _}, &1)) || List.first(covered)
  end

  @doc """
  Whether a request `pipeline` takes can be one of `entry`'s operations:
  false when its path condition is a path (or template) the document
  does not list for its method, or a prefix no operation lies under, so
  the API refuses every request it would take. True with no path
  condition.
  """
  @spec documented?(entry(), map()) :: boolean()
  def documented?(entry, pipeline), do: taken(entry, pipeline) != []

  @doc """
  Whether the API decides who may run `pipeline` for every request it
  takes: each operation it can take asks for a scope, in every one of its
  requirements, so a request that passes was granted (`decide/2`'s
  `{:granted, entry}`) and the pipeline's own access block steps aside.
  False when one is open or lets any signed-in client in, as the block
  then still applies to it, and when it takes none.
  """
  @spec decides?(entry(), map()) :: boolean()
  def decides?(entry, pipeline) do
    case taken(entry, pipeline) do
      [] -> false
      operations -> Enum.all?(operations, &scoped?/1)
    end
  end

  defp scoped?(%{requires: lists}) when is_list(lists), do: [] not in lists
  defp scoped?(_operation), do: false

  # The operations of `entry` a request `pipeline` takes can be.
  defp taken(entry, pipeline) do
    heads = Heads.heads(Map.get(pipeline, :conditions), nil, slots: [:path, :method])

    case heads.path do
      {:equals, path} -> path_taken(entry, "/" <> path, method_of(heads))
      {:starts_with, prefix} -> prefix_taken(entry, "/" <> prefix)
      _any -> entry.operations
    end
  end

  defp method_of(%{method: {:exact, method}}) when is_binary(method), do: String.upcase(method)
  defp method_of(_heads), do: nil

  defp path_taken(entry, path, method) do
    case BasePath.strip(entry.base_path, path) do
      {:ok, below} ->
        Enum.filter(entry.operations, fn operation ->
          method_fits?(operation.method, method) and
            PathTemplate.match(trim(below), operation.path) != :no_match
        end)

      :outside ->
        []
    end
  end

  defp method_fits?(_operation, nil), do: true
  defp method_fits?("GET", "HEAD"), do: true
  defp method_fits?(operation, method), do: operation == method

  # Some operation lies under the prefix, or the prefix under one's
  # literal start (`/users/` for `/users/{id}`); a prefix above the base
  # path (`/`, `/shop`) takes them all.
  defp prefix_taken(entry, prefix) do
    case BasePath.strip(entry.base_path, prefix) do
      {:ok, below} ->
        Enum.filter(entry.operations, fn operation ->
          String.starts_with?(operation.path, below) or template_under?(operation.path, below)
        end)

      :outside ->
        entry.operations
    end
  end

  defp template_under?(template, below) do
    String.contains?(template, "{") and
      case PathTemplate.literal_prefix(template) do
        nil -> true
        literal -> String.starts_with?(below, "/" <> literal)
      end
  end

  defp host_coverage(entry, pattern) when is_binary(pattern) and pattern != "" do
    literal = String.downcase(pattern)

    cond do
      not String.contains?(literal, ["*", "?", "[", "{"]) and host_of?(entry, literal) -> :all
      Drift.under?(%{host_pattern: pattern}, entry.hosts) -> :some
      true -> :none
    end
  end

  defp host_coverage(_entry, _pattern), do: :some

  defp path_coverage(nil, _pipeline), do: :all

  defp path_coverage("/" <> base = base_path, pipeline) do
    full? =
      case Heads.heads(Map.get(pipeline, :conditions), nil, slots: [:path]).path do
        {:equals, path} -> path == base or String.starts_with?(path, base <> "/")
        {:starts_with, prefix} -> String.starts_with?(prefix, base <> "/")
        _any -> false
      end

    cond do
      full? -> :all
      BasePath.under?(pipeline, base_path) -> :some
      true -> :none
    end
  end

  # ---- The grid ----------------------------------------------------------------

  @doc """
  The grid of `document` and `holders`: the scopes (the document's and the
  holders', sorted) and one row per operation, `%{key, method, path,
  summary, open?, ticked, written}`: `ticked` the scopes of its
  one-scope requirements, `written` its requirements of another shape as
  text (shown, kept, not editable here).
  """
  @spec grid(map(), map()) :: %{scopes: [String.t()], rows: [map()]}
  def grid(document, holders) do
    operations = Operations.list(document)

    rows =
      Enum.map(operations, fn operation ->
        lists =
          case requirements(operation.security) do
            :open -> []
            lists -> lists
          end

        {single, other} = Enum.split_with(lists, &match?([_], &1))

        %{
          key: operation.key,
          method: operation.method,
          path: operation.path,
          summary: operation.summary,
          open?: lists == [],
          ticked: single |> Enum.map(&hd/1) |> Enum.sort(),
          written: Enum.map(other, &need/1)
        }
      end)

    scopes =
      (Enum.flat_map(operations, fn operation ->
         case requirements(operation.security) do
           :open -> []
           lists -> List.flatten(lists)
         end
       end) ++ Map.keys(holders || %{}))
      |> Enum.uniq()
      |> Enum.sort()

    %{scopes: scopes, rows: rows}
  end

  @doc """
  `document` with the operations of `ticks` (operation key `"GET /users"`
  => the scopes ticked on its row) asking for any one of them: each
  operation's one-scope requirements become one per ticked scope, a
  scope it already had kept under its scheme and a new one under the
  grid's; requirements of another shape (no scope, several) are kept as
  written. An operation left with nothing gets `security: []` (open)
  when the document asks for something at its top, else none. The
  scheme is added when the document has no single one, and an OAuth 2
  scheme's scopes are kept to the ones the operations name. Operations
  `ticks` does not name are left as they are.
  """
  @spec put_requirements(map(), %{String.t() => [String.t()]}, keyword()) :: map()
  def put_requirements(document, ticks, opts \\ []) do
    {document, scheme} = scheme(document, ticks, opts)
    top = document["security"]

    paths =
      for {path, item} <- document["paths"] || %{}, into: %{} do
        {path, put_item(item, path, ticks, scheme, top)}
      end

    document
    |> Map.put("paths", paths)
    |> list_scheme_scopes(scheme)
  end

  defp put_item(%{} = item, path, ticks, scheme, top) do
    for {method, operation} <- item, into: %{} do
      key = String.upcase(method) <> " " <> path

      if method in Operations.methods() and is_map(operation) and Map.has_key?(ticks, key) do
        {method, put_operation(operation, Map.fetch!(ticks, key), scheme, top)}
      else
        {method, operation}
      end
    end
  end

  defp put_item(item, _path, _ticks, _scheme, _top), do: item

  # `top` is the document's own `security`: an operation without one asks
  # for what it says, which the grid showed, so its requirements of
  # another shape are kept from there when the operation gets its own.
  defp put_operation(operation, scopes, scheme, top) do
    top_asks? = requirements(top) != :open
    inherited = if Map.has_key?(operation, "security"), do: operation["security"], else: top
    written = for %{} = requirement <- List.wrap(inherited), do: requirement

    # A requirement that names a scheme and no scope, or several scopes,
    # is not the grid's: kept. An empty one (`{}`, open) gives way to the
    # ticks.
    other =
      Enum.filter(written, fn requirement ->
        map_size(requirement) > 0 and length(scopes_of(requirement)) != 1
      end)

    single =
      Enum.map(Enum.uniq(scopes), fn scope ->
        Enum.find(written, &(scopes_of(&1) == [scope])) || %{scheme => [scope]}
      end)

    security = single ++ other

    # Nothing asked for: an empty list says "open" whatever the document
    # asks for at its top; with nothing at the top, no key says it too.
    if security == [] and not top_asks? and not Map.has_key?(operation, "security"),
      do: operation,
      else: Map.put(operation, "security", security)
  end

  defp scopes_of(requirement),
    do: requirement |> Map.values() |> Enum.flat_map(&List.wrap/1) |> Enum.filter(&is_binary/1)

  @doc """
  The YAML `text` of `document` with `ticks` written in
  (`put_requirements/3`): `{text, document}`. Each operation whose
  `security` changed is written in place (`SourceText.put_operation_fields/4`,
  every other line and comment kept); a change under `components` (the
  scheme added, its scopes listed) is not a single operation's, and the
  text is then written from the document.
  """
  @spec put_requirements_source(String.t() | nil, map(), map(), keyword()) :: {String.t(), map()}
  def put_requirements_source(text, document, ticks, opts \\ []) do
    expected = put_requirements(document, ticks, opts)
    text = text || YamlSource.write(document)

    {written, _document} =
      for {path, item} <- expected["paths"] || %{},
          is_map(item),
          {method, operation} <- item,
          method in Operations.methods() and is_map(operation),
          before = get_in(document, ["paths", path, method]) || %{},
          Map.get(before, "security") != Map.get(operation, "security"),
          reduce: {text, document} do
        {text, current} ->
          fields = %{"security" => operation["security"]}

          {SourceText.put_operation_fields(text, current, {path, method}, fields),
           update_in(current, ["paths", path, method], &Map.merge(&1, fields))}
      end

    case YamlSource.read(written) do
      {:ok, ^expected, _text} -> {written, expected}
      _other -> {YamlSource.write(expected), expected}
    end
  end

  # The document's only scheme, or the grid's own, added when a tick
  # needs it.
  defp scheme(document, ticks, opts) do
    schemes = get_in(document, ["components", "securitySchemes"]) || %{}

    case Map.keys(schemes) do
      [only] ->
        {document, only}

      _none_or_several ->
        if Enum.any?(ticks, fn {_key, scopes} -> scopes != [] end) and
             not Map.has_key?(schemes, @scheme) do
          scheme = %{
            "type" => "oauth2",
            "description" =>
              "Clients of this API sign in to the proxy; each operation " <>
                "lists the scopes that let a client call it.",
            "flows" => %{
              "clientCredentials" => %{
                "tokenUrl" => Keyword.get(opts, :token_url, "/oauth/token"),
                "scopes" => %{}
              }
            }
          }

          components = Map.get(document, "components") || %{}
          schemes = Map.put(schemes, @scheme, scheme)

          {Map.put(document, "components", Map.put(components, "securitySchemes", schemes)),
           @scheme}
        else
          {document, @scheme}
        end
    end
  end

  # An OAuth 2 scheme lists the scopes its flows grant: kept to the ones
  # the operations name, a description it had kept.
  defp list_scheme_scopes(document, scheme) do
    case get_in(document, ["components", "securitySchemes", scheme]) do
      %{"type" => "oauth2", "flows" => %{} = flows} = definition ->
        named =
          document
          |> Operations.list()
          |> Enum.flat_map(fn operation ->
            for %{} = requirement <- List.wrap(operation.security),
                scope <- List.wrap(requirement[scheme]),
                is_binary(scope),
                do: scope
          end)
          |> Enum.uniq()

        flows =
          Map.new(flows, fn
            {name, %{} = flow} ->
              old = if is_map(flow["scopes"]), do: flow["scopes"], else: %{}
              {name, Map.put(flow, "scopes", Map.new(named, &{&1, Map.get(old, &1, "")}))}

            other ->
              other
          end)

        put_in(
          document,
          ["components", "securitySchemes", scheme],
          Map.put(definition, "flows", flows)
        )

      _other ->
        document
    end
  end
end
