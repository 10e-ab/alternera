defmodule Alternera.Testing.AutoMockDispatch do
  @moduledoc """
  Single entry point for firing the auto-mock side effect after a
  recording emit succeeds.

  Streaming emit sites — both H1→H1 (`H1PoolForwarder.emit_recording`)
  and H1→H2 bridge (`H1PoolForwarder.emit_bridge_recording`) — see the
  `{:ok, exchange_view}` from `Recording.emit/2` and need to fire the
  `ALTERNERA-TEST-CREATE/UPDATE/DELETE` hook. Both used to inline
  the same `check_test_header` → `schedule_*` → `Task.Supervisor.start_child`
  pipeline; getting one site wrong (the bridge case, fd9d5a68 → 8297462b)
  silently dropped auto-mock for any H1 request bridged to an H2 upstream.

  Centralizing the dispatch here keeps the two sites in lockstep and
  gives any future emit call site one obvious thing to call.

  Contract: pure delegation to `AutoMockCreator.*_from_view/4` (and
  `delete_mocks/3`). All work runs under the `Alternera.TaskSupervisor`
  so the caller process isn't blocked on DB writes.

  ## Who may send the headers

  The three headers write to the tenant's tests, so they act for one kind of
  client only: a client of the forward door whose client has
  `test_control_headers` set (`TestControlAccess.allowed?/2`). The tenant's
  own switches are a second gate, read in `dispatch/6`.

  A client of a reverse site is whoever can reach it, and a client that
  is not opted in is any client that holds one of the tenant's credentials.
  For both, and for a connection attributed to no client, the headers
  are ordinary request headers, forwarded and recorded, and they create,
  update and delete nothing (`client_may_mutate?/3`). Both codecs ask
  `mutation?/4` and pass the same client to `dispatch/6`, so the two doors
  cannot disagree about it.
  """

  require Logger

  alias Alternera.Settings

  alias Alternera.Testing.{
    AutoMockCreator,
    PipelineTestCreator,
    TestControlAccess,
    TestMatcher
  }

  @doc """
  Whether the client of a connection may write tests with the control
  headers. `reverse` is the connection's reverse-ingress context, `nil` on
  the forward door; `auth_info` is what the connection authenticated as.
  Reads the client, so clients ask only for a request that carries a
  control header.
  """
  @spec client_may_mutate?(map() | nil, map() | nil, String.t() | nil) :: boolean()
  def client_may_mutate?(nil, %{client_id: client_id}, tenant_id),
    do: TestControlAccess.allowed?(client_id, tenant_id)

  def client_may_mutate?(_reverse, _auth_info, _tenant_id), do: false

  @doc """
  Whether a request is an auto-mock mutation the proxy will act on: it
  carries a CREATE, UPDATE or DELETE header (`TestMatcher.auto_mock_mutation?/1`)
  and its client may send one. The codecs forward such a request to the
  upstream instead of answering it from a mock. The headers are looked at
  first: the client is only looked up for a request that carries one.
  """
  @spec mutation?(
          [{String.t(), String.t()}] | map(),
          map() | nil,
          map() | nil,
          String.t() | nil
        ) :: boolean()
  def mutation?(headers, reverse, auth_info, tenant_id) do
    TestMatcher.auto_mock_mutation?(headers) and
      client_may_mutate?(reverse, auth_info, tenant_id)
  end

  @doc """
  Inspect `headers` for `ALTERNERA-TEST-CREATE/UPDATE/DELETE` and,
  if present, schedule the matching `AutoMockCreator` action against
  `exchange_view`. No-op otherwise, and for a client that may not send
  them (`reverse` and `auth_info` as in `client_may_mutate?/3`).

  `headers` accepts either a list of `{k, v}` pairs (as carried on
  `parsed.headers` in the streaming pool) or a pre-built map.

  The header's types split: `mock` and `spy` go to `AutoMockCreator`,
  `pipeline` to `PipelineTestCreator` (spec 067). `opts[:only]` limits the
  types acted on: a pipeline's own answer is no upstream's, so the doors
  pass `only: [:pipeline]` for it, and a mock or spy named in the same
  header is left alone.
  """
  @spec dispatch(
          map(),
          [{String.t(), String.t()}] | %{optional(String.t()) => String.t()},
          String.t() | nil,
          map() | nil,
          map() | nil,
          map() | nil,
          keyword()
        ) :: :ok
  def dispatch(exchange_view, headers, tenant_id, request_data, reverse, auth_info, opts \\ [])

  def dispatch(_exchange_view, _headers, nil, _request_data, _reverse, _auth_info, _opts),
    do: :ok

  def dispatch(exchange_view, headers, tenant_id, request_data, reverse, auth_info, opts)
      when is_binary(tenant_id) do
    headers_map = TestMatcher.control_headers(headers)

    cond do
      not TestMatcher.auto_mock_mutation?(headers_map) ->
        :ok

      client_may_mutate?(reverse, auth_info, tenant_id) ->
        # Built here, for the few requests that ask for a mock.
        view = if is_function(exchange_view, 0), do: exchange_view.(), else: exchange_view
        dispatch_mutation(view, headers_map, tenant_id, request_data, opts[:only])

      true ->
        Logger.info(
          "[AutoMockDispatch] ignored a test-control header (tenant #{tenant_id}, " <>
            "#{describe_client(reverse, auth_info)})"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[AutoMockDispatch] hook failed: #{inspect(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      :ok
  end

  ## ── private ──────────────────────────────────────────────────────────

  defp describe_client(%{} = reverse, _auth_info),
    do: "reverse site #{inspect(Map.get(reverse, :site_id))}"

  defp describe_client(nil, %{client_id: client_id}) when is_binary(client_id),
    do: "client #{client_id} is not opted in"

  defp describe_client(nil, _auth_info), do: "no client"

  defp dispatch_mutation(exchange_view, headers_map, tenant_id, request_data, only) do
    case TestMatcher.check_test_header(headers_map) do
      {:auto_create, test_id, opts} ->
        if Settings.get_auto_mock_create_enabled(tenant_id),
          do: create(exchange_view, tenant_id, test_id, opts, request_data, only)

      {:auto_update, test_id, update_info} ->
        if Settings.get_auto_mock_update_enabled(tenant_id),
          do: update(exchange_view, tenant_id, test_id, update_info, request_data, only)

      {:auto_delete, test_id, types} ->
        if Settings.get_auto_mock_delete_enabled(tenant_id),
          do: delete(tenant_id, test_id, types, only)

      _ ->
        :ok
    end

    :ok
  end

  defp create(exchange_view, tenant_id, test_id, opts, request_data, only) do
    {tests, pipeline?} = split_types(opts.types, only)

    if tests != [],
      do: schedule_create(exchange_view, tenant_id, test_id, %{opts | types: tests}, request_data)

    if pipeline?,
      do:
        start_task(fn ->
          PipelineTestCreator.create_from_view(exchange_view, test_id, tenant_id, opts)
        end)
  end

  defp update(exchange_view, tenant_id, test_id, update_info, request_data, only) do
    {tests, pipeline?} = split_types(update_info.types, only)

    if tests != [],
      do:
        schedule_update(
          exchange_view,
          tenant_id,
          test_id,
          %{update_info | types: tests},
          request_data
        )

    if pipeline?,
      do:
        start_task(fn ->
          PipelineTestCreator.update_from_view(exchange_view, test_id, tenant_id)
        end)
  end

  defp delete(tenant_id, test_id, types, only) do
    {tests, pipeline?} = split_types(types, only)
    if tests != [], do: schedule_delete(tenant_id, test_id, tests)
    if pipeline?, do: start_task(fn -> PipelineTestCreator.delete(test_id, tenant_id) end)
  end

  # The mock and spy types `AutoMockCreator` acts on, and whether a pipeline
  # test is asked for; `only` narrows both.
  defp split_types(types, only) do
    types = if only, do: Enum.filter(types, &(&1 in only)), else: types
    {Enum.reject(types, &(&1 == :pipeline)), :pipeline in types}
  end

  defp schedule_create(exchange_view, tenant_id, test_id, opts, request_data) do
    create_opts =
      []
      |> put_opt(:types, opts[:types])
      |> put_opt(:include_url, opts[:include_url])
      |> put_opt(:exclude_url, opts[:exclude_url])
      |> put_opt(:spy_url, opts[:spy_url])
      |> put_opt(:mock_url, opts[:mock_url])
      |> put_opt(:spy_seq, opts[:spy_seq])
      |> put_opt(:create_max_depth, opts[:create_max_depth])
      |> put_opt(:labels, opts[:labels])
      |> put_opt(:delay, opts[:delay])
      |> put_opt(:assert_request_body, opts[:assert_request_body])
      |> put_opt(:assert_request_body_skip, opts[:assert_request_body_skip])
      # Duplicate detection in `AutoMockCreator.do_create_test/6` only runs
      # when `:request_data` is present — without it, repeated CREATE
      # requests for the same pattern each insert a new test. The streaming
      # codec threads the request map so idempotent-create dedup works.
      |> put_opt(:request_data, request_data)

    start_task(fn ->
      AutoMockCreator.create_test_from_view(exchange_view, test_id, tenant_id, create_opts)
    end)
  end

  defp schedule_update(exchange_view, tenant_id, test_id, update_info, request_data) do
    labels = Map.get(update_info, :labels, %{})
    types = Map.get(update_info, :types)
    delay = Map.get(update_info, :delay)

    update_opts =
      [labels: labels]
      |> put_opt(:types, types)
      |> put_opt(:delay, delay)
      # `update_mock_from_view` skips the update entirely when
      # `:request_data` is absent (`find_matching_test_for_update(nil, ...)`).
      |> put_opt(:request_data, request_data)

    start_task(fn ->
      AutoMockCreator.update_mock_from_view(exchange_view, test_id, tenant_id, update_opts)
    end)
  end

  defp schedule_delete(tenant_id, test_id, types) do
    start_task(fn -> AutoMockCreator.delete_mocks(test_id, tenant_id, types) end)
  end

  defp start_task(fun) do
    case Task.Supervisor.start_child(Alternera.TaskSupervisor, fun) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error("[AutoMockDispatch] task failed to start: #{inspect(reason)}")
        :ok
    end
  end

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, :labels, map) when map_size(map) == 0, do: opts
  # An empty skip list is the default; carrying it adds nothing.
  defp put_opt(opts, :assert_request_body_skip, []), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
