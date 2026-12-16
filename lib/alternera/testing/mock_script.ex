defmodule Alternera.Testing.MockScript do
  @moduledoc """
  Runs a mock's `response_script` on each serve, so a mock can answer with
  something of the request in it (an id from the path, a field of the
  body, the time) instead of the same bytes every time.

  The script is a Script step's Lua (`Plugins.Script.Lua`), run in the
  same sandbox with the same limits (`Plugins.Script.Sandbox`, 10 s and the
  heap limit) and the same state cache, keyed by the source's hash. It
  reads:

    * `req`, the request the mock answers: `method`, `path`, `query`,
      `headers` (lower-case names), `body`, `content_type`, `client_ip`,
      `request_id` and `timestamp` (Unix seconds). `body` is the decoded
      request body: a codec reads it before serving a mock whose script
      reads `req.body` (`reads_request_body?/1`), up to the tenant's
      `body_match_max_bytes`. A body it did not read (over that cap, a
      coding it cannot decode, an H2 body without a `content-length`) is
      nil, and the metadata says `response_script_request_body: :unread`;
      a request without a body has `""`;
    * `res`, the stored response: `status`, `headers`, `content_type`
      and `body`. An inline body is the binary already held; a file-backed
      one is read off disk only when the script reads `res.body`
      (`Script.Reads`) and is at most
      `Settings.Defaults.body_inspect_max_bytes_ceiling/0`, else nil;
    * `store.get` and `store.list`, as a pipeline's script reads them,
      but never of a store marked secret, and no write (`store.put`,
      `update`, `delete`): each fails the script with `store_refused`
      (`Script.StoreApi.put_access/2`), since a test admin writes the
      script and the stores are the tenant admin's pipelines'; and
      `tenant.var` / `tenant.secret` (a reference, never the value), as a
      pipeline's script does; `vars`, `steps` and `input` are empty.

  What it returns is the response (`Script.Lua`'s `:response` mode):

    * a string is the body, byte for byte, with an optional second value
      for the `Content-Type`;
    * a table is the response, `{ status = 201, headers = {…}, body = "…",
      delay = 250 }`, each field optional: a missing one keeps the stored
      status, headers, body or Response Delay. `status` is an integer of
      200..599 (a 1xx is not a final answer); `headers` a table of
      names to strings, set over the stored
      ones (a `Content-Type` there wins); `body` a string, never a table,
      which would read the same as a response table; `delay` milliseconds
      of 0..60000, slept by `TestExecutor` once the answer is built;
    * nothing (or nil) sends the stored response.

  A body that is what `json.encode` or `xml.encode` returned gets
  `application/json` or `application/xml`, unless the stored type is
  already of that kind. `outputs`, a pipeline step's way to hand values
  on, is refused: a mock has nothing to hand them to.

  A script that fails answers instead of the stored response: `fail(…)`
  with the status and message it gave, anything else (an error, the time
  or memory limit, a result it cannot send) with `500` and a plain text
  message naming what went wrong. Each is logged with the tenant and the
  mock, never the body.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.HttpUtils
  alias Alternera.MediaType
  alias Alternera.Pipelines.PathParams
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.Settings
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Settings.Defaults
  alias Jason.OrderedObject

  # Headers the codec frames itself: a script cannot set them.
  @framing_headers ~w(content-length transfer-encoding connection)

  @type response :: %{
          required(:status_code) => pos_integer(),
          required(:headers) => map(),
          required(:body) => term(),
          optional(atom()) => term()
        }

  @doc "Whether `test` has a script to run when it is served."
  @spec scripted?(map()) :: boolean()
  def scripted?(test), do: script(test) != nil

  @doc """
  Whether `test`'s script reads `req.body`, so a codec reads the request
  body before serving it. A compiled mock bakes the answer
  (`response_script_reads_body`, by `script_reads_request_body?/1`); a
  test without it, an Ash record or a module compiled before the key, is
  analysed here.
  """
  @spec reads_request_body?(map()) :: boolean()
  def reads_request_body?(test) do
    case script(test) do
      nil ->
        false

      source ->
        case Map.fetch(test, :response_script_reads_body) do
          {:ok, reads?} when is_boolean(reads?) -> reads?
          _none -> script_reads_request_body?(source)
        end
    end
  end

  @doc """
  Whether the script `source` reads `req.body` (`Script.Reads`: a script
  that passes `req` on where the analysis cannot follow reads it too).
  """
  @spec script_reads_request_body?(String.t() | nil) :: boolean()
  def script_reads_request_body?(source) when is_binary(source),
    do: String.trim(source) != "" and Reads.reads_body?(Reads.analyse(source), "req")

  def script_reads_request_body?(_none), do: false

  @doc """
  Applies `test`'s response script to `response`, the stored response
  `TestExecutor` built, for `request`. Without a script the response comes
  back as it was. The metadata gets `response_script: :ok | :skipped |
  :failed` so the recorded exchange can tell a scripted answer apart.
  `opts` goes to `Sandbox.run/4` (tests pass small limits), except
  `dry_run: true`, which the editor's preview passes (a mock script
  writes no store in any case).
  """
  @spec apply(response(), map(), map(), String.t() | nil, keyword()) :: response()
  def apply(response, test, request, tenant_id, opts \\ []) do
    case script(test) do
      nil -> response
      source -> run(response, source, test, request, tenant_id, opts)
    end
  end

  defp script(test) do
    case Map.get(test, :response_script) do
      source when is_binary(source) -> if String.trim(source) == "", do: nil, else: source
      _none -> nil
    end
  end

  defp run(response, source, test, request, tenant_id, opts) do
    {dry_run?, limits} = Keyword.pop(opts, :dry_run, false)
    env = env(response, source, test, request, tenant_id, dry_run?)
    limits = Keyword.put_new(limits, :tenant_id, tenant_id)

    started = System.monotonic_time(:microsecond)
    result = Sandbox.run(source, Settings.hash(source), env, limits)
    elapsed_us = System.monotonic_time(:microsecond) - started

    response = note_unread_body(response, env.req, test, tenant_id)

    case settle(response, result) do
      {:ok, outcome, response} ->
        put_meta(response, outcome, elapsed_us)

      {:error, status, message} ->
        Logger.warning(
          "[MockScript] Response script of mock #{Map.get(test, :id)} " <>
            "(tenant #{tenant_id}) failed: #{message}"
        )

        # The metadata, and with it the stored Response Delay, is kept on
        # purpose: a mock keeps its latency whether its script answers or
        # fails, as a slow upstream that errors would.
        response
        |> Map.merge(%{
          status_code: status,
          headers: %{"content-type" => "text/plain; charset=utf-8"},
          body: "Mock response script failed: #{message}\n"
        })
        |> put_meta(:failed, elapsed_us)
    end
  end

  # What the script reads.
  defp env(response, source, test, request, tenant_id, dry_run?) do
    res_body = res_body(response.body, source)
    headers = lowercase(response.headers)

    %{
      req: request_message(request, test),
      res: %{
        status: response.status_code,
        headers: headers,
        body: res_body,
        content_type: Map.get(headers, "content-type")
      },
      own: :res,
      mode: :response,
      vars: %{},
      steps: %{},
      input: %{},
      context: %{},
      error: nil,
      # Loaded per serve, so only for a script that names `tenant`.
      tenant_vars: if(Reads.tenant_vars?(source), do: TenantVars.scope(tenant_id, nil)),
      allow_secret?: true,
      # Read-only, and no store marked secret: a test admin writes this
      # script, below the tenant admin whose pipelines keep the stores, and
      # what it reads becomes a response the author is shown.
      store:
        if(is_binary(tenant_id),
          do: %{tenant_id: tenant_id, dry_run?: dry_run?, read_only?: true, secret_stores?: false}
        )
    }
  end

  defp request_message(request, test) do
    headers = lowercase(Map.get(request, :headers) || %{})

    message = %{
      headers: headers,
      query: query(request),
      body: request_body(request),
      content_type: Map.get(headers, "content-type"),
      path_params: path_params(test, request)
    }

    Enum.reduce(HttpUtils.request_facts(), message, fn fact, acc ->
      Map.put(acc, fact, HttpUtils.request_fact(fact, fact_source(request)))
    end)
  end

  # The values the mock's template path condition (`/orders/{id}`) matched,
  # by the matcher's own parser (`Pipelines.PathParams`): from the template
  # a compiled mock bakes, else from the conditions.
  defp path_params(test, request) do
    source =
      case Map.fetch(test, :path_template) do
        {:ok, template} -> %{path_template: template}
        :error -> %{conditions: Map.get(test, :conditions)}
      end

    PathParams.extract(source, Map.get(request, :path))
  end

  # The matcher's request has the method as the codec read it and the
  # path without the query; a fact reads them as strings.
  defp fact_source(request) do
    request
    |> Map.update(:method, nil, &(&1 && &1 |> to_string() |> String.upcase()))
    |> Map.update(:path, nil, &(&1 && to_string(&1)))
  end

  defp query(request) do
    case Map.get(request, :query_params) do
      %{} = params ->
        Map.new(params, fn {k, v} -> {to_string(k), query_value(v)} end)

      _none ->
        case Map.get(request, :query_string) do
          qs when is_binary(qs) and qs != "" -> URI.decode_query(qs)
          _none -> %{}
        end
    end
  end

  defp query_value([first | _rest]), do: to_string(first)
  defp query_value(value), do: to_string(value)

  # A request whose head declares a body the codec did not read
  # (`BodyMatch.unavailable/1`, its `:has_body` true and the placeholder
  # still empty) has a nil body; one without a body has "".
  defp request_body(request) do
    case Map.get(request, :body) do
      body when is_binary(body) and body != "" -> body
      _empty -> if unread_body?(request), do: nil, else: ""
    end
  end

  defp unread_body?(request),
    do: Map.get(request, :body_match) == :unavailable and Map.get(request, :has_body) == true

  # A script that reads `req.body` and got nil says so, in the metadata the
  # editor's preview shows and in the log: the body was over the cap or not
  # readable, and the script answered without it.
  defp note_unread_body(response, %{body: nil}, test, tenant_id) do
    if reads_request_body?(test) do
      Logger.info(
        "[MockScript] Response script of mock #{Map.get(test, :id)} (tenant #{tenant_id}) " <>
          "reads req.body, but the request body was not read (over body_match_max_bytes " <>
          "or not decodable): req.body is nil"
      )

      metadata =
        Map.put(Map.get(response, :metadata) || %{}, :response_script_request_body, :unread)

      Map.put(response, :metadata, metadata)
    else
      response
    end
  end

  defp note_unread_body(response, _req, _test, _tenant_id), do: response

  # An inline body is passed as it is: the binary is shared with the call
  # process, not copied. Only a file-backed body costs a read, so only then
  # is the source analysed (`Script.Reads`, a parse: about 0.6 ms for a
  # 23 KB script, too much to pay on every serve of every mock).
  defp res_body({:stream_file, _path, _size} = body, source) do
    if Reads.reads_body?(Reads.analyse(source), "res"), do: stored_body(body)
  end

  defp res_body(body, _source), do: stored_body(body)

  defp stored_body(body) when is_binary(body), do: body
  defp stored_body(nil), do: nil

  defp stored_body({:stream_file, path, size}) do
    if size <= Defaults.body_inspect_max_bytes_ceiling() do
      case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
        {:ok, bytes} ->
          bytes

        {:error, reason} ->
          Logger.error("[MockScript] Could not read mock body #{path}: #{inspect(reason)}")
          nil
      end
    end
  end

  defp stored_body(_other), do: nil

  defp lowercase(headers) when is_map(headers),
    do:
      Map.new(headers, fn {k, v} -> {k |> to_string() |> String.downcase(), header_value(v)} end)

  defp lowercase(headers) when is_list(headers), do: headers |> Map.new() |> lowercase()

  defp header_value(values) when is_list(values), do: Enum.map_join(values, ", ", &to_string/1)
  defp header_value(value), do: to_string(value)

  # `outputs` is a pipeline step's way to hand values on; a mock has
  # nothing to hand them to, and its status and headers come back in the
  # returned table instead.
  # A mock's script reads no store marked secret (`env/6`'s store access
  # refuses it); should a run still say it read one, its answer is refused
  # rather than served and shown.
  defp settle(_response, {:secret_read, _result}),
    do: {:error, 500, "a mock script may not read a store marked secret"}

  defp settle(_response, {:outputs, _values, _result}),
    do:
      {:error, 500,
       "outputs is not used in a mock script; return { status = …, headers = …, body = … }"}

  defp settle(response, {:ok, {:response, %OrderedObject{values: fields}}, encoded}) do
    with :ok <- known_fields(fields),
         {:ok, response} <- put_status(response, field(fields, "status")),
         {:ok, response} <- put_body(response, field(fields, "body"), encoded),
         {:ok, response} <- put_headers(response, field(fields, "headers")),
         {:ok, response} <- put_delay(response, field(fields, "delay")) do
      {:ok, :ok, response}
    end
  end

  defp settle(response, {:ok, body, content_type}) when is_binary(body) do
    with {:ok, response} <- settle_content_type(response, content_type) do
      {:ok, :ok, Map.put(response, :body, body)}
    end
  end

  defp settle(response, {:skip, :no_result}), do: {:ok, :skipped, response}

  defp settle(_response, {:error, {:script_fail, _type, message, status}}),
    do: {:error, fail_status(status), message}

  defp settle(_response, {:error, {:store_error, _type, message}}), do: {:error, 500, message}
  defp settle(_response, {:error, {_kind, message}}), do: {:error, 500, message}
  defp settle(_response, :timeout), do: {:error, 500, "the script ran out of time"}

  defp settle(_response, :memory_limit),
    do: {:error, 500, "the script went over its memory limit"}

  defp settle(_response, other), do: {:error, 500, inspect(other)}

  defp fail_status(status) when is_integer(status) and status in 200..599, do: status
  defp fail_status(_status), do: 500

  @response_fields ~w(status headers body delay)

  defp known_fields(fields) do
    case Enum.map(fields, &elem(&1, 0)) -- @response_fields do
      [] ->
        :ok

      unknown ->
        {:error, 500,
         "the response table takes status, headers, body and delay; not #{Enum.join(unknown, ", ")}"}
    end
  end

  defp field(fields, name), do: Enum.find_value(fields, fn {k, v} -> if k == name, do: v end)

  defp put_status(response, nil), do: {:ok, response}

  defp put_status(response, status) when is_float(status) and status == trunc(status),
    do: put_status(response, trunc(status))

  # A 1xx is interim, never the final answer a mock sends: a client waits
  # for the response after it, or takes the connection as upgraded.
  defp put_status(response, status) when is_integer(status) and status in 200..599,
    do: {:ok, %{response | status_code: status}}

  defp put_status(_response, status),
    do: {:error, 500, "status must be an integer of 200..599; got #{inspect(status)}"}

  # Milliseconds to wait before the answer goes out, in place of the
  # stored Response Delay, within the same 0..60000; `TestExecutor` sleeps
  # what the metadata says.
  defp put_delay(response, nil), do: {:ok, response}

  defp put_delay(response, ms) when is_float(ms) and ms == trunc(ms),
    do: put_delay(response, trunc(ms))

  defp put_delay(response, ms) when is_integer(ms) and ms in 0..60_000 do
    metadata = Map.put(Map.get(response, :metadata) || %{}, :response_delay_ms, ms)
    {:ok, Map.put(response, :metadata, metadata)}
  end

  defp put_delay(_response, ms),
    do: {:error, 500, "delay must be an integer of 0..60000 milliseconds; got #{describe(ms)}"}

  # No body keeps the stored one. A JSON object is not a body: it would read
  # the same as a response table, so a body is always a string.
  defp put_body(response, nil, _encoded), do: {:ok, response}

  defp put_body(response, body, encoded) when is_binary(body) do
    with {:ok, response} <- settle_content_type(response, encoded),
         do: {:ok, Map.put(response, :body, body)}
  end

  defp put_body(_response, other, _encoded),
    do: {:error, 500, "body must be a string (json.encode(...) for JSON); got #{describe(other)}"}

  # The table's headers go on last, over the stored ones and over the type
  # an encode helper gave the body, so a Content-Type named here wins.
  defp put_headers(response, nil), do: {:ok, response}

  defp put_headers(response, %OrderedObject{values: headers}) do
    Enum.reduce_while(headers, {:ok, response}, fn {name, value}, {:ok, acc} ->
      case check_header(name, value) do
        :ok -> {:cont, {:ok, put_header(acc, name, value)}}
        {:error, message} -> {:halt, {:error, 500, "headers: #{message}"}}
      end
    end)
  end

  defp put_headers(_response, other),
    do: {:error, 500, "headers must be a table of names to strings; got #{describe(other)}"}

  defp describe(value) when is_list(value), do: "a list"
  defp describe(%OrderedObject{}), do: "a table"
  defp describe(value) when is_number(value), do: "a number"
  defp describe(value) when is_boolean(value), do: "a boolean"
  defp describe(value), do: inspect(value)

  defp check_header(name, value) do
    cond do
      not H1Grammar.token?(name) ->
        {:error, "#{inspect(name)} is not a header name"}

      String.downcase(name) in @framing_headers ->
        {:error, "#{name} is framing; the proxy sets it"}

      not is_binary(value) ->
        {:error, "the value of #{name} must be a string"}

      String.match?(value, ~r/[\x00-\x08\x0A-\x1F\x7F]/) ->
        {:error, "the value of #{name} holds a control character"}

      true ->
        :ok
    end
  end

  # A body the script built with `json.encode` / `xml.encode` gets that
  # kind's type, unless the stored one is already of it (`+json`,
  # `text/xml`), which stays, as a Script body step does.
  defp settle_content_type(response, {:encoded, kind, incoming}) do
    if MediaType.kind(incoming) == kind,
      do: {:ok, response},
      else: {:ok, put_header(response, "content-type", MediaType.base_type(kind))}
  end

  defp settle_content_type(response, type) when is_binary(type) do
    case Alternera.Plugin.check_content_type(type) do
      :ok -> {:ok, put_header(response, "content-type", type)}
      {:error, message} -> {:error, 500, message}
    end
  end

  defp settle_content_type(response, _none), do: {:ok, response}

  # Replaces a header whatever the case of the stored name.
  defp put_header(response, name, value) do
    down = String.downcase(name)

    headers =
      response.headers
      |> Enum.reject(fn {k, _v} -> String.downcase(to_string(k)) == down end)
      |> Map.new()
      |> Map.put(down, value)

    %{response | headers: headers}
  end

  defp put_meta(response, outcome, elapsed_us) do
    metadata =
      (Map.get(response, :metadata) || %{})
      |> Map.put(:response_script, outcome)
      |> Map.put(:response_script_us, elapsed_us)

    Map.put(response, :metadata, metadata)
  end
end
