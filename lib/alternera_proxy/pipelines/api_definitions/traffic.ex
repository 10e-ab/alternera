defmodule AlterneraProxy.Pipelines.ApiDefinitions.Traffic do
  @moduledoc """
  The recorded traffic to an API definition's hosts, read on demand for
  the drift report's traffic check (`TrafficDrift`), for a definition
  inferred from traffic (`Infer`) and, without bodies (`heads/3`), for
  examples made from traffic (`ApiExamples.FromTraffic`).

  It reads the top-level exchanges (`parent_exchange_id` nil) of the
  definition's tenant to any of its hosts (an exact host, or a `*.suffix`
  one, the host taken from the recorded URL) from the last
  `window_days/0` days, or between `:since` and `:until` when the caller
  names them (the Workbench's traffic check, through its time range), the
  newest `limit/0` of them, both directions,
  with one of the methods an OpenAPI operation can have
  (`Operations.methods/0`): a `CONNECT` tunnel or a `PURGE` is no
  operation. An exchange a Serve API definition step answered (the step
  its pipeline execution names as the one that answered) is a
  definition's document, not a request to the API, and is left out. A
  definition with no hosts reads nothing.

  Each becomes a sample of what the checks need, read within the reader's
  masking access (`MaskingAccess.scope/2`): the query is masked
  (`DataMasker.mask_query_params/2`), and so is each body before it is
  decoded (`DataMasker.mask_body/2`). A value masked to a token reads as a
  string, and a check that needs its value treats a token as unknown
  (`MaskToken.token?/1`). Headers are not read.

  A body is `{:json, value}` when its content type names JSON (or it has
  none and decodes as JSON), `:none` when there is none, `:cut` when the
  recording kept only its start (`*_is_truncated`, or a capture that
  failed) or it is too large to read, `:not_json` otherwise, or
  `:unreadable` when its stored file cannot be read (logged).

  Too large is either of two bounds. One body larger than the tenant
  inspects (`Settings.get_body_inspect_max_bytes/1`, 1 MiB by default,
  2 MiB at most), by its recorded size or, for a stored file, the file's
  own, is neither fetched nor decoded. And one check decodes at most
  `total_body_bytes/0` (64 MiB) of bodies, newest first; the bodies past
  it are left out the same way. The bound is on the stored bytes (bodies
  are stored decompressed); the decoded terms take more memory than those
  bytes, but in proportion to them, not to the number of exchanges.
  """

  import Ecto.Query

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Settings

  @window_days 7
  @limit 2_000
  @total_body_bytes 64 * 1024 * 1024

  @type body :: {:json, term()} | :none | :cut | :not_json | :unreadable

  @type sample :: %{
          method: String.t(),
          path: String.t(),
          query_names: [String.t()],
          status: integer() | nil,
          request: body(),
          response: body()
        }

  @doc "How many days back the check reads."
  @spec window_days() :: pos_integer()
  def window_days, do: @window_days

  @doc "The most exchanges the check reads, the newest first."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "The most bytes of bodies one check decodes, the newest first."
  @spec total_body_bytes() :: pos_integer()
  def total_body_bytes, do: @total_body_bytes

  @doc """
  The samples of the traffic to `hosts` of `tenant_id`, read as `actor`:
  `{:ok, [sample]}` or `{:error, message}` (logged). `opts`: `:since` and
  `:until` (`DateTime`s) for the window, else the last `window_days/0`
  days up to `:now`; `:limit`.
  """
  @spec samples(String.t(), [String.t()], term(), keyword()) ::
          {:ok, [sample()]} | {:error, String.t()}
  def samples(tenant_id, hosts, actor, opts \\ [])

  def samples(_tenant_id, [], _actor, _opts), do: {:ok, []}

  def samples(tenant_id, hosts, actor, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Keyword.get(opts, :limit, @limit)
    since = Keyword.get(opts, :since) || DateTime.add(now, -@window_days * 86_400, :second)
    until = Keyword.get(opts, :until)
    scope = MaskingAccess.scope(actor, tenant_id)
    max_bytes = Settings.get_body_inspect_max_bytes(tenant_id)
    budget = %{max: max_bytes, left: Keyword.get(opts, :total_body_bytes, @total_body_bytes)}

    # Streamed, so that one batch of rows (their raw bodies) is held at a
    # time; a sample keeps only the decoded JSON, and the budget bounds
    # how much of that the samples hold together.
    try do
      Repo.transaction(
        fn ->
          tenant_id
          |> query(hosts, since, limit, max_bytes)
          |> before(until)
          |> Repo.stream(max_rows: 200)
          |> Enum.map_reduce(budget, &sample(&1, scope, &2))
          |> elem(0)
        end,
        timeout: :timer.minutes(2)
      )
    rescue
      error -> failed(tenant_id, hosts, Exception.message(error))
    else
      {:ok, samples} -> {:ok, samples}
      {:error, reason} -> failed(tenant_id, hosts, inspect(reason))
    end
  end

  defp failed(tenant_id, hosts, reason) do
    Logger.error(
      "Failed to read the traffic of tenant #{tenant_id} to #{inspect(hosts)}: #{reason}"
    )

    {:error, "The recorded traffic could not be read"}
  end

  @typedoc """
  A recorded exchange without its bodies: `whole` is false when a body
  was cut by the recording (`*_is_truncated`, a capture that failed) or
  is recorded larger than the tenant inspects.
  """
  @type head :: %{
          id: String.t(),
          requested_at: DateTime.t(),
          method: String.t(),
          path: String.t(),
          status: integer() | nil,
          whole: boolean()
        }

  @doc """
  The exchanges `samples/4` would read, newest first, without their
  bodies, for a caller that picks a few and reads those in full
  (`ApiExamples.FromTraffic`): `{:ok, [head]}` or `{:error, message}`
  (logged). Same `opts`.
  """
  @spec heads(String.t(), [String.t()], keyword()) :: {:ok, [head()]} | {:error, String.t()}
  def heads(tenant_id, hosts, opts \\ [])

  def heads(_tenant_id, [], _opts), do: {:ok, []}

  def heads(tenant_id, hosts, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Keyword.get(opts, :limit, @limit)
    since = Keyword.get(opts, :since) || DateTime.add(now, -@window_days * 86_400, :second)
    max_bytes = Settings.get_body_inspect_max_bytes(tenant_id)

    query =
      from(e in recorded(tenant_id, hosts, since, limit),
        select: %{
          id: e.id,
          requested_at: e.requested_at,
          method: e.method,
          url: e.url,
          status: e.status_code,
          whole:
            fragment(
              """
              NOT (coalesce(?, false) OR coalesce(?, false)
                OR coalesce(? = 'capture_failed', false) OR coalesce(? = 'capture_failed', false)
                OR coalesce(?, 0) > ? OR coalesce(?, 0) > ?)
              """,
              e.request_is_truncated,
              e.response_is_truncated,
              e.request_storage_type,
              e.response_storage_type,
              e.request_body_size,
              ^max_bytes,
              e.response_body_size,
              ^max_bytes
            )
        }
      )

    try do
      rows = query |> before(Keyword.get(opts, :until)) |> Repo.all(timeout: :timer.minutes(1))

      {:ok,
       Enum.map(rows, fn row ->
         path = URI.parse(row.url || "").path

         %{
           id: row.id,
           requested_at: row.requested_at,
           method: String.upcase(row.method || "GET"),
           path: if(path in [nil, ""], do: "/", else: path),
           status: row.status,
           whole: row.whole
         }
       end)}
    rescue
      error -> failed(tenant_id, hosts, Exception.message(error))
    end
  end

  # The window's end, when the caller names one; else up to now.
  defp before(query, nil), do: query
  defp before(query, until), do: where(query, [e], e.requested_at <= ^until)

  # A side's body column, or NULL when `body/4` skips it: cut, failed, or
  # recorded larger than `max_bytes`.
  defmacrop held(e, side, column, max_bytes) do
    field = fn name ->
      name = :"#{side}_#{name}"
      quote do: field(unquote(e), unquote(name))
    end

    quote do
      fragment(
        "CASE WHEN coalesce(?, false) OR ? = 'capture_failed' OR coalesce(?, 0) > ? THEN NULL ELSE ? END",
        unquote(field.(:is_truncated)),
        unquote(field.(:storage_type)),
        unquote(field.(:body_size)),
        unquote(max_bytes),
        unquote(field.(column))
      )
    end
  end

  defp query(tenant_id, hosts, since, limit, max_bytes) do
    from(e in recorded(tenant_id, hosts, since, limit),
      # A cut body, or one over the inspection limit, is skipped
      # (`body/4`), so it is not read at all.
      select:
        merge(
          map(e, [
            :id,
            :requested_at,
            :method,
            :url,
            :query_params,
            :status_code,
            :request_body_file_path,
            :request_body_size,
            :request_storage_type,
            :request_is_truncated,
            :request_content_type,
            :response_body_file_path,
            :response_body_size,
            :response_storage_type,
            :response_is_truncated,
            :response_content_type
          ]),
          %{
            request_text_body: held(e, :request, :text_body, ^max_bytes),
            request_binary_body: held(e, :request, :binary_body, ^max_bytes),
            response_text_body: held(e, :response, :text_body, ^max_bytes),
            response_binary_body: held(e, :response, :binary_body, ^max_bytes)
          }
        )
    )
  end

  # The exchanges a check reads: the tenant's top-level ones to `hosts`
  # since `since`, newest first, with an operation's method and not
  # answered by a Serve API step.
  defp recorded(tenant_id, hosts, since, limit) do
    {exact, suffixes} = split_hosts(hosts)

    from(e in HttpExchange,
      where:
        e.tenant_id == ^tenant_id and is_nil(e.parent_exchange_id) and
          e.requested_at >= ^since and fragment("upper(?)", e.method) in ^methods(),
      # Served by a Serve API definition step: the execution of the
      # pipeline that answered names the step, as recorded then. A
      # containment test, so a summary of another shape matches nothing
      # rather than failing the read.
      where:
        not fragment(
          """
          coalesce(? = 'pipeline', false) AND EXISTS (
            SELECT 1 FROM pipeline_executions pe
            WHERE pe.exchange_id = ?
              AND pe.summary->'steps' @> jsonb_build_array(jsonb_build_object(
                'id', pe.summary->'answered_by'->'step_id',
                'plugin', 'serve_api')))
          """,
          e.answered_by,
          e.id
        ),
      where:
        fragment(
          "lower(substring(? from '^[a-zA-Z][a-zA-Z0-9+.-]*://(\\?:[^/@]*@)\\?([^/:\\?#]+)')) = ANY(?)",
          e.url,
          ^exact
        ) or
          fragment(
            "lower(substring(? from '^[a-zA-Z][a-zA-Z0-9+.-]*://(\\?:[^/@]*@)\\?([^/:\\?#]+)')) LIKE ANY(?)",
            e.url,
            ^suffixes
          ),
      order_by: [desc: e.requested_at],
      limit: ^limit
    )
  end

  defp methods, do: Enum.map(Operations.methods(), &String.upcase/1)

  # `*.example.com` matches a host under example.com, not example.com
  # itself, as a definition's hosts match elsewhere (`HostPattern`).
  defp split_hosts(hosts) do
    {suffixes, exact} =
      hosts
      |> Enum.map(&String.downcase/1)
      |> Enum.split_with(&String.starts_with?(&1, "*."))

    {exact, Enum.map(suffixes, &("%" <> like_escape(String.trim_leading(&1, "*"))))}
  end

  defp like_escape(text), do: String.replace(text, ~r/([\\%_])/, "\\\\\\1")

  defp sample(row, scope, budget) do
    uri = URI.parse(row.url || "")
    {request, budget} = body(row, :request, scope, budget)
    {response, budget} = body(row, :response, scope, budget)

    sample = %{
      # The exchange, for the traffic check's links to the ones it faults.
      id: row.id,
      requested_at: row.requested_at,
      method: String.upcase(row.method || "GET"),
      path: if(uri.path in [nil, ""], do: "/", else: uri.path),
      query_names: query_names(row.query_params, uri.query, scope),
      status: row.status_code,
      request: request,
      response: response
    }

    {sample, budget}
  end

  # Only the names are kept; masking runs first so that a masked name
  # pattern behaves as everywhere else.
  defp query_names(params, _query, scope) when is_map(params) and map_size(params) > 0 do
    params
    |> DataMasker.mask_query_params(scope)
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  defp query_names(_params, query, _scope) when is_binary(query) and query != "" do
    query
    |> URI.query_decoder()
    |> Enum.map(fn {name, _value} -> name end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp query_names(_params, _query, _scope), do: []

  defp body(row, side, scope, budget) do
    storage = field(row, side, :storage_type)

    if storage == :capture_failed or field(row, side, :is_truncated) == true or
         (field(row, side, :body_size) || 0) > budget.max do
      {:cut, budget}
    else
      row
      |> raw(side, storage, min(budget.max, budget.left))
      |> spend(field(row, side, :content_type), scope, budget)
    end
  end

  # Decodes a body the budget still has room for; past it, or over the
  # per-body limit its recorded size did not show (a size left at 0), the
  # body is left out as too large to read.
  defp spend(raw, type, scope, budget) when is_binary(raw) do
    if byte_size(raw) > budget.left or byte_size(raw) > budget.max,
      do: {:cut, budget},
      else: {decode(raw, type, scope), %{budget | left: budget.left - byte_size(raw)}}
  end

  defp spend(raw, type, scope, budget), do: {decode(raw, type, scope), budget}

  # A stored file is measured before it is read, against the per-body
  # limit or what is left of the budget, whichever is less: the recorded
  # size is not always filled in for one, and a file past the budget is
  # not worth reading.
  defp raw(row, side, :file, max_bytes) do
    path = field(row, side, :body_file_path)

    with true <- BodyStorage.within_storage_root?(path || ""),
         {:ok, %File.Stat{size: size}} when size > max_bytes <- File.stat(path) do
      :cut
    else
      _readable_or_refused -> read_file(path, side)
    end
  end

  defp raw(row, side, _inline, _max_bytes),
    do: field(row, side, :text_body) || field(row, side, :binary_body)

  defp read_file(path, side) do
    case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
      {:ok, content} ->
        content

      {:error, reason} ->
        Logger.warning("Failed to read the #{side} body file #{path}: #{inspect(reason)}")
        :unreadable
    end
  end

  defp decode(:cut, _type, _scope), do: :cut
  defp decode(:unreadable, _type, _scope), do: :unreadable
  defp decode(nil, _type, _scope), do: :none
  defp decode("", _type, _scope), do: :none

  defp decode(body, type, scope) do
    if json_type?(type) or is_nil(type) do
      case Jason.decode(DataMasker.mask_body(body, scope)) do
        {:ok, value} -> {:json, value}
        {:error, _not_json} -> :not_json
      end
    else
      :not_json
    end
  end

  defp json_type?(type) when is_binary(type) do
    media = type |> String.split(";") |> hd() |> String.trim() |> String.downcase()
    media == "application/json" or String.ends_with?(media, "+json")
  end

  defp json_type?(_type), do: false

  defp field(row, side, name), do: Map.fetch!(row, String.to_existing_atom("#{side}_#{name}"))
end
