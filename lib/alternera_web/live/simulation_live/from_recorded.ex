defmodule AlterneraWeb.SimulationLive.FromRecorded do
  @moduledoc """
  What a simulation's page makes from recorded traffic: a saved request
  (`list/4`, `save/4`), and a mock from the answer its request got
  (`answers/3`, `create_mock/4`).

  A request is saved as Replay saves one it opened and did not change: as the
  client sent it, the credentials in it included, for the door it came in by.
  A viewer who may not see masked values may save it too: it is kept for the
  host it was recorded for, and masked on every screen as the recording is.

  A mock made here is off, so it answers no ordinary traffic, only the
  simulations that choose it. It matches on the method and, unless it is for
  every path, the path. `TestFromExchange.params/4` would have it ask for a
  test id too, which no simulated request sends.
  """

  require Ash.Query
  require Logger

  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.ErrorMessage
  alias Alternera.HeaderUtils
  alias Alternera.MaskingAccess
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.ScanCap
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestFromExchange
  alias AlterneraWeb.Components.ReplaySaved

  # The most exchanges one search reads. Requests alike among them are one row.
  @read 500
  @max_inflated_bytes 10_485_760
  @preview_chars 400

  @hours %{"1" => "the last hour", "24" => "the last 24 hours", "168" => "the last 7 days"}

  @doc "The time ranges a search takes, `{hours, label}`."
  @spec ranges() :: [{String.t(), String.t()}]
  def ranges, do: [{"1", "Last hour"}, {"24", "Last 24 hours"}, {"168", "Last 7 days"}]

  @spec range?(term()) :: boolean()
  def range?(hours), do: is_map_key(@hours, hours)

  # -- requests --------------------------------------------------------------

  @doc """
  The requests clients made in the last `hours` whose URL holds `find`, the
  latest first: one row for each method, host and path, with the exchange that
  was the latest and how many there were among those read. `among` says in
  words what was read, and `partial?` that the time holds more than that.
  """
  @spec list(String.t(), String.t(), term(), String.t()) ::
          {:ok, %{rows: [map()], among: String.t(), partial?: boolean()}} | :error
  def list(find, hours, user, tenant_id) do
    now = DateTime.utc_now()
    asked = DateTime.add(now, -String.to_integer(hours) * 3600, :second)
    find = String.trim(find)

    {from, capped, _limit} =
      ScanCap.maybe_tighten_date_range(
        asked,
        now,
        [table: "http_exchanges", active_filter_count: 1],
        tenant_id
      )

    HttpExchange
    |> QueryBuilder.apply_date_range_filter(from, nil)
    |> QueryBuilder.apply_url_filter(find)
    |> QueryBuilder.apply_simulation_filter("without")
    # A call a pipeline made is made again when the request that led to it is.
    |> Ash.Query.filter(is_nil(parent_exchange_id) and method != "CONNECT")
    |> Ash.Query.select([:id, :method, :url, :status_code, :requested_at, :original_request])
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@read)
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, exchanges} ->
        among =
          cond do
            length(exchanges) == @read -> "among the latest #{@read} requests"
            capped != nil -> "in the traffic that was searched"
            true -> "in #{@hours[hours]}"
          end

        partial? = capped != nil or length(exchanges) == @read
        {:ok, %{rows: grouped(exchanges), among: among, partial?: partial?}}

      {:error, error} ->
        Logger.error("Recorded requests of #{tenant_id} were not listed: #{inspect(error)}")
        :error
    end
  end

  # Newest first, so the first of a group is its latest.
  defp grouped(exchanges) do
    places = Enum.map(exchanges, &{place(&1), &1})
    counts = Enum.frequencies_by(places, &elem(&1, 0))

    for {{method, host, path} = place, latest} <- Enum.uniq_by(places, &elem(&1, 0)),
        host != nil do
      %{
        id: latest.id,
        method: method,
        host: host,
        path: path,
        status: latest.status_code,
        at: latest.requested_at,
        count: counts[place]
      }
    end
  end

  # As the client sent it, before a pipeline changed it. The query is left
  # out: it can hold a credential.
  defp place(exchange) do
    head = OriginalRequest.head_of_exchange(exchange)
    uri = URI.parse(head.url || "")
    {head.method, authority(uri), path(uri)}
  end

  defp authority(%URI{host: host}) when host in [nil, ""], do: nil

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    if port in [nil, URI.default_port(scheme || "")], do: host, else: "#{host}:#{port}"
  end

  defp path(%URI{path: path}) when path in [nil, ""], do: "/"
  defp path(%URI{path: path}), do: path

  @doc "The name a recorded request is offered under."
  @spec name(map()) :: String.t()
  def name(row), do: String.slice("#{row.method} #{row.host}#{row.path}", 0, 200)

  @doc """
  Saves the recorded exchange `id` as `name`. `{:ok, saved, redacted?}`:
  whether it holds a value that was redacted before it was stored, and so goes
  out as the token. `{:error, message}` is for the screen, and logged.
  """
  @spec save(String.t(), String.t(), term(), String.t()) ::
          {:ok, struct(), boolean()} | {:error, String.t()}
  def save(id, name, user, tenant_id) do
    with {:ok, exchange} <- exchange(id, user, tenant_id),
         {:ok, body} <- request_body(exchange),
         attrs = attrs(exchange, name, body),
         {:ok, saved} <- ReplaySaved.save(nil, attrs, user, tenant_id) do
      {:ok, saved, redacted?(attrs.content)}
    else
      {:refused, message} ->
        Logger.warning("Exchange #{id} was not saved as a request: #{message}")
        {:error, message}

      {:error, message} ->
        {:error, message}
    end
  end

  defp attrs(exchange, name, body) do
    %{
      name: String.trim(name),
      method: exchange.method,
      client_protocol: exchange.client_protocol,
      direction: exchange.direction || :forward,
      source_exchange_id: exchange.id,
      content: %{url: exchange.url, headers: headers(exchange.request_headers), body: body}
    }
  end

  defp headers(headers) do
    for {name, value} <- headers || %{},
        name = to_string(name),
        ReplaySaved.replayable_header?(name),
        value <- List.wrap(value),
        do: %{
          name: name,
          value: to_string(value),
          enabled: not ReplaySaved.acts_on_proxy?(name)
        }
  end

  defp redacted?(%{url: url, headers: headers, body: body}) do
    token = DataRedactor.redacted_value()

    Enum.any?(
      [url, body || "" | Enum.map(headers, & &1.value)],
      &(:binary.match(&1, token) != :nomatch)
    )
  end

  defp request_body(%{request_is_truncated: true}),
    do: {:refused, "Only the first part of its body was recorded, so it cannot be saved."}

  defp request_body(exchange) do
    case stored(exchange, :request) do
      {:ok, body} -> inflated(body, exchange)
      :none -> if announces_body?(exchange), do: not_recorded(), else: {:ok, nil}
    end
  end

  defp not_recorded, do: {:refused, "Its body was not recorded, so it cannot be saved."}

  # A saved body is kept decompressed; a send compresses it as its header says.
  defp inflated(body, %{request_body_decompressed: true}), do: {:ok, body}

  defp inflated(body, exchange) do
    encoding =
      exchange.request_headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    with false <- encoding == "identity",
         {:error, reason} <- Compression.decompress_capped(body, encoding, @max_inflated_bytes) do
      Logger.warning("The body of exchange #{exchange.id} was not inflated: #{inspect(reason)}")
      {:refused, "Its body could not be decompressed, so it cannot be saved."}
    else
      true -> {:ok, body}
      {:ok, inflated} -> {:ok, inflated}
    end
  end

  defp announces_body?(exchange) do
    header = &HeaderUtils.get_header_case_insensitive(exchange.request_headers || %{}, &1)

    case Integer.parse(to_string(header.("content-length"))) do
      {length, _rest} -> length > 0
      :error -> header.("transfer-encoding") != nil
    end
  end

  # -- answers ---------------------------------------------------------------

  @doc "Which of the exchanges `ids` are still stored with an answer a mock can give."
  @spec answered([String.t()], term(), String.t()) :: MapSet.t(String.t())
  def answered([], _user, _tenant_id), do: MapSet.new()

  def answered(ids, user, tenant_id) do
    HttpExchange
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :status_code, :termination])
    |> Ash.read(actor: user, tenant: tenant_id)
    |> case do
      {:ok, exchanges} ->
        for exchange <- exchanges, mockable?(exchange), into: MapSet.new(), do: exchange.id

      {:error, error} ->
        Logger.error("Recorded answers of #{tenant_id} were not looked up: #{inspect(error)}")
        MapSet.new()
    end
  end

  defp mockable?(exchange),
    do: TestFromExchange.completed?(exchange) and TestFromExchange.mockable_status?(exchange)

  @doc """
  What the saved requests `ids` were answered when they were recorded, as the
  viewer may see it, for the ones that still have it.
  """
  @spec answers([String.t()], term(), String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def answers(ids, user, tenant_id) do
    scope = MaskingAccess.scope(user, tenant_id)

    case SavedRequest
         |> Ash.Query.filter(id in ^ids and not is_nil(source_exchange_id))
         |> Ash.Query.sort(name: :asc, id: :asc)
         |> Ash.read(actor: user, tenant: tenant_id) do
      {:ok, saved} ->
        {:ok, Enum.flat_map(saved, &answer(&1, scope, user, tenant_id))}

      {:error, error} ->
        Logger.error("Saved requests of #{tenant_id} were not read: #{inspect(error)}")
        {:error, "The saved requests could not be read."}
    end
  end

  defp answer(saved, scope, user, tenant_id) do
    with {:ok, exchange} <- exchange(saved.source_exchange_id, user, tenant_id),
         true <- mockable?(exchange),
         {:ok, %{host: host, path: path}} <- sent_to(saved) do
      [
        %{
          saved_request_id: saved.id,
          exchange_id: exchange.id,
          request: saved.name,
          method: saved.method,
          host: host,
          path: path,
          status: exchange.status_code,
          content_type: exchange.response_content_type,
          size: exchange.response_body_size || 0,
          cut?: exchange.response_is_truncated == true,
          preview: preview(exchange, scope)
        }
      ]
    else
      # Logged where it failed.
      _no_answer -> []
    end
  end

  # What is sent decides: the request may have been changed since it was saved.
  defp sent_to(saved) do
    with {:ok, %{url: url}} <- SavedRequest.content(saved) do
      uri = URI.parse(url)
      {:ok, %{host: uri.host, path: path(uri)}}
    end
  end

  defp preview(exchange, scope) do
    with {:ok, body} <- stored(exchange, :response),
         true <- String.valid?(body) do
      # Masked whole: a value cut in half would not be known for what it is.
      masked = DataMasker.mask_body(body, scope)
      start = String.slice(masked, 0, @preview_chars)
      if start == masked, do: masked, else: start <> "…"
    else
      _none_or_binary -> nil
    end
  end

  @doc """
  Creates the mock of an `answers/3` row, named `name`, for its path or for
  every path of the host. `{:error, message}` is for the screen, and logged.
  """
  @spec create_mock(map(), String.t(), :path | :host, {term(), String.t()}) ::
          {:ok, struct()} | {:error, String.t()}
  def create_mock(answer, name, reach, {user, tenant_id}) do
    with {:ok, exchange} <- exchange(answer.exchange_id, user, tenant_id),
         {:mockable, true} <- {:mockable, mockable?(exchange)},
         params = mock_params(exchange, answer, name, reach, tenant_id),
         {:ok, mock} <- Ash.create(Test, params, actor: user, tenant: tenant_id) do
      {:ok, mock}
    else
      {:mockable, false} ->
        Logger.warning("No mock was made of exchange #{answer.exchange_id}: it has no answer")
        {:error, "The recorded answer is no longer there."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, error} ->
        Logger.error("A mock was not created: #{ErrorMessage.detailed(error)}")
        {:error, ErrorMessage.human(error)}
    end
  end

  defp mock_params(exchange, answer, name, reach, tenant_id) do
    exchange
    |> TestFromExchange.params(:mock, tenant_id, name: String.trim(name), enabled: false)
    |> Map.merge(%{
      host_pattern: answer.host,
      conditions: conditions(answer, reach),
      request_headers: exchange.request_headers
    })
  end

  @doc "What a rule and its mock ask of a request, for `reach`."
  @spec conditions(map(), :path | :host) :: %{String.t() => map()}
  def conditions(answer, reach) do
    method = %{"type" => "method", "operator" => "equals", "value" => answer.method}

    case reach do
      :host -> %{"0" => method}
      :path -> %{"0" => method, "1" => TestFromExchange.path_condition(answer.path)}
    end
  end

  # -- reading ---------------------------------------------------------------

  # The exchange with the request as the client sent it.
  defp exchange(id, user, tenant_id) do
    case HttpExchange
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(actor: user, tenant: tenant_id) do
      {:ok, %HttpExchange{} = exchange} ->
        head = OriginalRequest.head_of_exchange(exchange)
        {:ok, %{exchange | method: head.method, url: head.url, request_headers: head.headers}}

      {:ok, nil} ->
        Logger.warning("Exchange #{id} is no longer stored in tenant #{tenant_id}")
        {:error, "The recorded request is no longer stored."}

      {:error, error} ->
        Logger.error("Exchange #{id} was not read: #{inspect(error)}")
        {:error, "The recorded request could not be read."}
    end
  end

  defp stored(exchange, side) do
    {storage, content, file} =
      case side do
        :request ->
          {exchange.request_storage_type,
           exchange.request_text_body || exchange.request_binary_body,
           exchange.request_body_file_path}

        :response ->
          {exchange.response_storage_type,
           exchange.response_text_body || exchange.response_binary_body,
           exchange.response_body_file_path}
      end

    case BodyStorage.retrieve_body(%{storage_type: storage, content: content, file_path: file}) do
      {:ok, body} when is_binary(body) and body != "" ->
        {:ok, body}

      {:ok, _empty} ->
        :none

      {:error, reason} ->
        if file, do: Logger.error("The #{side} body of #{exchange.id}: #{inspect(reason)}")
        :none
    end
  end
end
