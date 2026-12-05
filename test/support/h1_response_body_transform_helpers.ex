defmodule Alternera.H1ResponseBodyTransformHelpers do
  @moduledoc """
  What the tests of response body transformations on the H1 codec share
  (`Proxy.Streaming.H1ResponseBodyTransformTest` and its serial sibling
  `H1ResponseBodyHeldTest`): tenant settings, pipelines and spies, a
  one-shot upstream and an exchange through `H1PoolForwarder` served in a
  `Task.async` of the test, so it reads the test's own settings cache and
  reaches its sandbox.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.SettingsCache
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestMatcher

  @body_inspection_events [
    [:alternera, :streaming, :body_inspection, :buffered],
    [:alternera, :streaming, :body_inspection, :skipped]
  ]

  @doc """
  Sends the calling test `{:buffered, metadata}` and `{:skipped, metadata}`
  for the body inspection events of `tenant_id` alone: the handler is
  global, and the tests beside it have tenants of their own.
  """
  def watch_body_inspection(tenant_id) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      @body_inspection_events,
      fn
        [_, _, _, kind], _measurements, %{tenant_id: ^tenant_id} = metadata, _config ->
          send(test_pid, {kind, metadata})

        _event, _measurements, _metadata, _config ->
          :ok
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  # A step that changes nothing and cannot stream (`Runner.plan_body/4`):
  # added to an append-only pipeline whose test is about the held path.
  def holds,
    do: %{
      "type" => "body",
      "action" => "regex_replace",
      "pattern" => "(?!)",
      "replacement" => ""
    }

  def update_settings(tenant, attrs) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  def path_condition(path),
    do: %{"type" => "path", "pattern" => path, "operator" => "equals"}

  def create_pipeline(tenant, conditions, transformations, extra \\ %{}) do
    %{
      tenant_id: tenant.id,
      name: "rewrite #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: conditions,
      response_transformations: transformations
    }
    |> Map.merge(extra)
    |> insert_pipeline()

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  def start_upstream(response) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          _ = :gen_tcp.recv(sock, 0, 2_000)
          :gen_tcp.send(sock, response)
          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  def exchange(tenant, response) do
    upstream_port = start_upstream(response)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    assert Task.await(task, 3_000) == :ok
    [head, body] = :binary.split(response, "\r\n\r\n")
    {head, body}
  end

  def recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  def allow_transformations(tenant, attrs \\ %{}),
    do: update_settings(tenant, Map.merge(%{body_transformations_enabled: true}, attrs))

  def body_op(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  # The instance's held-bytes budget set to `bytes` for this test. Every
  # test that holds a body claims from it: call it from an `async: false`
  # module only, so no other test holds a body meanwhile.
  def with_held_bytes_limit(bytes) do
    before = HeldBytesBudget.set_limit(bytes)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)
  end

  def upstream_response(body, extra \\ "") do
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" <>
      extra <> "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  def declared_length(head) do
    [_, n] = Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head)
    String.to_integer(n)
  end

  # A spy on GET /orders with these response assertions.
  def create_spy(tenant, assertions) do
    {:ok, spy} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "spy #{System.unique_integer([:positive])}",
        type: :spy,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => Map.put(path_condition("/orders"), "enabled", true)
        },
        assertions: %{"combinator" => "and", "groups" => [], "assertions" => assertions}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    spy
  end

  def body_contains(value),
    do: %{
      "id" => "body-#{System.unique_integer([:positive])}",
      "type" => "response_body",
      "operator" => "contains",
      "value" => value,
      "enabled" => true
    }

  def header_equals(name, value),
    do: %{
      "id" => "header-#{System.unique_integer([:positive])}",
      "type" => "response_header",
      "header_name" => name,
      "operator" => "equals",
      "value" => value,
      "enabled" => true
    }

  def spy_result(head) do
    case Regex.run(~r/\r\nalternera-test-result:\s*(\S+)/i, head) do
      [_, result] -> result
      nil -> flunk("no spy result header in #{inspect(head)}")
    end
  end

  def dechunk(body), do: dechunk(body, [])

  defp dechunk(body, acc) do
    [size_line, rest] = :binary.split(body, "\r\n")

    case String.to_integer(size_line, 16) do
      0 ->
        IO.iodata_to_binary(Enum.reverse(acc))

      size ->
        <<chunk::binary-size(^size), "\r\n", rest::binary>> = rest
        dechunk(rest, [chunk | acc])
    end
  end
end
