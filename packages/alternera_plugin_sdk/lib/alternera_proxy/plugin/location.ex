defmodule AlterneraProxy.Plugin.Location do
  @moduledoc """
  The places of an exchange a pipeline step reads from (its source) and
  writes to (its target), shared by every plugin that has one, so each
  addresses, validates, describes, reads and writes them the same way.

  A location is stored as an object with an `in` key and, where the kind
  needs one, a `name` or a `path`:

      {"in": "request_headers", "name": "X-User-Id"}
      {"in": "query", "name": "page"}
      {"in": "request_body"}                      (the whole body)
      {"in": "response_body", "path": "$.user.id"}
      {"in": "vars", "name": "order_id"}
      {"in": "vars", "name": "order", "path": "items.0.sku"}
      {"in": "path", "name": "id"}

  `parse/1` turns that into a `t:t/0`, plain data the compiler can embed.

  ## Kinds

    * `query` — a query parameter of the request, by name, or, without a
      name, all of them;
    * `request_headers` / `response_headers` — a header, by name, matched
      without regard to case, or, without a name, all of them. A header
      that is there keeps its spelling, a new one the spelling it was
      written in; the runner indexes each head by lower-case name
      (`with_header_names/1`), so a header is found without a downcase of
      any key, and keeps that index up to date itself;
    * `request_body` / `response_body` — the whole body, or the value at a
      JSON path in it (`Plugin.JsonPath`);
    * `vars` — a variable of the exchange, by name, with an optional
      `path`, the value at that JSON path inside it: read with
      `JsonPath.dig/2` (a plain map is walked by key, text is read as JSON
      first), written with `JsonPath.put/3` into the variable, which an
      unset variable starts as an empty object and JSON text is decoded
      for, and stored back whole (`write/3`);
    * `response_status` — the response's status, an integer: read in the
      response phases, written by a head step in After or among the Implementation's own steps
      (100..599);
    * `error` — the error a catch or On error handles, read only, by
      `name`: `type`, `message`, `step_id`, `status` or `attempt`.
      Outside a catch or On error there is none: it reads as missing;
    * `steps` — an earlier step's output (`Plugin.StepOutputs`), read
      only: the step's `id`, its `output` (`body`, `status`, `headers`,
      `outputs`, …), and an optional `key` (a header, matched in any case,
      or a named output) or `path` (a JSON path inside the value). A step
      that did not run, or did not keep the output, reads as missing.

          {"in": "steps", "id": "item", "output": "body", "path": "PartNo"}
          {"in": "steps", "id": "langs", "output": "headers", "key": "etag"}
    * `path` — a parameter of the pipeline's path template, read only, by
      `name`: the segment it matched, percent-decoded
      (`Pipelines.PathParams`, the request's `:path_params`). A name the
      template does not declare is refused at save; a pipeline without a
      template has none, and reads it as missing.

    * `input` — an input the Call step that runs this pipeline passed
      (`Pipelines.CallInputs`), read only, by `name`, with an optional
      `path` inside it, read as a variable is. An input not passed, and
      every input outside a call, reads as missing. In a wrapper, an
      inner parameter (spec 059 Q10) reads what the pipelines inside it
      wrote, or its default (`Pipelines.Declarations.inner_input/2`).

          {"in": "input", "name": "item_number"}

    * `url` — the request's URL as it stands at the step, an earlier
      rewrite included: without a `name` the whole URL, with
      one a part of it, `scheme`, `host` (the name alone, never with a
      port), `port` (an integer), `path` or
      `query` (the query string, without its `?`; missing when empty).
      Written only by a request step whose plugin declares
      `writes_url: true` (`write/3` says what each part takes);

          {"in": "url", "name": "host"}

    * `method` — the request's method, read only;
    * `upstream` — where the request will be sent, read only, by `name`
      `url`: on a reverse site its upstream (scheme, host and port), on the
      forward door the same as `url`. It is never missing while there is a
      request.

          {"in": "upstream", "name": "url"}

    * `outer` — an inner parameter of the pipelines around this one (an
      Outer pipeline parameter, spec 063 D6), write only, by `name`: held
      in the variables under `outer_key/0`, all of them together counted
      as one variable. `wrapper`, its name in spec 059, is refused.

          {"in": "outer", "name": "health"}

  ## Directions

  A request step reads and writes the request's locations and the
  variables. A response step reads every location (the request as it was
  forwarded) and writes the response's locations and the variables: the
  request has already gone upstream (`allowed/3`). An `answer` step, one on
  an Implementation of own steps (`Pipelines.Flow`), reads and
  writes everything: the request, and the response its flow is making
  (`Pipelines.Runner`'s `building`), which is the answer.

  `direction/1` parses the direction a plugin is prepared with; `phase_side/1`
  says which side's phases it runs in, and `own_body/1` the body that is
  its own (an `answer` step's own body is the response it makes).

  ## Values

  A header, a query parameter and a whole body read as a string. A body
  path reads the JSON value there, and a variable whatever was stored in
  it, or with a path the value there. A header or query parameter sent more than once reads as its values
  joined with `", "`. All the query parameters, or all of a head's
  headers, read as one JSON object of name to value (header names in
  lower case), keys sorted; they are read only, never written at once. Written where a string is needed (a header, a query
  parameter, a whole body), a value that is not a string is written as JSON
  text; a body path or a variable takes the value as it is. Header names
  keep their case: a header that is there keeps its spelling, a new one
  gets the one typed. `Content-Length` and `Transfer-Encoding` are not
  written: the forwarder frames the body it sends.

  ## The exchange view

  `read/2` and `write/3` work on a `t:view/0`: the request head, the
  response head (nil in the request phase), the bodies the forwarder holds
  (nil for one it does not), and the variables. A request head carries
  `:headers` (a map of names to a string or a list of strings),
  `:query_string` and `:url`; a response head is a
  `AlterneraProxy.Proxy.Response` (header values are lists) or a map. A
  write keeps the shape it finds.
  """

  require Logger

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.Provisional.HeapPeak
  alias AlterneraProxy.Plugin.Provisional.StepHeap
  alias AlterneraProxy.Plugin.StepOutputs
  alias AlterneraProxy.Plugin.ValueType

  @tchars ~c"!#$%&'*+-.^_`|~"

  @kinds [
    :query,
    :request_headers,
    :request_body,
    :response_headers,
    :response_body,
    :vars,
    :response_status,
    :error,
    :steps,
    :path,
    :input,
    :outer,
    :context,
    :url,
    :method,
    :upstream
  ]
  @kind_names Enum.map(@kinds, &Atom.to_string/1)
  @bodies [:request_body, :response_body]
  # The kinds no step writes. The URL is written by a request step whose
  # plugin declares `writes_url: true`; the method stays read only (a
  # changed method would desync the client's response framing).
  @read_only [:error, :steps, :path, :input, :method, :upstream]
  @url_parts ~w(scheme host port path query)
  @schemes ~w(http https)

  @framing_headers ["content-length", "transfer-encoding"]
  @max_name_bytes 256
  @var_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @max_vars 64
  @max_var_bytes 65_536

  # A body path read on a body in memory of this many bytes or more goes
  # through a `JsonDoc` (`read_path/4`).
  @doc_min_bytes 65_536
  @error_names ~w(type message step_id status target attempt step request response answer)
  # Where the values the pipelines inside a wrapper wrote to its inner
  # parameters are held (`:outer`): in the variables, under a key no
  # variable name can be, so they travel and are recorded with them and
  # no `vars` read reaches them.
  @outer_key "@outer"

  @typedoc "A kind of location."
  @type kind ::
          :query
          | :request_headers
          | :request_body
          | :response_headers
          | :response_body
          | :vars
          | :response_status
          | :error
          | :steps
          | :path
          | :input
          | :outer
          | :context
          | :url
          | :method
          | :upstream

  @typedoc """
  A parsed location: `name` for a query parameter, a header or a variable,
  `path` (JSON path segments, or nil for the whole body) for a body.
  """
  @type t ::
          %{in: :query, name: String.t() | nil}
          | %{
              required(:in) => :request_headers | :response_headers,
              required(:name) => String.t() | nil,
              optional(:lower) => String.t()
            }
          | %{
              required(:in) => :vars,
              required(:name) => String.t(),
              optional(:path) => JsonPath.segments()
            }
          | %{in: :request_body | :response_body, path: JsonPath.segments() | nil}
          | %{in: :response_status}
          | %{in: :error, name: String.t()}
          | %{
              in: :steps,
              id: String.t(),
              output: String.t(),
              key: String.t() | nil,
              path: JsonPath.segments() | nil
            }
          | %{in: :path, name: String.t()}
          | %{in: :url, name: String.t() | nil}
          | %{in: :method}
          | %{in: :upstream, name: String.t()}
          | %{
              required(:in) => :input | :outer | :context,
              required(:name) => String.t(),
              optional(:path) => JsonPath.segments()
            }

  @typedoc """
  What a write carries besides a value (`write/3`): `:remove`,
  `{:put_if_present, value}` or `{:append, value}`.
  """
  @type op :: :remove | {:put_if_present, term()} | {:append, term()}

  @typedoc "What a step sees of its exchange; see the module doc."
  @type view :: %{
          required(:request) => map() | nil,
          required(:response) => map() | nil,
          required(:request_body) => binary() | Body.t() | nil,
          required(:response_body) => binary() | Body.t() | nil,
          required(:vars) => map(),
          optional(:error) => map() | nil,
          optional(:steps) => AlterneraProxy.Plugin.StepOutputs.scope(),
          optional(:input) => map() | nil,
          optional(:limits) => %{var_bytes: pos_integer()}
        }

  @doc """
  The variables' key the values written to Outer pipeline parameters are
  held under (`:outer`): not a variable name, so no variable read or write
  reaches it.
  """
  @spec outer_key() :: String.t()
  def outer_key, do: @outer_key

  @doc """
  The key a step's summary marks a value written to `location` under
  (`header_vars`, a variable to the header it came from): a variable's own
  name, `context.<name>` for a context name and `outer.<name>` for an
  outer pipeline parameter, which no variable name can be (a variable's
  name holds only letters, digits and `_`, `parse/1`). Only these three
  hold a value a mark follows; any other location raises.
  """
  @spec mark_key(t()) :: String.t()
  def mark_key(%{in: :outer, name: name}), do: "outer." <> name
  def mark_key(%{in: :context, name: name}), do: "context." <> name
  def mark_key(%{in: :vars, name: name}), do: name

  @doc """
  The values the pipelines inside a wrapper wrote to its inner parameters
  that a view holds (name => value), or nil.
  """
  @spec outer_values(view()) :: map() | nil
  def outer_values(%{vars: %{@outer_key => %{} = written}}), do: written
  def outer_values(_view), do: nil

  @doc "The kinds, as stored."
  @spec kinds() :: [String.t()]
  def kinds, do: @kind_names

  @doc "The most variables a pipeline holds on one exchange (each pipeline has its own)."
  @spec max_vars() :: pos_integer()
  def max_vars, do: @max_vars

  @doc """
  The floor of a variable's size, as JSON: the most a variable holds
  without a tenant, and for a tenant whose `body_inspect_max_bytes` is
  lower. A tenant's variables may be as large as its
  `body_inspect_max_bytes` (the view's `limits.var_bytes`).
  """
  @spec max_var_bytes() :: pos_integer()
  def max_var_bytes, do: @max_var_bytes

  @doc "An empty view, for a phase that has nothing yet."
  @spec empty_view() :: view()
  def empty_view,
    do: %{
      request: nil,
      response: nil,
      request_body: nil,
      response_body: nil,
      vars: %{},
      error: nil
    }

  @doc """
  Parses a stored location. Strict: an unknown kind, a missing or invalid
  name, a path on a kind that takes none, or any other key is refused.
  """
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(%{"in" => "response_status"} = settings) do
    case Map.keys(settings) -- ["in"] do
      [] -> {:ok, %{in: :response_status}}
      extra -> {:error, "response_status takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "error"} = settings) do
    case {Map.keys(settings) -- ["in", "name"], Map.get(settings, "name")} do
      {[], name} when name in @error_names ->
        {:ok, %{in: :error, name: name}}

      {[], name} ->
        {:error, "error reads one of #{Enum.join(@error_names, ", ")}, not #{inspect(name)}"}

      {extra, _name} ->
        {:error, "error takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "path"} = settings) do
    case {Map.keys(settings) -- ["in", "name"], Map.get(settings, "name")} do
      {[], name} when is_binary(name) ->
        if Regex.match?(@var_name, name),
          do: {:ok, %{in: :path, name: name}},
          else: {:error, "#{inspect(name)} is not a path parameter name"}

      {[], _name} ->
        {:error, "path reads a parameter of the path template by name"}

      {extra, _name} ->
        {:error, "path takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "method"} = settings) do
    case Map.keys(settings) -- ["in"] do
      [] -> {:ok, %{in: :method}}
      extra -> {:error, "method takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "url"} = settings) do
    case {Map.keys(settings) -- ["in", "name"], Map.get(settings, "name")} do
      {[], name} when name in [nil, ""] ->
        {:ok, %{in: :url, name: nil}}

      {[], name} when name in @url_parts ->
        {:ok, %{in: :url, name: name}}

      {[], name} ->
        {:error,
         "url reads the whole URL or one of #{Enum.join(@url_parts, ", ")}, not #{inspect(name)}"}

      {extra, _name} ->
        {:error, "url takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "upstream"} = settings) do
    case {Map.keys(settings) -- ["in", "name"], Map.get(settings, "name")} do
      {[], "url"} -> {:ok, %{in: :upstream, name: "url"}}
      {[], name} -> {:error, "upstream reads its url, not #{inspect(name)}"}
      {extra, _name} -> {:error, "upstream takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => "steps"} = settings) do
    case Map.keys(settings) -- ["in", "id", "output", "key", "path"] do
      [] -> parse_step_output(settings)
      extra -> {:error, "steps takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  def parse(%{"in" => kind} = settings) when kind in @kind_names do
    kind = String.to_existing_atom(kind)

    allowed_keys =
      cond do
        kind in @bodies -> ["in", "path"]
        kind == :outer -> ["in", "name"]
        kind in [:vars, :input, :context] -> ["in", "name", "path"]
        true -> ["in", "name"]
      end

    case Map.keys(settings) -- allowed_keys do
      [] -> parse_address(kind, settings)
      extra -> {:error, "#{kind} takes no #{Enum.join(Enum.sort(extra), ", ")}"}
    end
  end

  # Spec 059's name for the Outer pipeline parameter (spec 063 D6).
  def parse(%{"in" => "wrapper"}),
    do: {:error, "wrapper is now outer: an Outer pipeline parameter is {\"in\": \"outer\"}"}

  def parse(%{"in" => kind}) when is_binary(kind),
    do: {:error, "unknown location #{inspect(kind)} (one of #{Enum.join(@kind_names, ", ")})"}

  def parse(%{}), do: {:error, "no location (in)"}
  def parse(_settings), do: {:error, "a location is an object with an \"in\" key"}

  defp parse_step_output(settings) do
    id = trimmed(Map.get(settings, "id"))
    output = trimmed(Map.get(settings, "output"))
    key = trimmed(Map.get(settings, "key"))

    case step_output_error(id, output, key, Map.get(settings, "path")) do
      nil ->
        path =
          case JsonPath.segments(Map.get(settings, "path")) do
            [] -> nil
            segments -> segments
          end

        {:ok,
         %{in: :steps, id: id, output: output, key: if(key == "", do: nil, else: key), path: path}}

      message ->
        {:error, message}
    end
  end

  defp step_output_error(id, output, key, path) do
    cond do
      not text?(id) -> "a step output needs the step's id"
      not text?(output) -> "a step output needs the output's name (body, status, headers, …)"
      not (is_nil(key) or is_binary(key)) -> "the key of a step output is text"
      not (is_nil(path) or is_binary(path)) -> "the path of a step output is text"
      true -> nil
    end
  end

  defp text?(value), do: is_binary(value) and value != ""

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(other), do: other

  defp parse_address(kind, settings) when kind in @bodies do
    case Map.get(settings, "path") do
      nil ->
        {:ok, %{in: kind, path: nil}}

      path when is_binary(path) ->
        case JsonPath.segments(path) do
          [] -> {:ok, %{in: kind, path: nil}}
          segments -> {:ok, %{in: kind, path: segments}}
        end

      _other ->
        {:error, "the path of #{kind} is not text"}
    end
  end

  # A variable's path is kept only when it names something inside it: an
  # empty path is the variable itself.
  defp parse_address(:vars, settings) do
    with {:ok, location} <- parse_name(:vars, settings) do
      case Map.get(settings, "path") do
        nil ->
          {:ok, location}

        path when is_binary(path) ->
          case JsonPath.segments(path) do
            [] -> {:ok, location}
            segments -> {:ok, Map.put(location, :path, segments)}
          end

        _other ->
          {:error, "the path of vars is not text"}
      end
    end
  end

  defp parse_address(kind, settings) when kind in [:input, :outer, :context] do
    name = Map.get(settings, "name")
    name = if is_binary(name), do: String.trim(name), else: name

    cond do
      not Input.name?(name) ->
        {:error,
         "#{named_what(kind)} needs a name: a letter or _ first, then letters, digits and _ (at most 64)"}

      is_nil(Map.get(settings, "path")) ->
        {:ok, %{in: kind, name: name}}

      is_binary(Map.get(settings, "path")) ->
        case JsonPath.segments(Map.get(settings, "path")) do
          [] -> {:ok, %{in: kind, name: name}}
          segments -> {:ok, %{in: kind, name: name, path: segments}}
        end

      true ->
        {:error, "the path of #{kind} is not text"}
    end
  end

  defp parse_address(kind, settings), do: parse_name(kind, settings)

  defp named_what(:input), do: "an input"
  defp named_what(:outer), do: "an outer pipeline parameter"
  defp named_what(:context), do: "a context name"

  # The query or a head's headers without a name is all of them; a
  # variable always needs one.
  defp parse_name(kind, settings) do
    case Map.get(settings, "name") do
      name when is_binary(name) -> check_name(kind, String.trim(name))
      nil when kind != :vars -> {:ok, %{in: kind, name: nil}}
      nil -> {:error, "a variable needs a name"}
      _other -> {:error, "the name of #{kind} is not text"}
    end
  end

  defp check_name(:vars, ""), do: {:error, "a variable needs a name"}
  defp check_name(kind, ""), do: {:ok, %{in: kind, name: nil}}

  defp check_name(kind, name) when byte_size(name) > @max_name_bytes,
    do: {:error, "the name of #{kind} is over #{@max_name_bytes} bytes"}

  defp check_name(:vars, name) do
    if Regex.match?(@var_name, name),
      do: {:ok, %{in: :vars, name: name}},
      else:
        {:error,
         "variable name #{inspect(name)} must start with a letter or _ and hold only " <>
           "letters, digits and _ (at most 64)"}
  end

  defp check_name(kind, name) when kind in [:request_headers, :response_headers] do
    if header_name?(name),
      do: {:ok, header(kind, name)},
      else: {:error, "#{inspect(name)} is not a valid header name"}
  end

  defp check_name(:query, name), do: {:ok, %{in: :query, name: name}}

  @doc """
  The location of the header `name` on `kind`'s side, with its lower-case
  form (`:lower`) worked out here, once: a step builds its header
  locations when it is prepared (`parse/1` does this for a stored one),
  and every read and write of the location then finds the header by
  `:lower` without lower-casing `name` again. `name` keeps the step's
  spelling, which a new header is sent with.

  A header location built without `:lower` still works: its name is
  lower-cased at each use.
  """
  @spec header(:request_headers | :response_headers, String.t()) :: t()
  def header(kind, name)
      when kind in [:request_headers, :response_headers] and is_binary(name),
      do: %{in: kind, name: name, lower: lower(name)}

  @doc """
  Whether two locations name the same place: `:lower`, worked out from the
  name, is left out of the comparison, so a header location built with it
  and one built without are the same.
  """
  @spec same?(t(), t()) :: boolean()
  def same?(a, a), do: true
  def same?(a, b), do: Map.delete(a, :lower) == Map.delete(b, :lower)

  # A header location's name in lower case: the one `header/2` worked out,
  # else lower-cased here.
  defp wanted(%{lower: lower}), do: lower
  defp wanted(%{name: name}), do: lower(name)

  @doc """
  Whether `name` is a header field name as it stands: a non-empty RFC 9110
  `token`, untrimmed. It is the rule `Proxy.Streaming.H1Grammar.token?/1`
  holds for the proxy, which a plugin cannot call; a test keeps the two
  equal. `parse/1` applies it to a header location's trimmed name.
  """
  @spec header_name?(term()) :: boolean()
  def header_name?(name) when is_binary(name) and name != "",
    do: name |> :binary.bin_to_list() |> Enum.all?(&tchar?/1)

  def header_name?(_name), do: false

  defp tchar?(byte), do: byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in @tchars

  @doc "A parsed location back in its stored form."
  @spec to_settings(t()) :: map()
  def to_settings(%{in: :response_status}), do: %{"in" => "response_status"}
  def to_settings(%{in: :method}), do: %{"in" => "method"}
  def to_settings(%{in: :error, name: name}), do: %{"in" => "error", "name" => name}

  def to_settings(%{in: :steps, id: id, output: output} = location) do
    %{"in" => "steps", "id" => id, "output" => output}
    |> then(&if(location.key, do: Map.put(&1, "key", location.key), else: &1))
    |> then(&if(location.path, do: Map.put(&1, "path", Enum.join(location.path, ".")), else: &1))
  end

  def to_settings(%{in: kind, name: name, path: segments})
      when kind in [:vars, :input, :context],
      do: %{"in" => Atom.to_string(kind), "name" => name, "path" => Enum.join(segments, ".")}

  def to_settings(%{in: kind, path: nil}), do: %{"in" => Atom.to_string(kind)}

  def to_settings(%{in: kind, path: segments}),
    do: %{"in" => Atom.to_string(kind), "path" => Enum.join(segments, ".")}

  def to_settings(%{in: kind, name: nil}), do: %{"in" => Atom.to_string(kind)}
  def to_settings(%{in: kind, name: name}), do: %{"in" => Atom.to_string(kind), "name" => name}

  @doc """
  The side of the exchange a location belongs to: `:request`, `:response`,
  or `:exchange` for a variable, the error, a step output and an input.
  """
  @spec side(t()) :: :request | :response | :exchange
  def side(%{in: kind})
      when kind in [:query, :request_headers, :request_body, :path, :url, :method, :upstream],
      do: :request

  def side(%{in: kind}) when kind in [:response_headers, :response_body, :response_status],
    do: :response

  def side(%{in: kind}) when kind in [:vars, :error, :steps, :input, :outer, :context],
    do: :exchange

  @doc """
  Whether a step of an Implementation of own steps may write `location`
  in either phase of its side: a variable, or the response it makes,
  which is sent only when the request side ends (`Plugin.Signature.follows?/1`).
  Nil, nothing written, counts.
  """
  @spec answer_write?(t() | nil) :: boolean()
  def answer_write?(nil), do: true

  def answer_write?(%{in: kind})
      when kind in [:vars, :response_body, :response_status, :response_headers],
      do: true

  def answer_write?(_location), do: false

  @doc """
  `view` with every body not in `keep` set to nil: what a host hands a step
  whose signature reads or writes those bodies (`Signature.bodies/1`,
  plus its phase's own), so it reads, holds and counts no other.
  """
  @spec only_bodies(map(), [:request_body | :response_body]) :: map()
  def only_bodies(view, keep) do
    Enum.reduce(@bodies, view, fn key, view ->
      if key in keep, do: view, else: Map.put(view, key, nil)
    end)
  end

  @doc "The body a location names, or nil."
  @spec body(t()) :: :request_body | :response_body | nil
  def body(%{in: kind}) when kind in @bodies, do: kind
  def body(_location), do: nil

  @doc """
  Whether a step of `direction` may read (`:read`) or write (`:write`) the
  location; see "Directions" in the module doc.
  """
  @spec allowed(t(), :request | :response | :answer, :read | :write) ::
          :ok | {:error, String.t()}
  def allowed(%{in: kind} = location, _direction, :write) when kind in @read_only,
    do: {:error, "the #{describe(location)} is read only"}

  def allowed(%{in: :outer, name: name} = location, _direction, :read),
    do:
      {:error,
       "the #{describe(location)} is written by the pipelines inside a wrapper; the wrapper " <>
         "reads it as input #{name}"}

  # Context is written whole, once (spec 063 FR-021).
  def allowed(%{in: :context, path: [_ | _]} = location, _direction, :write),
    do:
      {:error, "the #{describe(location)} cannot be written at a path: context is written whole"}

  # The request line is the request's alone, and set before the dial: only
  # a request step writes it (`writes_url: true` is checked by the runner).
  def allowed(%{in: :url}, :request, :write), do: :ok

  def allowed(%{in: :url} = location, _direction, :write),
    do:
      {:error,
       "only a request step can write the #{describe(location)}: the request line is set before the request is forwarded"}

  def allowed(%{name: nil} = location, _direction, :write) do
    {:error, "the #{describe(location)} cannot be written at once: name one"}
  end

  def allowed(location, direction, access) do
    case {direction, access, side(location)} do
      {_direction, _access, :exchange} ->
        :ok

      {:request, _access, :request} ->
        :ok

      {:answer, _access, _side} ->
        :ok

      {:response, :read, _side} ->
        :ok

      {:response, :write, :response} ->
        :ok

      {:request, access, :response} ->
        {:error,
         "a request step cannot #{access} the #{describe(location)}: there is no response yet"}

      {:response, :write, :request} ->
        {:error,
         "a response step cannot write the #{describe(location)}: the request has already been forwarded"}
    end
  end

  @doc """
  The direction a plugin is prepared with, from its settings'
  `"direction"`: `:request`, `:response`, or `:answer` (the request side
  of an Implementation of own steps); `{:error, message}` for anything else, nil
  included (the runner always injects one).
  """
  @spec direction(term()) :: {:ok, :request | :response | :answer} | {:error, String.t()}
  def direction("request"), do: {:ok, :request}
  def direction("response"), do: {:ok, :response}
  def direction("answer"), do: {:ok, :answer}

  def direction(other),
    do: {:error, "direction #{inspect(other)} is not request, response or answer"}

  @doc """
  The side whose phases a step of `direction` runs in: an `answer` step
  runs on the request (its flow makes the response before any upstream).
  """
  @spec phase_side(:request | :response | :answer) :: :request | :response
  def phase_side(:response), do: :response
  def phase_side(_request_or_answer), do: :request

  @doc """
  The body that is a step's own (its default source and target): the
  request body for a request step, the response body for a response step
  and for an `answer` step, whose own output is the response it makes.
  """
  @spec own_body(:request | :response | :answer) :: :request_body | :response_body
  def own_body(:request), do: :request_body
  def own_body(_response_or_answer), do: :response_body

  @doc "A location in words, for summaries and messages."
  @spec describe(t()) :: String.t()
  def describe(%{in: :query, name: nil}), do: "query parameters"
  def describe(%{in: :request_headers, name: nil}), do: "request headers"
  def describe(%{in: :response_headers, name: nil}), do: "response headers"
  def describe(%{in: :query, name: name}), do: "query parameter #{name}"
  def describe(%{in: :request_headers, name: name}), do: "request header #{name}"
  def describe(%{in: :response_headers, name: name}), do: "response header #{name}"

  def describe(%{in: :vars, name: name, path: [_ | _] = segments}),
    do: "variable #{name} at #{Enum.join(segments, ".")}"

  def describe(%{in: :vars, name: name}), do: "variable #{name}"

  def describe(%{in: :input, name: name, path: [_ | _] = segments}),
    do: "input #{name} at #{Enum.join(segments, ".")}"

  def describe(%{in: :input, name: name}), do: "input #{name}"

  def describe(%{in: :context, name: name, path: [_ | _] = segments}),
    do: "context #{name} at #{Enum.join(segments, ".")}"

  def describe(%{in: :context, name: name}), do: "context #{name}"

  def describe(%{in: :outer, name: name}), do: "outer pipeline parameter #{name}"
  def describe(%{in: :response_status}), do: "response status"
  def describe(%{in: :error, name: name}), do: "error #{name}"

  def describe(%{in: :steps, id: id, output: output} = location) do
    below = [location.key | location.path || []] |> Enum.reject(&is_nil/1) |> Enum.join(".")
    base = "output #{output} of step #{id}"
    if below == "", do: base, else: "#{base} at #{below}"
  end

  def describe(%{in: :path, name: name}), do: "path parameter #{name}"
  def describe(%{in: :url, name: nil}), do: "URL"
  def describe(%{in: :url, name: part}), do: "URL #{part}"
  def describe(%{in: :method}), do: "method"
  def describe(%{in: :upstream}), do: "upstream URL"
  def describe(%{in: :request_body, path: nil}), do: "request body"
  def describe(%{in: :response_body, path: nil}), do: "response body"

  def describe(%{in: kind, path: segments}),
    do: "#{describe(%{in: kind, path: nil})} at #{Enum.join(segments, ".")}"

  @doc """
  The settings field a plugin's `settings_schema/0` lists for a location,
  under `key` (`"source"`, `"target"`).
  """
  @spec schema_field(String.t(), String.t(), boolean()) :: AlterneraProxy.Plugin.schema_field()
  def schema_field(key, description, required \\ true) do
    # A location decides what the step reads or writes: never set by match.
    %{
      key: key,
      type: :map,
      required: required,
      configurable: false,
      description: description <> " " <> schema_note()
    }
  end

  @doc """
  What every location field of a `settings_schema/0` says after its own
  description: the shape of the object. The guide's plugin reference prints
  it once rather than in every field.
  """
  @spec schema_note() :: String.t()
  def schema_note do
    "An object: `in`, one of #{Enum.map_join(@kind_names, ", ", &"`#{&1}`")}; " <>
      "`name` for a query parameter, a header, a variable or a path parameter " <>
      "(`path`, read only: a `{name}` of the pipeline's path template); for a body, " <>
      "an optional JSON `path` (the whole body without one); for a variable, " <>
      "an optional `path` inside it (a write into an unset variable creates it as an object); " <>
      "for `steps` (read only), an earlier step's `id` and `output`, and an optional `key` " <>
      "(a header, a named output) or `path` inside it; for `input` (read only: a parameter " <>
      "of the pipeline, passed by a caller or, for an inner parameter, written by the " <>
      "pipelines inside it), the parameter's `name` and an optional `path` inside it; for " <>
      "`outer` (write only: an inner parameter of the pipelines around this one, " <>
      "which they read as `input` after their Continue), the parameter's `name`; " <>
      "`url`, `method` and `upstream` read the request line (see the location kinds)."
  end

  ## Reading

  @doc """
  Reads a location: `{:ok, value}`, `:missing` when there is nothing there
  (no such header, parameter, field or variable), or `{:error, reason}`
  when it cannot be read (a body the forwarder does not hold, a body path
  into a body that is not JSON). A JSON path into a spooled body, which
  only a step that takes handles sees, is `{:error, {:claim_refused, kind,
  message}}` when the application has no room to read it
  (`Host.claim_held_bytes/2`; `Host.claim_refusal/2` is the step error it
  makes).
  """
  @spec read(t(), view()) ::
          {:ok, term()}
          | :missing
          | {:error, String.t() | {:claim_refused, :busy | :size, String.t()}}
  def read(%{in: :response_status}, view) do
    case view.response do
      nil ->
        {:error, "the response is not available"}

      response ->
        if is_integer(status_of(response)), do: {:ok, status_of(response)}, else: :missing
    end
  end

  def read(%{in: kind} = location, view) when kind in [:url, :method, :upstream] do
    case view.request do
      nil -> {:error, "the request is not available"}
      request -> request_line(location, request)
    end
  end

  def read(%{in: :steps} = location, view) do
    segments = Enum.reject([location.key | location.path || []], &is_nil/1)

    case StepOutputs.fetch(Map.get(view, :steps), {location.id, location.output}, segments) do
      {:ok, value} -> {:ok, value}
      :error -> :missing
    end
  end

  def read(%{in: :outer} = location, _view),
    do: {:error, "the #{describe(location)} is write only"}

  def read(%{in: :input, name: name} = location, view) do
    case Input.fetch(Map.get(view, :input), name, Map.get(location, :path, [])) do
      {:ok, value} -> {:ok, value}
      :error -> :missing
    end
  end

  def read(%{in: :error, name: name}, view) do
    case Map.get(view, :error) do
      nil ->
        :missing

      error ->
        value = error |> error_map() |> Map.get(name)
        if is_nil(value), do: :missing, else: {:ok, value}
    end
  end

  def read(%{in: :path, name: name}, view) do
    case view.request do
      nil ->
        {:error, "the request is not available"}

      request ->
        case request |> Map.get(:path_params, %{}) |> Map.get(name) do
          nil -> :missing
          value -> {:ok, value}
        end
    end
  end

  # The query or a head's headers as a whole: an object of name to value
  # (`query/1`, `headers/1`), keys sorted.
  def read(%{in: :query, name: nil}, view) do
    case view.request do
      nil -> {:error, "the request is not available"}
      request -> {:ok, sorted_object(query(request))}
    end
  end

  def read(%{in: kind, name: nil}, view) when kind in [:request_headers, :response_headers] do
    case head(view, kind) do
      nil -> {:error, "the #{side_word(kind)} is not available"}
      head -> {:ok, sorted_object(headers(head))}
    end
  end

  def read(%{in: :query, name: name}, view) do
    case view.request do
      nil -> {:error, "the request is not available"}
      request -> request |> query_string() |> query_values(name) |> joined()
    end
  end

  def read(%{in: kind, name: name} = location, view)
      when kind in [:request_headers, :response_headers] and is_binary(name) do
    case head(view, kind) do
      nil -> {:error, "the #{side_word(kind)} is not available"}
      head -> read_header(head, wanted(location))
    end
  end

  # A body held in a file is in a view only for a step that takes handles
  # (`body_handles: true`, the Request step), or one that reads and writes
  # it only at paths: whole, it is handed back as it is, for the step to
  # send from the file; by a path it is read through a `JsonDoc` built over
  # the file, and only the value is loaded (`read_file_path/4`). A body
  # such a step edited is its document over the file (`JsonDoc.body/1`):
  # read by a path the same way, whole as its text.
  def read(%{in: kind, path: path} = location, view) when kind in @bodies do
    case Map.get(view, kind) do
      nil -> {:error, "the #{describe(%{location | path: nil})} is not held"}
      {:file, _path, _size} = body when path == nil -> {:ok, body}
      {:file, _path, _size} = body -> read_file_path(body, path, kind, view)
      %JsonDoc{} = doc when path == nil -> read_doc_whole(doc, kind, view)
      %JsonDoc{} = doc -> read_doc_path(doc, path, kind, view)
      body when path == nil -> {:ok, as_binary(body)}
      body -> read_path(as_binary(body), path, kind, view)
    end
  end

  # The context the frame sees (`view.context`: the names its owner wrote
  # and it may read, `Pipelines.Runner`), a value or a value inside it.
  def read(%{in: :context, name: name} = location, view) do
    with {:ok, value} <- Map.fetch(Map.get(view, :context) || %{}, name),
         {:ok, value} <- JsonPath.dig(value, Map.get(location, :path, [])) do
      {:ok, value}
    else
      :error -> :missing
    end
  end

  def read(%{in: :vars, name: name} = location, view) do
    with {:ok, value} <- Map.fetch(view.vars, name),
         {:ok, value} <- JsonPath.dig(value, Map.get(location, :path, [])) do
      {:ok, value}
    else
      :error -> :missing
    end
  end

  # The request line as the request stands: its own fields, which a rewrite
  # keeps in step with its `:url` (the host read without the port a rewrite
  # may leave on `:host`), else the URL's parts.
  defp request_line(%{in: :method}, request), do: present(Map.get(request, :method))
  defp request_line(%{in: :url, name: nil}, request), do: present(Map.get(request, :url))

  defp request_line(%{in: :url, name: "port"}, request) do
    case Map.get(request, :port) || uri(request).port do
      port when is_integer(port) -> {:ok, port}
      _none -> :missing
    end
  end

  defp request_line(%{in: :url, name: "scheme"}, request),
    do: present(Map.get(request, :scheme) || uri(request).scheme)

  defp request_line(%{in: :url, name: "host"}, request),
    do: present(bare_host(Map.get(request, :host)) || uri(request).host)

  defp request_line(%{in: :url, name: "path"}, request),
    do: present(Map.get(request, :path) || uri(request).path)

  defp request_line(%{in: :url, name: "query"}, request),
    do: present(Map.get(request, :query_string) || uri(request).query)

  # On a reverse site the door sets `:upstream_url`; elsewhere the request
  # goes where its URL says.
  defp request_line(%{in: :upstream}, request) do
    case Map.get(request, :upstream_url) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _none -> request_line(%{in: :url, name: nil}, request)
    end
  end

  # A rewrite to a port that is not the scheme's default keeps the port on
  # `:host` (`backend:8080`, as the `Host` header carries it); the host is
  # the name alone, an IPv6 address without its brackets, as the URL's.
  defp bare_host("[" <> rest = host) do
    case :binary.split(rest, "]") do
      [address, ""] -> address
      [address, ":" <> digits] -> if(digits?(digits), do: address, else: host)
      _other -> host
    end
  end

  defp bare_host(host) when is_binary(host) do
    case :binary.split(host, ":", [:global]) do
      [name, digits] -> if(digits?(digits), do: name, else: host)
      _other -> host
    end
  end

  defp bare_host(_host), do: nil

  defp uri(request) do
    case Map.get(request, :url) do
      url when is_binary(url) -> URI.parse(url)
      _none -> %URI{}
    end
  end

  defp present(value) when is_binary(value) and value != "", do: {:ok, value}

  defp present(value) when is_atom(value) and value not in [nil, true, false],
    do: {:ok, Atom.to_string(value)}

  defp present(_none), do: :missing

  # A body path is read through a `JsonDoc` (`docs/1`): the one the view
  # carries for this very body, or, for a body of `@doc_min_bytes` or more,
  # one built here: a scan that keeps nothing of the values, then a decode
  # of the value the path picks, instead of a decode of the whole body. A
  # document built here is noted (`build_doc/3`) for the host to keep with
  # the body. A smaller body is decoded whole, which costs less than the
  # scan.
  defp read_path(body, path, kind, view) do
    case doc_for(view, kind, body) do
      %JsonDoc{} = doc ->
        fetch_doc(doc, path)

      {:not_json, _source} ->
        not_json()

      nil when byte_size(body) >= @doc_min_bytes ->
        with {:ok, doc} <- build_doc(view, kind, body, fn -> JsonDoc.open(body) end),
             do: fetch_doc(doc, path)

      nil ->
        read_path(body, path)
    end
  end

  defp fetch_doc(doc, path) do
    case JsonDoc.fetch(doc, path) do
      {:ok, value} -> {:ok, value}
      :error -> :missing
    end
  end

  @doc """
  The `JsonDoc`s a view carries for its bodies, by body (`:request_body`,
  `:response_body`): the host puts in the view (`:json_docs`) those it
  kept from earlier steps, and how the pipeline wants each body indexed
  (`:json_index`, `:auto` unless it says `:off` or `:always`). A body path
  read uses a document only for the body it was built over
  (`JsonDoc.reads?/2`).
  """
  @spec docs(map()) :: %{optional(atom()) => JsonDoc.verdict()}
  def docs(view), do: Map.get(view, :json_docs) || %{}

  defp doc_for(view, kind, body) do
    case docs(view) do
      %{^kind => doc} -> if JsonDoc.reads?(doc, body), do: doc
      _none -> nil
    end
  end

  # A document `open` builds for the body of `kind`, noted
  # (`JsonDoc.note_built/2`) for the host to keep with the body: only in a
  # view the host built (one that says how it wants the bodies indexed,
  # `:json_index`), where the host takes what was noted after the step, and
  # not where the pipeline turned the body's index off. A body that is not
  # JSON is noted as such (`JsonDoc.not_json/1`), so that the next path
  # read of it, in this step or a later one, does not scan it again.
  defp build_doc(view, kind, body, open) do
    case open.() do
      {:ok, doc} ->
        note_built(view, kind, doc)
        {:ok, doc}

      {:error, :not_json} ->
        note_built(view, kind, JsonDoc.not_json(body))
        not_json()

      {:error, _reason} = error ->
        error
    end
  end

  defp note_built(%{json_index: %{} = index}, kind, doc) do
    case Map.get(index, kind, :auto) do
      :off -> :ok
      _keep -> JsonDoc.note_built(kind, doc)
    end
  end

  defp note_built(_view, _kind, _doc), do: :ok

  defp not_json, do: {:error, "the body is not JSON"}

  defp read_path(body, path) do
    case JsonPath.decode(body) do
      {:ok, json} ->
        case JsonPath.fetch(json, path) do
          {:ok, value} -> {:ok, value}
          :error -> :missing
        end

      {:error, _reason} ->
        {:error, "the body is not JSON"}
    end
  end

  @doc """
  `head` with the lower-case index of its header names: lowered name to
  the key as spelled, for each key that is not already lower case (empty
  for a head whose keys all are, as both doors parse them). The runner
  indexes every head it hands a plugin and removes the index from what it
  hands back; `read/2` and `write/3` keep it, so a plugin never sees it. A
  head without one (a plugin's own test) has its keys searched in any
  case instead.
  """
  @spec with_header_names(map()) :: map()
  def with_header_names(%{headers: headers} = head) when is_map(headers) do
    known = known_lower(head)

    spelled =
      for {name, _value} <- headers, is_binary(name), upper?(name) do
        {Map.get_lazy(known, name, fn -> lower(name) end), name}
      end

    put_names(head, Map.new(spelled))
  end

  def with_header_names(head), do: head

  @doc """
  `with_header_names/1`, taking each name's lower-case form from `names`
  (an index an earlier run of the head kept, `header_names/1`) where it
  holds one: a head handed from one pipeline to the next is indexed
  without lower-casing a name the one before already did.
  """
  @spec with_header_names(map(), %{optional(String.t()) => String.t()} | nil) :: map()
  def with_header_names(head, names) when is_map(names) and names != %{} and is_map(head),
    do: head |> put_names(names) |> with_header_names()

  def with_header_names(head, _names), do: with_header_names(head)

  @doc """
  The index `with_header_names/1` gave `head`, as the steps left it:
  lower-case name to the key as spelled, for the keys not in lower case
  (`%{}` when none is, nil for a head nobody indexed). The runner hands it
  to the doors with the message (`Pipelines.Runner.Result`'s
  `header_names`), so the name a step wrote is sent as the step spelled it
  and found by its lower-case form without lower-casing it again.
  """
  @spec header_names(map() | nil) :: %{optional(String.t()) => String.t()} | nil
  def header_names(nil), do: nil
  def header_names(head) when is_map(head), do: names(head)

  # The lower-case names an index `head` already carries, by the key as
  # spelled: a head indexed again after a step wrote to it (`write/3`
  # keeps the index, the step's name with the lower-case form its location
  # holds) has each of its names lower-cased once, not at every index.
  # Every entry was made by lower-casing its key, so one whose key is still
  # there is still true.
  defp known_lower(head) do
    case names(head) do
      nil -> %{}
      names -> Map.new(names, fn {lower, key} -> {key, lower} end)
    end
  end

  @doc """
  The key `head` keeps the header `name` under, in any spelling: its own
  when there is one, else `name` itself.
  """
  @spec header_key(map(), String.t()) :: String.t()
  def header_key(head, name), do: key_of(head, lower(name))

  # Whether a name holds a capital, eight bytes a step: the runner asks it
  # of every header of every head it hands a plugin.
  defguardp no_capital(c) when c < ?A or c > ?Z

  defp upper?(<<a, b, c, d, e, f, g, h, rest::binary>>)
       when no_capital(a) and no_capital(b) and no_capital(c) and no_capital(d) and
              no_capital(e) and no_capital(f) and no_capital(g) and no_capital(h),
       do: upper?(rest)

  defp upper?(<<c, rest::binary>>) when no_capital(c), do: upper?(rest)
  defp upper?(<<>>), do: false
  defp upper?(_capital), do: true

  # Lowered name => the key as spelled, for the keys not in lower case. A
  # Response keeps it among its private fields.
  # nil for a head nobody indexed (one a plugin's own test builds), whose
  # keys are then searched in any case.
  defp names(%{__struct__: _, private: private}) when is_map(private),
    do: Map.get(private, :header_names)

  defp names(%{__struct__: _}), do: nil
  defp names(head), do: Map.get(head, :header_names)

  defp put_names(%{__struct__: _} = head, names),
    do: %{head | private: Map.put(head.private || %{}, :header_names, names)}

  defp put_names(head, names), do: Map.put(head, :header_names, names)

  defp key_of(head, wanted) do
    case names(head) do
      nil ->
        keys = Map.keys(Map.get(head, :headers) || %{})
        Enum.find(keys, wanted, &(is_binary(&1) and lower(&1) == wanted))

      names ->
        Map.get(names, wanted, wanted)
    end
  end

  @doc """
  A head's headers as one map: names in lower case, a header sent more
  than once (or under several spellings) as its values joined with `", "`,
  or `"; "` for `Cookie` (RFC 9113 8.2.3: a comma may sit inside a cookie
  value), as `read/2` reads one.
  """
  @spec headers(map() | nil) :: %{String.t() => String.t()}
  def headers(nil), do: %{}

  # Each key through `lower/1`, which hands a name already in lower case
  # back as it is, so a key of any kind (an atom too) is found by its
  # lower-case name without trusting the index to cover it.
  def headers(head) do
    (Map.get(head, :headers) || %{})
    |> Enum.reduce(%{}, fn {name, value}, acc ->
      Map.update(
        acc,
        lower(to_string(name)),
        List.wrap(value),
        &(&1 ++ List.wrap(value))
      )
    end)
    |> Map.new(fn {name, values} ->
      {name, Enum.map_join(values, separator(name), &to_string/1)}
    end)
  end

  @doc """
  A request's query parameters as one map, decoded, a parameter sent more
  than once as its values joined with `", "`, as `read/2` reads one.
  """
  @spec query(map() | nil) :: %{String.t() => String.t()}
  def query(nil), do: %{}

  def query(request) do
    request
    |> query_string()
    |> String.split("&", trim: true)
    |> Enum.reduce([], fn pair, acc -> [split_pair(pair) | acc] end)
    |> Enum.reverse()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {name, values} -> {name, Enum.join(values, ", ")} end)
  end

  defp sorted_object(map),
    do: %Jason.OrderedObject{values: map |> Enum.sort_by(&elem(&1, 0)) |> Enum.to_list()}

  defp joined(values, separator \\ ", ")
  defp joined([], _separator), do: :missing
  defp joined(values, separator), do: {:ok, Enum.join(values, separator)}

  # How a header sent more than once reads as one value: `", "`, except
  # `Cookie`, whose crumbs join with `"; "` (RFC 9113 8.2.3).
  defp separator("cookie"), do: "; "
  defp separator(_name), do: ", "

  defp read_header(head, wanted), do: head |> header_values(wanted) |> joined(separator(wanted))

  # `wanted`: the name in lower case.
  defp header_values(head, wanted) do
    case Map.fetch(Map.get(head, :headers) || %{}, key_of(head, wanted)) do
      {:ok, value} -> List.wrap(value)
      :error -> []
    end
  end

  defp query_string(request) do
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

  # Only a pair whose name matches has its value decoded.
  defp query_values(query, name) do
    for pair <- String.split(query, "&", trim: true),
        pair_name(pair) == name,
        do: elem(split_pair(pair), 1)
  end

  defp pair_name(pair) do
    case :binary.split(pair, "=") do
      [key | _value] -> decode_component(key)
    end
  end

  defp split_pair(pair) do
    case :binary.split(pair, "=") do
      [key, value] -> {decode_component(key), decode_component(value)}
      [key] -> {decode_component(key), ""}
    end
  end

  # Text with no `%` and no `+` decodes as itself.
  defp decode_component(text) do
    if encoded?(text), do: URI.decode_www_form(text), else: text
  rescue
    ArgumentError -> text
  end

  # A byte scan: `:binary.match/2` builds its matcher on every call.
  defp encoded?(<<c, _rest::binary>>) when c in [?%, ?+], do: true
  defp encoded?(<<_c, rest::binary>>), do: encoded?(rest)
  defp encoded?(<<>>), do: false

  ## Writing

  @doc """
  Writes `value` to a location: `{:ok, view}` with the view changed, or
  `{:error, reason}` (a body that is not held or not JSON, a header value
  with a line break, a variable over its limits). `nil` is not a value:
  the caller leaves the location as it is.

  Besides a value, a write may carry an operation (`t:op/0`):

    * `:remove` drops a named header (every spelling of it), a named query
      parameter (every occurrence), the query (`url.query`) or the port
      (`url.port`, the scheme's default then); a header or parameter that
      is not there is not an error;
    * `{:put_if_present, value}` writes `value` to a named header or query
      parameter only when the message carries it, and leaves the view as
      it is otherwise;
    * `{:append, value}` adds `value` to a named header or query parameter
      beside what is there: one more value of a header (one more line of a
      header the head keeps as a list, `Set-Cookie` among them, else
      joined with `", "`, RFC 9110 §5.3, or `"; "` for `Cookie`, RFC 9113
      §8.2.3), one more `name=value` at the end of the query.

  An operation anywhere else is refused.

  The URL (`url`, and its parts `scheme`, `host`, `port`, `path`, `query`)
  is written into the request's own fields, the ones the forwarder dials
  from, and its `:url` rebuilt from them. `host` takes `name` or
  `name:port` (an IPv6 address in brackets), `port` an integer, `scheme`
  `http` or `https`, `path` an origin-form path, `query` the query string
  without its `?`, and the whole URL an absolute `http` or `https` URL with
  a host. None may carry a space or a control character. The `Host` header
  is not written here: the runner makes it follow a step's host write.
  """
  @spec write(t(), term(), view()) :: {:ok, view()} | {:error, String.t()}
  def write(_location, nil, _view), do: {:error, "no value to write"}

  def write(%{in: kind, name: name} = location, :remove, view)
      when kind in [:request_headers, :response_headers] and is_binary(name) do
    wanted = wanted(location)

    with :ok <- check_not_framing(name, wanted),
         {:ok, head} <- head_for_write(view, kind) do
      {:ok, put_head(view, kind, remove_header(head, wanted))}
    end
  end

  def write(%{in: :query, name: name}, :remove, view) when is_binary(name) do
    with {:ok, request} <- head_for_write(view, :query) do
      pairs =
        request
        |> query_string()
        |> String.split("&", trim: true)
        |> Enum.reject(&(pair_name(&1) == name))

      {:ok, %{view | request: put_query_string(request, Enum.join(pairs, "&"))}}
    end
  end

  def write(%{in: :url, name: part}, :remove, view) when part in ["query", "port"] do
    with {:ok, request} <- url_request(view) do
      # An empty query, not nil: nil would read the old URL's query again.
      request =
        if part == "query",
          do: Map.put(request, :query_string, ""),
          else: Map.put(request, :port, nil)

      {:ok, %{view | request: rebuild_url(request)}}
    end
  end

  def write(location, :remove, _view),
    do:
      {:error,
       "only a named header or query parameter, or the URL's query or port, can be removed, not the #{describe(location)}"}

  def write(%{in: kind, name: name} = location, {:put_if_present, value}, view)
      when kind in [:query, :request_headers, :response_headers] and is_binary(name) do
    case read(location, view) do
      {:ok, _present} -> write(location, value, view)
      :missing -> {:ok, view}
      {:error, reason} -> {:error, reason}
    end
  end

  def write(%{in: kind, name: name} = location, {:append, value}, view)
      when kind in [:request_headers, :response_headers] and is_binary(name) do
    with :ok <- check_not_framing(name, wanted(location)),
         {:ok, head} <- head_for_write(view, kind),
         {:ok, text} <- text(value),
         :ok <- check_header_value(text) do
      case read(location, view) do
        :missing -> write(location, text, view)
        {:ok, _present} -> {:ok, put_head(view, kind, append_header(head, location, text))}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def write(%{in: :query, name: name}, {:append, value}, view) when is_binary(name) do
    with {:ok, request} <- head_for_write(view, :query),
         {:ok, text} <- text(value) do
      pair = URI.encode_www_form(name) <> "=" <> URI.encode_www_form(text)

      query =
        case query_string(request) do
          "" -> pair
          query -> query <> "&" <> pair
        end

      {:ok, %{view | request: put_query_string(request, query)}}
    end
  end

  def write(location, {op, _value}, _view) when op in [:put_if_present, :append],
    do:
      {:error,
       "#{op} applies to a named header or query parameter, not the #{describe(location)}"}

  def write(%{in: kind} = location, _value, _view) when kind in @read_only,
    do: {:error, "the #{describe(location)} is read only"}

  def write(%{in: :url, name: part} = location, value, view) do
    with {:ok, request} <- url_request(view),
         {:ok, request} <- put_url(part, value, request) do
      {:ok, %{view | request: rebuild_url(request)}}
    else
      {:error, reason} -> {:error, "#{describe(location)}: #{reason}"}
    end
  end

  # The values written to Outer pipeline parameters count as one variable
  # together: held to the variable cap together.
  def write(%{in: :outer, name: name}, value, view) do
    updated = Map.put(outer_values(view) || %{}, name, value)

    with {:ok, encoded} <- encode(updated),
         :ok <- check_outer(view.vars, encoded, var_bytes(view)) do
      {:ok, %{view | vars: Map.put(view.vars, @outer_key, updated)}}
    end
  end

  def write(%{in: :response_status}, value, view) do
    with {:ok, status} <- status_value(value) do
      case view.response do
        nil -> {:error, "the response is not available"}
        response -> {:ok, %{view | response: Map.put(response, :status, status)}}
      end
    end
  end

  def write(%{name: nil} = location, _value, _view),
    do: {:error, "the #{describe(location)} cannot be written at once: name one"}

  def write(%{in: :query, name: name}, value, view) do
    with {:ok, request} <- head_for_write(view, :query),
         {:ok, text} <- text(value) do
      {:ok, %{view | request: put_query(request, name, text)}}
    end
  end

  def write(%{in: kind, name: name} = location, value, view)
      when kind in [:request_headers, :response_headers] do
    with :ok <- check_not_framing(name, wanted(location)),
         {:ok, head} <- head_for_write(view, kind),
         {:ok, text} <- text(value),
         :ok <- check_header_value(text) do
      {:ok, put_head(view, kind, put_header(head, location, text))}
    end
  end

  # A body handle (`Plugin.Body`, a Request step's spooled response) is
  # written as it is: the runner carries it on as the body.
  def write(%{in: kind, path: nil} = location, value, view) when kind in @bodies do
    with {:ok, _body} <- held(view, location),
         {:ok, text} <- body_value(value) do
      {:ok, Map.put(view, kind, text)}
    end
  end

  # A field of a JSON body is written through the body's document
  # (`JsonDoc.put/3`, `JsonPath.put/3`'s rules): only the field's bytes
  # change, the rest of the body keeps its own, and the document is
  # brought to the new text without a scan. The edited document goes in
  # the view, so the step's next path read or write of the body uses it,
  # and is noted for the host to keep with the new body (`build_doc/4`'s
  # terms).
  def write(%{in: kind, path: path} = location, value, view) when kind in @bodies do
    with {:ok, body} <- held(view, location),
         {:ok, doc} <- doc_to_edit(view, kind, body),
         {:ok, doc} <- JsonDoc.put(doc, path, value) do
      {:ok, edited(view, kind, doc)}
    end
  end

  # A value inside a variable: set where the path says in the variable as
  # it stands (an unset one starts as an empty object, JSON text is
  # decoded and stays decoded), and the whole variable written back, so
  # its limits are checked on what it holds after the write.
  # Context (spec 063 FR-021, FR-021b, FR-025): written once, whole, by the
  # pipeline that declares the name (`view.context_types`, name to type),
  # converted to that type and held to the variable byte cap. Not a
  # variable: it counts toward no variable cap.
  def write(%{in: :context, name: name}, value, view) do
    context = Map.get(view, :context) || %{}

    with :ok <- unset_context(context, name),
         {:ok, type} <- declared_context(view, name),
         {:ok, converted} <- converted_context(name, value, type),
         {:ok, encoded} <- encode(converted),
         :ok <- context_size(name, encoded, var_bytes(view)) do
      {:ok, Map.put(view, :context, Map.put(context, name, converted))}
    end
  end

  def write(%{in: :vars, name: name, path: [_ | _] = segments} = location, value, view) do
    with {:ok, root} <- var_root(view.vars, name),
         {:ok, updated} <- prefixed_put(location, root, segments, value) do
      write(%{in: :vars, name: name}, updated, view)
    end
  end

  def write(%{in: :vars, name: name}, value, view) do
    with {:ok, encoded} <- encode(value),
         :ok <- check_var(view.vars, name, encoded, var_bytes(view)) do
      {:ok, %{view | vars: Map.put(view.vars, name, value)}}
    end
  end

  defp var_root(vars, name) do
    case Map.get(vars, name) do
      nil ->
        {:ok, %Jason.OrderedObject{values: []}}

      text when is_binary(text) ->
        case JsonPath.decode(text) do
          {:ok, json} -> {:ok, json}
          {:error, _reason} -> {:error, "variable #{name} holds text that is not JSON"}
        end

      value ->
        {:ok, value}
    end
  end

  defp prefixed_put(location, root, segments, value) do
    case JsonPath.put(root, segments, value) do
      {:ok, updated} -> {:ok, updated}
      {:error, reason} -> {:error, "#{describe(location)}: #{reason}"}
    end
  end

  defp status_of(%{status: status}), do: status
  defp status_of(_response), do: nil

  defp error_map(%{__struct__: _} = error), do: error |> Map.from_struct() |> error_map()
  defp error_map(%{} = error), do: Map.new(error, fn {key, value} -> {to_string(key), value} end)

  defp status_value(status) when is_integer(status) and status in 100..599, do: {:ok, status}

  defp status_value(status) when is_binary(status) do
    case Integer.parse(String.trim(status)) do
      {number, ""} -> status_value(number)
      _ -> {:error, "a status is a number of 100..599, not #{inspect(status)}"}
    end
  end

  defp status_value(status),
    do: {:error, "a status is a number of 100..599, not #{inspect(status)}"}

  defp held(view, %{in: kind} = location) do
    case Map.get(view, kind) do
      nil -> {:error, "the #{describe(%{location | path: nil})} is not held"}
      body -> {:ok, body}
    end
  end

  defp body_value({:file, _path, _size} = body), do: {:ok, body}
  # A body a step edited through its document (`Inputs.edit_json/3`).
  defp body_value(%JsonDoc{} = doc), do: {:ok, JsonDoc.body(doc)}
  defp body_value(value), do: text(value)

  # A body in a view is a binary, a `Plugin.Body` handle where the runner
  # has not read it for the step (`Pipelines.Runner`), or a document a
  # step edited over its file (`JsonDoc.body/1`).
  defp as_binary(body) when is_binary(body), do: body
  defp as_binary(%JsonDoc{} = doc), do: JsonDoc.to_binary(doc)
  defp as_binary(body), do: Body.read(body)

  # A spooled body read for a path: no larger than the exchange's body
  # limit (`view.limits.body_bytes`, put there by the runner; a view
  # without one has none), and never loaded. A process of its own, under
  # the step heap limit for the body's size (`Provisional.StepHeap`),
  # scans the file into a `JsonDoc` a block at a time and finds the value
  # the path picks; room for that value is then claimed in the
  # application's memory (`Host.claim_held_bytes/2`, at
  # `@json_read_factor`), and a second process, under the heap limit for
  # the value's size, reads and decodes only the value. Both processes
  # are metered (`Provisional.HeapPeak`). A read past its limit is stopped
  # there and fails. Should the step's own process be stopped meanwhile, a
  # reader still runs to its end, bounded by its heap limit, and its answer
  # goes nowhere.
  defp read_file_path({:file, _path, size} = body, path, kind, view) do
    with :ok <- within_body_limit(size, kind, view),
         {:ok, located} <- locate_in_file(body, path, kind, view),
         do: read_located(located)
  end

  # A path of a document a step edited over its file: located through its
  # pieces, and its value read as a file's is.
  defp read_doc_path(doc, path, kind, view) do
    with :ok <- within_body_limit(JsonDoc.size(doc), kind, view),
         {:ok, located} <- located(doc, path),
         do: read_located(located)
  end

  @doc """
  `fun` on the whole body of `kind` as text, for a step the runner hands
  its body unread (`json_doc:`), which neither claims that body nor bounds
  the step's heap for it: a body held in a file, or a document a step
  edited over one, is read and given to `fun` in a process of its own
  (`held/4`), its size claimed and that process under the heap limit for
  it, so what `fun` makes of the text (a decode) is bounded with it. A
  body in memory, which the runner accounted for, is read as `read/2`
  reads it and `fun` runs in the caller. `{:ok, result}`, `:missing`, or
  `held/4`'s errors and `read/2`'s.
  """
  @spec with_text(t(), map(), (binary() -> result)) ::
          {:ok, result} | :missing | {:error, held_error()}
        when result: term()
  def with_text(%{in: kind, path: nil} = location, view, fun) when kind in @bodies do
    case Map.get(view, kind) do
      {:file, _path, size} = body ->
        held(size, kind, view, fn -> fun.(Body.read(body)) end)

      %JsonDoc{} = doc ->
        held(JsonDoc.size(doc), kind, view, fn -> fun.(JsonDoc.to_binary(doc)) end)

      _other ->
        case read(location, view) do
          {:ok, text} when is_binary(text) -> {:ok, fun.(text)}
          {:ok, _not_text} -> {:error, "the #{describe(location)} is not text"}
          other -> other
        end
    end
  end

  @typedoc """
  Why `held/4` did not run its function to the end: the body limit (a
  message), a refused claim, the heap limit, or a crash (a message).
  """
  @type held_error ::
          String.t()
          | {:claim_refused, :busy | :size, String.t()}
          | {:memory_limit, String.t()}

  @doc """
  `fun` (no arguments) run as work on `bytes` of the body `kind` that the
  runner does not account for (a body it handed the step unread): within
  the exchange's body limit the view carries, `bytes` claimed through
  `Host.claim_held_bytes/1` while it runs, in a process of its own under
  the step heap limit for `bytes` (`Provisional.StepHeap.max_words/1`).
  `{:ok, result}`; `{:error, {:claim_refused, kind, message}}`, which the
  step answers as the application answers its own
  (`Host.claim_refusal/2`); `{:error, {:memory_limit, message}}` when the
  process was stopped at its limit (logged); `{:error, message}` past the
  body limit or when `fun` crashed (logged). What `fun` returns is copied
  back to the caller, apart from large binaries.
  """
  @spec held(non_neg_integer(), atom(), map(), (-> result)) ::
          {:ok, result} | {:error, held_error()}
        when result: term()
  def held(bytes, kind, view, fun) when kind in @bodies do
    with :ok <- within_body_limit(bytes, kind, view),
         {:ok, claim} <- claim_read(bytes) do
      try do
        case run_bounded(bytes, fun) do
          {:ok, result} ->
            {:ok, result}

          {:killed, mib} ->
            Logger.warning(
              "Work on #{bytes} bytes of a body passed its memory limit of #{mib} MiB"
            )

            {:error, {:memory_limit, "the step was stopped at its memory limit of #{mib} MiB"}}

          {:down, reason} ->
            Logger.error("Work on #{bytes} bytes of a body failed: #{inspect(reason, limit: 10)}")
            {:error, "the body could not be read"}
        end
      after
        Host.release_held_bytes(claim)
      end
    end
  end

  # The whole text of a document a step edited over its file: within the
  # exchange's body limit, its size claimed while it is read, in a process
  # under the heap limit for that size.
  defp read_doc_whole(doc, kind, view) do
    size = JsonDoc.size(doc)

    with :ok <- within_body_limit(size, kind, view),
         {:ok, claim} <- claim_read(size) do
      try do
        bounded(size, fn -> {:ok, JsonDoc.to_binary(doc)} end)
      after
        Host.release_held_bytes(claim)
      end
    end
  end

  defp read_located({doc, start, length}) do
    with {:ok, claim} <- claim_read(length) do
      try do
        bounded(length, fn -> doc |> JsonDoc.bytes(start, length) |> decode_value() end)
      after
        Host.release_held_bytes(claim)
      end
    end
  end

  # The bytes a JSON path read takes per byte of the value it decodes:
  # a parse measured at 12 times on 8 MB of JSON objects
  # (`Provisional.HeapPeak`), rounded up.
  @json_read_factor 14

  # Through the view's document for this file, or one built in a process
  # of its own under the heap limit for the file's size.
  defp locate_in_file(body, path, kind, view) do
    case doc_for(view, kind, body) do
      %JsonDoc{} = doc ->
        located(doc, path)

      {:not_json, _source} ->
        not_json()

      nil ->
        open = fn -> bounded(Body.size(body), fn -> JsonDoc.open(body) end) end
        with {:ok, doc} <- build_doc(view, kind, body, open), do: located(doc, path)
    end
  end

  defp located(doc, path) do
    case JsonDoc.locate(doc, path) do
      {:ok, {start, length}} -> {:ok, {doc, start, length}}
      :error -> :missing
    end
  end

  # The located value's text was validated with the body; a failure here
  # is a bug in the walk, said out loud.
  defp decode_value(text) do
    case JsonPath.decode(text) do
      {:ok, value} ->
        {:ok, value}

      {:error, error} ->
        Logger.error("A JSON path read located a value that does not decode: #{inspect(error)}")
        {:error, "the body could not be read for the JSON path"}
    end
  end

  defp claim_read(size) do
    case Host.claim_held_bytes(size, @json_read_factor) do
      {:ok, claim} -> {:ok, claim}
      {:error, kind, message} -> {:error, {:claim_refused, kind, message}}
    end
  end

  defp within_body_limit(size, kind, %{limits: %{body_bytes: %{} = limits}}) do
    case Map.get(limits, kind) do
      limit when is_integer(limit) and size > limit ->
        {:error,
         "the body is #{size} bytes, over the exchange's body limit of " <>
           "#{limit} bytes a JSON path reads within"}

      _within ->
        :ok
    end
  end

  defp within_body_limit(_size, _kind, _view), do: :ok

  # `fun` run in a process of its own under the step heap limit for
  # `size` bytes.
  defp bounded(size, fun) do
    case run_bounded(size, fun) do
      {:ok, result} ->
        result

      {:killed, mib} ->
        Logger.warning(
          "A JSON path read of a #{size}-byte value passed its memory limit of #{mib} MiB"
        )

        {:error, "the JSON path read was stopped at its memory limit of #{mib} MiB"}

      {:down, reason} ->
        Logger.error(
          "A JSON path read of a #{size}-byte value failed: #{inspect(reason, limit: 10)}"
        )

        {:error, "the body could not be read for the JSON path"}
    end
  end

  # `{:ok, fun.()}`, `{:killed, mib}` at the heap limit, or `{:down, reason}`.
  #
  # The process starts with a heap of `@bounded_min_heap_words`: one that
  # scans a body (an index build, `JsonDoc.open/2`, whose `:json`
  # validation makes a sub-binary of every string) collected about 1,500
  # times on 8 MiB of records at the default 233 words, each collection
  # four trace messages to the one `HeapPeak.Collector` every metered
  # step calls; at 16 such builds at once its queue reached thousands and
  # those calls waited milliseconds. At 32,768 words (256 KiB) it
  # collected about 360 times.
  defp run_bounded(size, fun) do
    parent = self()
    ref = make_ref()
    words = StepHeap.max_words(size)
    meter = HeapPeak.start()

    {pid, monitor} =
      spawn_opt_monitor(words, fn ->
        HeapPeak.watch(meter, self())

        Process.flag(:max_heap_size, %{
          size: words,
          kill: true,
          error_logger: false,
          include_shared_binaries: true
        })

        result = fun.()
        HeapPeak.done(meter)
        send(parent, {ref, result})
      end)

    awaited = await_read(ref, pid, monitor, words)
    HeapPeak.note(HeapPeak.stop(meter), words * :erlang.system_info(:wordsize))
    awaited
  end

  @bounded_min_heap_words 32_768

  # Never above a thirty-second of the process's limit: the heap grows in
  # steps from its start and a collection copies into a second one, so a
  # larger start holds more garbage at its peak and passes a limit a read
  # fits under (at a 200,000-word limit a 16,384-word start stopped the
  # index build of a 1.6 MB body that 8,192 did not). The 16M-word floor
  # leaves the start at 32,768 in production.
  defp spawn_opt_monitor(limit_words, fun) do
    min_heap = min(@bounded_min_heap_words, div(limit_words, 32))
    :erlang.spawn_opt(fun, [:monitor, {:min_heap_size, min_heap}])
  end

  defp await_read(ref, pid, monitor, words) do
    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        {:ok, result}

      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        bytes = words * :erlang.system_info(:wordsize)
        # Killed past its limit: the trace ends a collection before.
        HeapPeak.note(bytes, bytes)
        {:killed, div(bytes, 1_048_576)}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:down, reason}
    end
  end

  @doc """
  The document of the body `kind` to edit: the one the view carries for
  this very body, or one built here (noted as `read/2` notes it, a body
  that is not JSON as such). An empty body is an empty object, so a field
  written to it is the first key of a new one. A body in memory is edited
  there; a body held in a file is edited over it and never read whole
  (`JsonDoc`'s pieces), its document built, when the view carries none,
  in a process of its own under the heap limit for the file's size, as a
  path read builds it; a document a step already edited (the view's body,
  `JsonDoc.body/1`) is edited on. A plugin that edits a body through
  `JsonDoc` itself starts here, and hands the result to `edited/3`.
  """
  @spec doc_to_edit(view(), :request_body | :response_body, term()) ::
          {:ok, JsonDoc.t()} | {:error, String.t()}
  def doc_to_edit(_view, _kind, %JsonDoc{} = doc), do: {:ok, doc}

  def doc_to_edit(view, kind, {:file, _path, size} = body) do
    case doc_for(view, kind, body) do
      %JsonDoc{} = doc ->
        {:ok, doc}

      {:not_json, _source} ->
        not_json()

      nil when size == 0 ->
        JsonDoc.open("{}")

      nil ->
        build_doc(view, kind, body, fn -> bounded(size, fn -> JsonDoc.open(body) end) end)
    end
  end

  def doc_to_edit(view, kind, body) do
    text = as_binary(body)

    case kept_doc(view, kind, body) do
      %JsonDoc{} = doc ->
        {:ok, doc}

      {:not_json, _source} ->
        not_json()

      nil when text == "" ->
        JsonDoc.open("{}")

      nil ->
        case JsonDoc.open(text) do
          {:ok, doc} ->
            {:ok, doc}

          {:error, :not_json} ->
            note_built(view, kind, JsonDoc.not_json(body))
            not_json()
        end
    end
  end

  @doc """
  The document the view carries for this very `body` of `kind`, its text
  in memory, or the verdict that the body is not JSON; nil when it
  carries neither. Builds nothing: a plugin that edits a body through
  `JsonDoc` in a way of its own starts from this, opening the body
  itself when it is nil, and notes what it made (`note_doc/3`).
  """
  @spec kept_doc(view(), :request_body | :response_body, term()) :: JsonDoc.verdict() | nil
  def kept_doc(view, kind, body) do
    case doc_for(view, kind, body) do
      %JsonDoc{} = doc -> JsonDoc.in_memory(doc, as_binary(body))
      other -> other
    end
  end

  @doc """
  Notes a document (or a not-JSON verdict) for the body `kind`, for the
  host to keep with the body the step leaves (`JsonDoc.note_built/2`):
  only in a view the host built, and not where the pipeline turned the
  body's index off. The host keeps it only if it reads that body.
  """
  @spec note_doc(view(), :request_body | :response_body, JsonDoc.verdict()) :: :ok
  def note_doc(view, kind, doc), do: note_built(view, kind, doc)

  @doc """
  The view with the body `kind` set to an edited document's body
  (`JsonDoc.body/1`: its text, or for a body edited over its file the
  document itself, which the host writes out after the step), the
  document beside it for the step's next read and noted for the host to
  keep with the new body; where the pipeline turned the body's index off,
  no document is kept for it at all.
  """
  @spec edited(view(), :request_body | :response_body, JsonDoc.t()) :: view()
  def edited(view, kind, %JsonDoc{} = doc) do
    note_built(view, kind, doc)
    view = Map.put(view, kind, JsonDoc.body(doc))

    case view do
      %{json_index: %{^kind => :off}} -> Map.put(view, :json_docs, Map.delete(docs(view), kind))
      _keep -> Map.put(view, :json_docs, Map.put(docs(view), kind, doc))
    end
  end

  # The runner puts the tenant's cap in the view it writes into
  # (`Runner.with_limits/2`); a view without one has the floor.
  defp var_bytes(%{limits: %{var_bytes: bytes}}) when is_integer(bytes), do: bytes
  defp var_bytes(_view), do: @max_var_bytes

  defp check_outer(vars, encoded, max_bytes) do
    case check_var(vars, @outer_key, encoded, max_bytes) do
      :ok ->
        :ok

      {:error, _message} when byte_size(encoded) > max_bytes ->
        {:error,
         "the outer pipeline parameters written would hold #{byte_size(encoded)} bytes, over " <>
           "#{max_bytes}"}

      error ->
        error
    end
  end

  defp unset_context(context, name) do
    if Map.has_key?(context, name),
      do: {:error, "context #{name} is already set: context is written once"},
      else: :ok
  end

  defp declared_context(view, name) do
    case Map.get(Map.get(view, :context_types) || %{}, name) do
      nil -> {:error, "context #{name} is not declared by this pipeline"}
      type -> {:ok, type}
    end
  end

  defp converted_context(name, value, type) do
    case ValueType.convert(value, type) do
      {:ok, converted} -> {:ok, converted}
      :error -> {:error, "context #{name} must be a #{type}"}
    end
  end

  defp context_size(name, encoded, max_bytes) do
    if byte_size(encoded) > max_bytes,
      do: {:error, "context #{name} would hold #{byte_size(encoded)} bytes, over #{max_bytes}"},
      else: :ok
  end

  defp check_var(vars, name, encoded, max_bytes) do
    cond do
      byte_size(encoded) > max_bytes ->
        {:error, "variable #{name} would hold #{byte_size(encoded)} bytes, over #{max_bytes}"}

      not Map.has_key?(vars, name) and map_size(vars) >= @max_vars ->
        {:error, "a pipeline holds at most #{@max_vars} variables"}

      true ->
        :ok
    end
  end

  defp head(view, :request_headers), do: view.request
  defp head(view, :response_headers), do: view.response

  defp head_for_write(view, kind) do
    head = if kind == :query, do: view.request, else: head(view, kind)

    case head do
      nil -> {:error, "the #{side_word(kind)} is not available"}
      head -> {:ok, Map.put_new(head, :headers, %{})}
    end
  end

  defp put_head(view, :request_headers, head), do: %{view | request: head}
  defp put_head(view, :response_headers, head), do: %{view | response: head}

  defp side_word(kind) when kind in [:query, :request_headers], do: "request"
  defp side_word(:response_headers), do: "response"

  # A header that is there keeps its spelling and its value's shape (a list
  # for a Response's headers); a new one is stored as the step spelled it,
  # the index following.
  defp put_header(head, %{name: name} = location, text) do
    headers = head.headers || %{}
    wanted = wanted(location)
    key = key_of(head, wanted)

    case Map.fetch(headers, key) do
      {:ok, old} ->
        list? = is_struct(head) or is_list(old)
        %{head | headers: Map.put(headers, key, if(list?, do: [text], else: text))}

      :error ->
        head = %{
          head
          | headers: Map.put(headers, name, if(is_struct(head), do: [text], else: text))
        }

        index_name(head, wanted, name)
    end
  end

  # An indexed head has one spelling of a name; one nobody indexed may have
  # several, each dropped.
  defp remove_header(head, wanted) do
    headers = head.headers || %{}

    case names(head) do
      nil ->
        %{
          head
          | headers: Map.reject(headers, fn {key, _value} -> lower(to_string(key)) == wanted end)
        }

      _names ->
        forget_name(%{head | headers: Map.delete(headers, key_of(head, wanted))}, wanted)
    end
  end

  # Only an indexed head keeps an index.
  defp index_name(head, wanted, name) do
    case names(head) do
      nil -> head
      _names when name == wanted -> head
      names -> put_names(head, Map.put(names, wanted, name))
    end
  end

  defp forget_name(head, wanted) do
    case names(head) do
      %{^wanted => _key} = names -> put_names(head, Map.delete(names, wanted))
      _other -> head
    end
  end

  # The parameter is replaced where it first stands, its other occurrences
  # dropped, the rest of the query left as it was sent; a new one is
  # appended. The URL follows, as a Rewrite query change does.
  defp put_query(request, name, text) do
    pair = URI.encode_www_form(name) <> "=" <> URI.encode_www_form(text)

    {pairs, found?} =
      request
      |> query_string()
      |> String.split("&", trim: true)
      |> Enum.flat_map_reduce(false, fn raw, found? ->
        cond do
          pair_name(raw) != name -> {[raw], found?}
          found? -> {[], true}
          true -> {[pair], true}
        end
      end)

    put_query_string(request, Enum.join(if(found?, do: pairs, else: pairs ++ [pair]), "&"))
  end

  # The query string, and the URL following it (an empty query drops the
  # URL's `?`).
  defp put_query_string(request, query) do
    request = Map.put(request, :query_string, query)

    case Map.get(request, :url) do
      url when is_binary(url) ->
        Map.put(request, :url, with_query(url, query))

      _none ->
        request
    end
  end

  # The URL with `query` in place of its own, its fragment kept: the text
  # before the `?` (or the `#`) as it stands, without parsing it again.
  defp with_query(url, query) do
    {before_fragment, fragment} =
      case :binary.split(url, "#") do
        [before, fragment] -> {before, "#" <> fragment}
        [before] -> {before, ""}
      end

    [base | _query] = :binary.split(before_fragment, "?")
    base <> query_suffix(query) <> fragment
  end

  # One more value of a header that is there: one more line where the head
  # keeps the header as a list (a Response's headers, or a header sent
  # more than once), else joined to the value with ", " (RFC 9110 §5.3),
  # or "; " for `Cookie` (RFC 9113 §8.2.3), except `Set-Cookie`, which is
  # never joined (RFC 6265 §3).
  defp append_header(head, location, text) do
    headers = head.headers || %{}
    wanted = wanted(location)
    key = key_of(head, wanted)

    value =
      case Map.fetch!(headers, key) do
        values when is_list(values) -> values ++ [text]
        value when wanted == "set-cookie" -> [value, text]
        value -> value <> separator(wanted) <> text
      end

    %{head | headers: Map.put(headers, key, value)}
  end

  ## The URL

  defp url_request(view) do
    case view.request do
      nil -> {:error, "the request is not available"}
      request -> {:ok, request}
    end
  end

  # A part sets the request's own field; the whole URL sets all five. The
  # host is kept bare and its port on `:port`, so the forwarder, which lets a
  # port on `:host` win over `:port`, reads one port.
  defp put_url("scheme", value, request) do
    case value do
      scheme when scheme in @schemes -> {:ok, Map.put(request, :scheme, scheme)}
      other -> {:error, "a scheme is http or https, not #{inspect(other)}"}
    end
  end

  defp put_url("host", value, request) do
    with {:ok, text} <- url_text(value),
         {:ok, host, port} <- authority(text) do
      request = Map.put(request, :host, host)
      {:ok, if(port, do: Map.put(request, :port, port), else: request)}
    end
  end

  defp put_url("port", value, request) do
    with {:ok, port} <- port_value(value), do: {:ok, Map.put(request, :port, port)}
  end

  defp put_url("path", value, request) do
    with {:ok, path} <- url_text(value) do
      if String.starts_with?(path, "/"),
        do: {:ok, Map.put(request, :path, path)},
        else: {:error, "a path starts with /, not #{inspect(path)}"}
    end
  end

  defp put_url("query", value, request) do
    with {:ok, query} <- url_text(value) do
      query = String.trim_leading(query, "?")
      {:ok, Map.put(request, :query_string, query)}
    end
  end

  defp put_url(nil, value, request) do
    with {:ok, text} <- url_text(value),
         %URI{scheme: scheme, host: host} = uri when scheme in @schemes and host not in [nil, ""] <-
           URI.parse(text),
         nil <- uri.userinfo && {:error, "a URL to send to carries no user information"} do
      port = if uri.port == default_port(scheme), do: nil, else: uri.port

      {:ok,
       Map.merge(request, %{
         scheme: scheme,
         host: host,
         port: port,
         path: if(uri.path in [nil, ""], do: "/", else: uri.path),
         query_string: uri.query || ""
       })}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, "#{inspect(value)} is not an absolute http or https URL with a host"}
    end
  end

  defp put_url(part, _value, _request),
    do: {:error, "the URL has no part #{inspect(part)} (one of #{Enum.join(@url_parts, ", ")})"}

  defp url_text(value) when is_binary(value) and value != "" do
    if control?(value, true),
      do: {:error, "#{inspect(value)} carries a space or a control character"},
      else: {:ok, value}
  end

  defp url_text(value), do: {:error, "#{inspect(value)} is not a non-empty string"}

  # `name`, `name:port`, `[v6]` or `[v6]:port`; no user information.
  defp authority(text) do
    cond do
      String.contains?(text, ["@", "/", "?", "#"]) ->
        {:error, "a host is a name and an optional port, not #{inspect(text)}"}

      parts = host_and_port(text) ->
        with_port(elem(parts, 0), elem(parts, 1))

      true ->
        {:error, "#{inspect(text)} is not a host"}
    end
  end

  # `{host, port | nil}` of `[v6]`, `[v6]:port`, `name` or `name:port`, the
  # port digits; nil for anything else.
  defp host_and_port("[" <> rest) do
    with [address, tail] <- :binary.split(rest, "]"),
         true <- address != "" and v6_text?(address),
         {:ok, port} <- port_tail(tail) do
      {"[" <> address <> "]", port}
    else
      _other -> nil
    end
  end

  defp host_and_port(text) do
    case :binary.split(text, ":", [:global]) do
      [name] -> if(plain_name?(name), do: {name, nil})
      [name, port] -> if(plain_name?(name) and digits?(port), do: {name, port})
      _other -> nil
    end
  end

  defp port_tail(""), do: {:ok, nil}
  defp port_tail(":" <> digits), do: if(digits?(digits), do: {:ok, digits}, else: :error)
  defp port_tail(_other), do: :error

  defp v6_text?(text),
    do:
      for(<<c <- text>>,
        reduce: true,
        do: (ok -> ok and (c in ?0..?9 or c in ?a..?f or c in ?A..?F or c in [?:, ?.]))
      )

  defp plain_name?(""), do: false
  defp plain_name?(name), do: :binary.match(name, ["[", "]"]) == :nomatch

  defp with_port(host, nil), do: {:ok, host, nil}
  defp with_port(host, ""), do: {:ok, host, nil}

  defp with_port(host, port) do
    with {:ok, port} <- port_value(port), do: {:ok, host, port}
  end

  defp port_value(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}

  defp port_value(port) when is_binary(port) do
    case Integer.parse(port) do
      {number, ""} -> port_value(number)
      _other -> {:error, "a port is a number of 1..65535, not #{inspect(port)}"}
    end
  end

  defp port_value(port), do: {:error, "a port is a number of 1..65535, not #{inspect(port)}"}

  # The request's five fields as they read now, written back, and `:url`
  # built from them: the port only when it is not the scheme's default, an
  # IPv6 host in brackets.
  defp rebuild_url(request) do
    part = fn name ->
      case request_line(%{in: :url, name: name}, request) do
        {:ok, value} -> value
        :missing -> nil
      end
    end

    scheme = part.("scheme") || "http"
    host = bracketed(part.("host") || "")
    port = Map.get(request, :port) || bare_port(Map.get(request, :host))
    path = part.("path") || "/"
    query = part.("query") || ""
    url = scheme <> "://" <> host <> port_suffix(port, scheme) <> path <> query_suffix(query)

    Map.merge(request, %{
      scheme: scheme,
      host: host,
      port: port,
      path: path,
      query_string: query,
      url: url
    })
  end

  # An IPv6 address keeps its brackets on `:host`, as the forwarder reads it.
  defp bracketed(host), do: if(String.contains?(host, ":"), do: "[#{host}]", else: host)

  defp port_suffix(nil, _scheme), do: ""

  defp port_suffix(port, scheme),
    do: if(port == default_port(scheme), do: "", else: ":#{port}")

  # The two schemes a URL write takes (`@schemes`), without a config read.
  defp default_port("http"), do: 80
  defp default_port("https"), do: 443
  defp default_port(scheme), do: URI.default_port(scheme)

  defp query_suffix(""), do: ""
  defp query_suffix(query), do: "?" <> query

  defp bare_port(host) when is_binary(host) do
    case Regex.run(~r/^(?:\[[^\]]*\]|[^:\[\]]+):(\d+)$/, host) do
      [_whole, digits] -> String.to_integer(digits)
      nil -> nil
    end
  end

  defp bare_port(_host), do: nil

  # The forwarder frames the body it sends itself.
  # `wanted`: the name in lower case.
  defp check_not_framing(name, wanted) do
    if wanted in @framing_headers,
      do: {:error, "#{name} frames the body and is set by the proxy"},
      else: :ok
  end

  # A header value is one line: no CR, LF, NUL or other control character
  # but a tab.
  defp check_header_value(text) do
    if control?(text, false),
      do: {:error, "a header value cannot hold a line break or a control character"},
      else: :ok
  end

  defp text(value) when is_binary(value), do: {:ok, value}
  defp text(value), do: encode(value)

  defp encode(value) do
    case JsonPath.encode(value) do
      {:ok, text} -> {:ok, text}
      {:error, error} -> {:error, "the value is not JSON (#{Exception.message(error)})"}
    end
  end

  # `String.downcase/1`, with a name that holds neither an ASCII capital
  # nor a byte past 127 (nearly every header name) handed back as it is.
  defp lower(text) do
    if plain_lower?(text), do: text, else: String.downcase(text)
  end

  defguardp plain_lower_byte(c) when c < ?A or (c > ?Z and c < 128)

  defp plain_lower?(<<a, b, c, d, rest::binary>>)
       when plain_lower_byte(a) and plain_lower_byte(b) and plain_lower_byte(c) and
              plain_lower_byte(d),
       do: plain_lower?(rest)

  defp plain_lower?(<<c, rest::binary>>) when plain_lower_byte(c), do: plain_lower?(rest)
  defp plain_lower?(<<>>), do: true
  defp plain_lower?(_other), do: false

  # Whether `text` holds a control character (0x00..0x1F, 0x7F): a URL part
  # holds no space either (`space?`), a header value holds a tab.
  defp control?(<<c, _rest::binary>>, _space?) when c < 0x09 or c in 0x0A..0x1F or c == 0x7F,
    do: true

  defp control?(<<?\t, _rest::binary>>, true), do: true
  defp control?(<<?\s, _rest::binary>>, true), do: true
  defp control?(<<_c, rest::binary>>, space?), do: control?(rest, space?)
  defp control?(<<>>, _space?), do: false

  defp digits?(""), do: false
  defp digits?(text), do: for(<<c <- text>>, reduce: true, do: (ok -> ok and c in ?0..?9))
end
