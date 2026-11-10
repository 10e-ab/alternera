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
      without regard to case, or, without a name, all of them;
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
      rewrite included, read only: without a `name` the whole URL, with
      one a part of it, `scheme`, `host` (the name alone, never with a
      port), `port` (an integer), `path` or
      `query` (the query string, without its `?`; missing when empty);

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

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.JsonPath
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
  # The kinds no step writes: the request line is written by the URL
  # writes still to come, never through these.
  @read_only [:error, :steps, :path, :input, :url, :method, :upstream]
  @url_parts ~w(scheme host port path query)

  @framing_headers ["content-length", "transfer-encoding"]
  @max_name_bytes 256
  @var_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @max_vars 64
  @max_var_bytes 65_536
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
          %{in: :query | :request_headers | :response_headers, name: String.t() | nil}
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
      do: {:ok, %{in: kind, name: name}},
      else: {:error, "#{inspect(name)} is not a valid header name"}
  end

  defp check_name(:query, name), do: {:ok, %{in: :query, name: name}}

  # RFC 9110 `token`, the rule `Proxy.Streaming.H1Grammar.token?/1` holds for
  # the proxy, which this package cannot call; a test keeps the two equal.
  defp header_name?(name) when is_binary(name) and name != "",
    do: name |> :binary.bin_to_list() |> Enum.all?(&tchar?/1)

  defp header_name?(_name), do: false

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
  which is sent only when the request side ends (`Plugin.follows?/1`).
  Nil, nothing written, counts.
  """
  @spec answer_write?(t() | nil) :: boolean()
  def answer_write?(nil), do: true

  def answer_write?(%{in: kind})
      when kind in [:vars, :response_body, :response_status, :response_headers],
      do: true

  def answer_write?(_location), do: false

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
    %{key: key, type: :map, required: required, description: description <> " " <> schema_note()}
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
  into a body that is not JSON).
  """
  @spec read(t(), view()) :: {:ok, term()} | :missing | {:error, String.t()}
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

  def read(%{in: kind, name: name}, view) when kind in [:request_headers, :response_headers] do
    case head(view, kind) do
      nil -> {:error, "the #{side_word(kind)} is not available"}
      head -> head |> Map.get(:headers) |> header_values(name) |> joined()
    end
  end

  # A body held in a file is in a view only for a step that takes handles
  # (`body_handles?/1`, the Request step): whole, it is handed back as it
  # is, for the step to send from the file; by a path it is read into
  # memory, at most `Host.in_memory_hold_max_bytes/0`.
  def read(%{in: kind, path: path} = location, view) when kind in @bodies do
    case Map.get(view, kind) do
      nil -> {:error, "the #{describe(%{location | path: nil})} is not held"}
      {:file, _path, _size} = body when path == nil -> {:ok, body}
      body when path == nil -> {:ok, as_binary(body)}
      body -> with :ok <- readable(body), do: read_path(as_binary(body), path)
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
  defp bare_host(host) when is_binary(host) do
    case Regex.run(~r/^\[([^\]]+)\](?::\d+)?$/, host) do
      [_whole, address] -> address
      nil -> Regex.replace(~r/^([^:]+):\d+$/, host, "\\1")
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
  A head's headers as one map: names in lower case, a header sent more
  than once (or under several spellings) as its values joined with `", "`,
  as `read/2` reads one.
  """
  @spec headers(map() | nil) :: %{String.t() => String.t()}
  def headers(nil), do: %{}

  def headers(head) do
    (Map.get(head, :headers) || %{})
    |> Enum.reduce(%{}, fn {name, value}, acc ->
      Map.update(
        acc,
        String.downcase(to_string(name)),
        List.wrap(value),
        &(&1 ++ List.wrap(value))
      )
    end)
    |> Map.new(fn {name, values} -> {name, Enum.map_join(values, ", ", &to_string/1)} end)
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

  defp joined([]), do: :missing
  defp joined(values), do: {:ok, Enum.join(values, ", ")}

  defp header_values(nil, _name), do: []

  defp header_values(headers, name) do
    wanted = String.downcase(name)

    Enum.flat_map(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == wanted, do: List.wrap(value), else: []
    end)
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

  defp query_values(query, name) do
    for pair <- String.split(query, "&", trim: true),
        {^name, value} <- [split_pair(pair)],
        do: value
  end

  defp split_pair(pair) do
    case String.split(pair, "=", parts: 2) do
      [key, value] -> {decode_component(key), decode_component(value)}
      [key] -> {decode_component(key), ""}
    end
  end

  defp decode_component(text) do
    URI.decode_www_form(text)
  rescue
    ArgumentError -> text
  end

  ## Writing

  @doc """
  Writes `value` to a location: `{:ok, view}` with the view changed, or
  `{:error, reason}` (a body that is not held or not JSON, a header value
  with a line break, a variable over its limits). `nil` is not a value:
  the caller leaves the location as it is. `:remove` is not a value
  either: written to a named request or response header it removes the
  header, every spelling of it, and is refused anywhere else.
  """
  @spec write(t(), term(), view()) :: {:ok, view()} | {:error, String.t()}
  def write(_location, nil, _view), do: {:error, "no value to write"}

  def write(%{in: kind, name: name}, :remove, view)
      when kind in [:request_headers, :response_headers] and is_binary(name) do
    with :ok <- check_not_framing(name),
         {:ok, head} <- head_for_write(view, kind) do
      wanted = String.downcase(name)

      headers =
        Map.reject(head.headers || %{}, &(String.downcase(to_string(elem(&1, 0))) == wanted))

      {:ok, put_head(view, kind, %{head | headers: headers})}
    end
  end

  def write(location, :remove, _view),
    do: {:error, "only a named header can be removed, not the #{describe(location)}"}

  def write(%{in: kind} = location, _value, _view) when kind in @read_only,
    do: {:error, "the #{describe(location)} is read only"}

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

  def write(%{in: kind, name: name}, value, view)
      when kind in [:request_headers, :response_headers] do
    with :ok <- check_not_framing(name),
         {:ok, head} <- head_for_write(view, kind),
         {:ok, text} <- text(value),
         :ok <- check_header_value(text) do
      head = %{head | headers: put_header(head, name, text)}
      {:ok, put_head(view, kind, head)}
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

  def write(%{in: kind, path: path} = location, value, view) when kind in @bodies do
    with {:ok, body} <- held(view, location),
         {:ok, json} <- body_json(as_binary(body)),
         {:ok, json} <- JsonPath.put(json, path, value),
         {:ok, text} <- encode(json) do
      {:ok, Map.put(view, kind, text)}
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
  defp body_value(value), do: text(value)

  # A body in a view is a binary, or a `Plugin.Body` handle where the
  # runner has not read it for the step (`Pipelines.Runner`).
  defp as_binary(body) when is_binary(body), do: body
  defp as_binary(body), do: Body.read(body)

  # Whether a body may be read whole into memory for a path: a file is,
  # up to `Host.in_memory_hold_max_bytes/0`, judged from its handle.
  defp readable({:file, _path, size}) do
    max = Host.in_memory_hold_max_bytes()

    if size <= max,
      do: :ok,
      else:
        {:error,
         "the body is #{mib_up(size)} MiB; a JSON path reads at most #{div(max, 1_048_576)} MiB"}
  end

  defp readable(_body), do: :ok

  # Rounded up, so a body just over the limit never reads as the limit.
  defp mib_up(bytes), do: div(bytes + 1_048_575, 1_048_576)

  # An empty body takes a field as the first key of a new object.
  defp body_json(""), do: {:ok, %Jason.OrderedObject{values: []}}

  defp body_json(body) do
    case JsonPath.decode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, "the body is not JSON"}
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
  # for a Response's headers); several spellings of it become the first.
  defp put_header(head, name, text) do
    headers = head.headers || %{}
    wanted = String.downcase(name)
    existing = for {key, _value} <- headers, String.downcase(to_string(key)) == wanted, do: key

    list? =
      is_struct(head) or
        Enum.any?(existing, &is_list(Map.fetch!(headers, &1)))

    headers
    |> Map.drop(existing)
    |> Map.put(List.first(existing) || name, if(list?, do: [text], else: text))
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
        case split_pair(raw) do
          {^name, _value} when found? -> {[], true}
          {^name, _value} -> {[pair], true}
          _other -> {[raw], found?}
        end
      end)

    query = Enum.join(if(found?, do: pairs, else: pairs ++ [pair]), "&")
    request = Map.put(request, :query_string, query)

    case Map.get(request, :url) do
      url when is_binary(url) ->
        uri = URI.parse(url)
        Map.put(request, :url, URI.to_string(%{uri | query: query}))

      _none ->
        request
    end
  end

  # The forwarder frames the body it sends itself.
  defp check_not_framing(name) do
    if String.downcase(name) in @framing_headers,
      do: {:error, "#{name} frames the body and is set by the proxy"},
      else: :ok
  end

  # A header value is one line: no CR, LF, NUL or other control character
  # but a tab.
  defp check_header_value(text) do
    if String.match?(text, ~r/[\x00-\x08\x0A-\x1F\x7F]/),
      do: {:error, "a header value cannot hold a line break or a control character"},
      else: :ok
  end

  defp text(value) when is_binary(value), do: {:ok, value}
  defp text(value), do: encode(value)

  defp encode(value) do
    case Jason.encode(value) do
      {:ok, text} -> {:ok, text}
      {:error, error} -> {:error, "the value is not JSON (#{Exception.message(error)})"}
    end
  end
end
