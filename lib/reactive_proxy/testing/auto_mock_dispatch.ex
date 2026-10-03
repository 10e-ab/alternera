defmodule ReactiveProxy.Testing.AutoMockDispatch do
  @moduledoc """
  Single entry point for firing the auto-mock side effect after a
  recording emit succeeds.

  Streaming emit sites — both H1→H1 (`H1PoolForwarder.emit_recording`)
  and H1→H2 bridge (`H1PoolForwarder.emit_bridge_recording`) — see the
  `{:ok, exchange_view}` from `Recording.emit/2` and need to fire the
  `REACTIVE-PROXY-TEST-CREATE/UPDATE/DELETE` hook. Both used to inline
  the same `check_test_header` → `schedule_*` → `Task.Supervisor.start_child`
  pipeline; getting one site wrong (the bridge case, fd9d5a68 → 8297462b)
  silently dropped auto-mock for any H1 request bridged to an H2 upstream.

  Centralizing the dispatch here keeps the two sites in lockstep and
  gives any future emit call site one obvious thing to call.

  Contract: pure delegation to `AutoMockCreator.*_from_view/4` (and
  `delete_mocks/3`). All work runs under the `ReactiveProxy.TaskSupervisor`
  so the caller process isn't blocked on DB writes.

  ## Who may send the headers

  The three headers write to the tenant's tests, so they act only for a
  client of the forward door, which is one of the tenant's proxy users. A
  client of a reverse site is whoever can reach it: there the headers are
  ordinary request headers, forwarded and recorded, and they create, update
  and delete nothing (`client_may_mutate?/1`). Both codecs ask
  `mutation?/2` and pass their reverse context to `dispatch/5`, so the two
  doors cannot disagree about it.
  """

  require Logger

  alias ReactiveProxy.Settings
  alias ReactiveProxy.Testing.{AutoMockCreator, TestMatcher}

  @doc """
  Whether the client of a connection may write tests with the control
  headers: `reverse` is the connection's reverse-ingress context, `nil` on
  the forward door.
  """
  @spec client_may_mutate?(map() | nil) :: boolean()
  def client_may_mutate?(nil), do: true
  def client_may_mutate?(_reverse), do: false

  @doc """
  Whether a request is an auto-mock mutation the proxy will act on: it
  carries a CREATE, UPDATE or DELETE header (`TestMatcher.auto_mock_mutation?/1`)
  and its client may send one. The codecs forward such a request to the
  upstream instead of answering it from a mock.
  """
  @spec mutation?([{String.t(), String.t()}] | map(), map() | nil) :: boolean()
  def mutation?(headers, reverse),
    do: client_may_mutate?(reverse) and TestMatcher.auto_mock_mutation?(headers)

  @doc """
  Inspect `headers` for `REACTIVE-PROXY-TEST-CREATE/UPDATE/DELETE` and,
  if present, schedule the matching `AutoMockCreator` action against
  `exchange_view`. No-op otherwise, and for a client that may not send
  them (`reverse` is the connection's reverse-ingress context, `nil` on the
  forward door).

  `headers` accepts either a list of `{k, v}` pairs (as carried on
  `parsed.headers` in the streaming pool) or a pre-built map.
  """
  @spec dispatch(
          map(),
          [{String.t(), String.t()}] | %{optional(String.t()) => String.t()},
          String.t() | nil,
          map() | nil,
          map() | nil
        ) :: :ok
  def dispatch(exchange_view, headers, tenant_id, request_data, reverse)

  def dispatch(_exchange_view, _headers, nil, _request_data, _reverse), do: :ok

  def dispatch(_exchange_view, headers, tenant_id, _request_data, reverse)
      when is_binary(tenant_id) and not is_nil(reverse) do
    if TestMatcher.auto_mock_mutation?(to_headers_map(headers)) do
      Logger.info(
        "[AutoMockDispatch] ignored a test-control header from a reverse client " <>
          "(tenant #{tenant_id}, site #{inspect(Map.get(reverse, :site_id))})"
      )
    end

    :ok
  end

  def dispatch(exchange_view, headers, tenant_id, request_data, nil) when is_binary(tenant_id) do
    headers_map = to_headers_map(headers)

    case TestMatcher.check_test_header(headers_map) do
      {:auto_create, test_id, opts} ->
        if Settings.get_auto_mock_create_enabled(tenant_id) do
          schedule_create(exchange_view, tenant_id, test_id, opts, request_data)
        end

      {:auto_update, test_id, update_info} ->
        if Settings.get_auto_mock_update_enabled(tenant_id) do
          schedule_update(exchange_view, tenant_id, test_id, update_info, request_data)
        end

      {:auto_delete, test_id, types} ->
        if Settings.get_auto_mock_delete_enabled(tenant_id) do
          schedule_delete(tenant_id, test_id, types)
        end

      _ ->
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

  defp to_headers_map(headers) when is_map(headers), do: headers
  defp to_headers_map(headers) when is_list(headers), do: Map.new(headers)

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
    case Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fun) do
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
