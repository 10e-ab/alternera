defmodule AlterneraProxy.Proxy.Streaming.H1ResponseCacheStreamingTest do
  @moduledoc """
  The response cache at the HTTP/1.1 door with streamed bodies (spec 062
  S4, FR-036–FR-039a): the body reaches the client as it arrives and the
  cache keeps a copy beside it (a file past the spill threshold); a hit
  streams the copy back, trailers included. The copy is dropped past the
  body limit, when the client goes away, when the upstream breaks off and
  when a streamed body step fails; the client's response is the same
  either way. The plain path (no body steps), the streamed path (a Map
  step over the array in After) and the held path (a step that holds)
  each keep the upstream's body, never After's output (A1).
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Flight
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache

  @store "pages"

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    on_exit(fn -> File.rm_rf(ResponseFill.cache_dir(tenant.id)) end)
    %{tenant: tenant}
  end

  defp pipeline!(tenant, cache_extra \\ %{}, sections \\ %{}) do
    cache =
      Map.update!(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"store" => @store, "limits" => %{"spill_threshold_bytes" => 1024}},
          "id" => "rc",
          "steps" => [%{"id" => "up", "type" => "upstream"}]
        },
        "settings",
        &Map.merge(&1, cache_extra)
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "response cache",
          host_pattern: "127.0.0.1",
          enabled: true,
          implementation: [cache]
        },
        sections
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # -- the upstream -----------------------------------------------------------

  # An upstream that answers each request with `first`, then, once told
  # (`:go`, or at once when `gate?` is false), `rest`; `framing` is
  # `:chunked` (with `trailers`), `:length`, or `{:truncate, n}`: a length
  # of n bytes more than it sends before closing.
  defp upstream(first, rest, opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    counter = :counters.new(1, [])
    parent = self()

    opts =
      Keyword.merge([framing: :chunked, gate?: false, trailers: [], type: "text/plain"], opts)

    pid = spawn_link(fn -> serve(listener, counter, parent, first, rest, opts) end)
    %{port: port, counter: counter, pid: pid}
  end

  defp serve(listener, counter, parent, first, rest, opts) do
    case :gen_tcp.accept(listener, 20_000) do
      {:ok, sock} ->
        {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)
        :counters.add(counter, 1, 1)
        type = "Content-Type: #{opts[:type]}\r\n"

        case opts[:framing] do
          :chunked ->
            :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\n#{type}Transfer-Encoding: chunked\r\n\r\n")
            :gen_tcp.send(sock, chunk(first))
            gate(opts, parent)
            trailers = Enum.map_join(opts[:trailers], fn {k, v} -> "#{k}: #{v}\r\n" end)
            :gen_tcp.send(sock, chunk(rest) <> "0\r\n" <> trailers <> "\r\n")

          :length ->
            length = byte_size(first) + byte_size(rest)
            :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\n#{type}Content-Length: #{length}\r\n\r\n")
            :gen_tcp.send(sock, first)
            gate(opts, parent)
            :gen_tcp.send(sock, rest)

          {:truncate, missing} ->
            length = byte_size(first) + byte_size(rest) + missing
            :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\n#{type}Content-Length: #{length}\r\n\r\n")
            :gen_tcp.send(sock, first <> rest)
        end

        :gen_tcp.close(sock)
        serve(listener, counter, parent, first, rest, opts)

      _closed ->
        :ok
    end
  end

  defp chunk(<<>>), do: ""
  defp chunk(bytes), do: Integer.to_string(byte_size(bytes), 16) <> "\r\n" <> bytes <> "\r\n"

  defp gate(opts, parent) do
    if opts[:gate?] do
      send(parent, {:upstream_waiting, self()})

      receive do
        :go -> :ok
      after
        10_000 -> :ok
      end
    end
  end

  defp calls(%{counter: counter}), do: :counters.get(counter, 1)

  # -- the client -------------------------------------------------------------

  defp open(tenant, up, path \\ "/big") do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound,
          tenant_id: tenant.id,
          upstream_scheme: :http
        )
      end)

    :ok = :gen_tcp.controlling_process(inbound, task.pid)

    :ok =
      :gen_tcp.send(
        client,
        "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{up.port}\r\nConnection: close\r\n\r\n"
      )

    {client, task}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _closed -> acc
    end
  end

  # Reads until `n` bytes of the response arrived.
  defp recv_at_least(sock, n, acc \\ <<>>) do
    if byte_size(acc) >= n do
      acc
    else
      {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
      recv_at_least(sock, n, acc <> bytes)
    end
  end

  defp exchange(tenant, up, path \\ "/big") do
    {client, task} = open(tenant, up, path)
    response = drain(client)
    Task.await(task, 10_000)
    parse(response)
  end

  defp parse(response) do
    [head, body] = :binary.split(response, "\r\n\r\n")
    chunked? = head =~ ~r/transfer-encoding: chunked/i
    {body, trailers} = if chunked?, do: dechunk(body), else: {body, ""}
    %{head: head, body: body, trailers: trailers, chunked?: chunked?}
  end

  defp dechunk(data, acc \\ []) do
    [size_line, rest] = :binary.split(data, "\r\n")
    size = size_line |> String.split(";") |> hd() |> String.to_integer(16)

    if size == 0 do
      {IO.iodata_to_binary(acc), rest}
    else
      <<piece::binary-size(^size), "\r\n", rest::binary>> = rest
      dechunk(rest, [acc, piece])
    end
  end

  defp entries(tenant), do: Store.list_keys(tenant.id, {:named, @store}).keys

  # The entry, once the door has written it (it does so as the body ends,
  # which can trail the client's last byte on a loaded machine).
  defp stored_body(tenant, attempts \\ 40) do
    case entries(tenant) do
      [%{stored_key: key}] ->
        {:ok, %{value: value}} = Store.lookup(tenant.id, {:named, @store}, key)
        value["body"]

      [] when attempts > 0 ->
        Process.sleep(50)
        stored_body(tenant, attempts - 1)
    end
  end

  defp cache_files(tenant) do
    tenant.id
    |> ResponseFill.cache_dir()
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
  end

  # The forwarder has finished with the request and the store with its write.
  defp settle, do: Process.sleep(100)

  # A function, not an attribute: a large literal makes the compile crawl.
  defp big, do: :binary.copy("0123456789abcdef", 131_072)
  @pad String.duplicate("x", 24)

  # -- the plain path -----------------------------------------------------------

  test "a chunked miss streams to the client before the upstream ends; the hit is identical",
       %{tenant: t} do
    pipeline!(t)
    {first, rest} = String.split_at(big(), 65_536)
    up = upstream(first, rest, gate?: true)

    {client, task} = open(t, up)
    # The first piece arrives while the upstream still holds the rest.
    early = recv_at_least(client, 60_000)
    assert_receive {:upstream_waiting, upstream}
    send(upstream, :go)
    miss = parse(early <> drain(client))
    Task.await(task, 10_000)
    assert miss.body == big()

    settle()
    assert {:file, path, size} = stored_body(t)
    assert size == byte_size(big())
    assert [^path] = cache_files(t)

    hit = exchange(t, up)
    assert calls(up) == 1
    assert hit.head =~ "Age:"
    assert hit.head =~ "Content-Length: #{byte_size(big())}"
    assert hit.body == big()
  end

  test "a length-delimited body is kept in a file and served back whole", %{tenant: t} do
    pipeline!(t)
    {first, rest} = String.split_at(big(), 100_000)
    up = upstream(first, rest, framing: :length)

    assert exchange(t, up).body == big()
    settle()
    assert {:file, _path, _size} = stored_body(t)
    assert exchange(t, up).body == big()
    assert calls(up) == 1
  end

  test "trailers are kept and sent with the hit, chunked", %{tenant: t} do
    pipeline!(t)
    up = upstream("hello ", "world", trailers: [{"X-Checksum", "abc"}])

    miss = exchange(t, up)
    assert miss.body == "hello world"
    settle()

    hit = exchange(t, up)
    assert calls(up) == 1
    assert hit.chunked?
    assert hit.body == "hello world"
    # The upstream's trailer names come lower-cased from the chunked
    # decoder (`H1ChunkedDecoder`), as the recording keeps them.
    assert hit.trailers =~ ~r/x-checksum: abc/i
  end

  test "over max_body_bytes the client gets the whole body and nothing is kept",
       %{tenant: t} do
    pipeline!(t, %{"limits" => %{"spill_threshold_bytes" => 1024, "max_body_bytes" => 100_000}})
    {first, rest} = String.split_at(big(), 65_536)
    up = upstream(first, rest)

    assert exchange(t, up).body == big()
    settle()
    assert entries(t) == []
    assert cache_files(t) == []
    assert exchange(t, up).body == big()
    assert calls(up) == 2
  end

  test "a client that goes away mid-body leaves nothing stored", %{tenant: t} do
    pipeline!(t)
    {first, rest} = String.split_at(big(), 65_536)
    up = upstream(first, rest, gate?: true)

    {client, task} = open(t, up)
    _early = recv_at_least(client, 30_000)
    :gen_tcp.close(client)
    assert_receive {:upstream_waiting, upstream}
    send(upstream, :go)
    Task.await(task, 10_000)
    settle()

    assert entries(t) == []
    assert cache_files(t) == []
  end

  test "an upstream that breaks off leaves nothing stored", %{tenant: t} do
    pipeline!(t)
    up = upstream("part", "ial", framing: {:truncate, 100})

    _cut = exchange(t, up)
    settle()
    assert entries(t) == []
    _cut = exchange(t, up)
    assert calls(up) == 2
  end

  test "a hit outlives its entry: eviction during a long download does not cut it",
       %{tenant: t} do
    pipeline!(t)
    up = upstream(big(), "", framing: :length)
    assert exchange(t, up).body == big()
    settle()
    assert [_file] = cache_files(t)

    {client, task} = open(t, up)
    early = recv_at_least(client, 1_000)
    # The entry goes (as an eviction releases its file).
    {:ok, 1} = Store.clear(t.id, {:named, @store})
    assert cache_files(t) == []
    hit = parse(early <> drain(client))
    Task.await(task, 10_000)
    assert hit.body == big()
    assert calls(up) == 1
  end

  test "an upstream that fails before its head ends the flight at once", %{tenant: t} do
    pipeline!(t, %{"key" => "page"})
    # A port nothing listens on: the dial fails, no response head comes.
    {:ok, closed} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(closed)
    :gen_tcp.close(closed)

    {client, task} = open(t, %{port: port})
    assert drain(client) =~ "HTTP/1.1 502"
    Task.await(task, 10_000)

    # Nobody leads the key any more: the next miss leads at once.
    flight_key = {t.id, {:named, @store}, "$cache/rc/page\n"}
    leader = {self(), make_ref()}
    assert :lead = Flight.join(flight_key, leader, 0)
    Flight.abandon(flight_key, leader)
  end

  # The decision runs in a task (`PhaseTask`); the connection, which
  # outlives it, leads the flight. A miss that comes while the first
  # response is still streaming waits for its entry instead of calling the
  # upstream again.
  test "a miss while the first response streams waits for its entry", %{tenant: t} do
    pipeline!(t, %{"key" => "page"})
    {first, rest} = String.split_at(big(), 65_536)
    up = upstream(first, rest, gate?: true)

    {client, task} = open(t, up)
    early = recv_at_least(client, 60_000)
    assert_receive {:upstream_waiting, upstream}

    {waiter, waiter_task} = open(t, up)
    flight_key = {t.id, {:named, @store}, "$cache/rc/page\n"}

    assert wait_for_waiters(flight_key) == 1,
           "the second miss did not wait on the first one's flight"

    send(upstream, :go)
    miss = parse(early <> drain(client))
    Task.await(task, 10_000)
    hit = parse(drain(waiter))
    Task.await(waiter_task, 10_000)

    assert miss.body == big()
    assert hit.body == big()
    assert hit.head =~ "Age:"
    assert calls(up) == 1
  end

  defp wait_for_waiters(flight_key, attempts \\ 40) do
    case Flight.waiters(flight_key) do
      0 when attempts > 0 ->
        Process.sleep(50)
        wait_for_waiters(flight_key, attempts - 1)

      count ->
        count
    end
  end

  # -- the streamed path (a Map step in After streams the array) ---------------

  @map_after %{
    after: [
      %{
        "id" => "m",
        "plugin" => "map",
        "settings" => %{
          "each" => "",
          "fields" => [%{"to" => "id", "from" => "Id"}]
        }
      }
    ]
  }

  test "a streamed After transforms miss and hit alike; the copy is the upstream's",
       %{tenant: t} do
    pipeline!(t, %{}, @map_after)
    up = upstream(~s([{"Id":1},), ~s({"Id":2}]), type: "application/json")

    miss = exchange(t, up)
    assert miss.body == ~s([{"id":1},{"id":2}])
    settle()
    assert stored_body(t) == ~s([{"Id":1},{"Id":2}])

    hit = exchange(t, up)
    assert calls(up) == 1
    assert hit.body == ~s([{"id":1},{"id":2}])
  end

  # Past the tenant's 1 MiB hold a hit's body is not read into memory for
  # After: it goes through the streamed step's filters (FR-039a).
  test "a large hit goes through a streamed After as the miss did", %{tenant: t} do
    pipeline!(t, %{}, @map_after)
    upstream_body = "[" <> Enum.map_join(1..50_000, ",", &~s({"Id":#{&1},"pad":"#{@pad}"})) <> "]"
    expected = "[" <> Enum.map_join(1..50_000, ",", &~s({"id":#{&1}})) <> "]"
    assert byte_size(upstream_body) > 1_048_576
    {first, rest} = String.split_at(upstream_body, 65_536)
    up = upstream(first, rest, type: "application/json")

    assert exchange(t, up).body == expected
    settle()
    assert {:file, _path, _size} = stored_body(t)

    # The steps' output is a spool the recording keeps a link of: it goes
    # only after the recording is emitted.
    log = capture_log(fn -> assert exchange(t, up).body == expected end)
    refute log =~ "cannot be kept"
    assert calls(up) == 1
  end

  # A hit's streamed step that fails before anything went out: the client
  # gets the pipeline error answer (spec 065), as for an upstream's body.
  test "a large hit whose streamed step fails is answered with the error answer",
       %{tenant: t} do
    pipeline = pipeline!(t, %{}, @map_after)
    upstream_body = "[" <> Enum.map_join(1..50_000, ",", &~s({"Id":#{&1},"pad":"#{@pad}"})) <> "]"
    {first, rest} = String.split_at(upstream_body, 65_536)
    up = upstream(first, rest, type: "application/json")

    assert exchange(t, up).body =~ ~s([{"id":1},)
    settle()
    assert {:file, _path, _size} = stored_body(t)

    fails = %{
      "id" => "s",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|
      }
    }

    pipeline
    |> Ash.Changeset.for_update(:update, %{after: [fails]})
    |> Ash.update!(authorize?: false, tenant: t.id)

    Pipelines.Engine.clear_cache(t.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(t.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(t.id)

    {client, task} = open(t, up)
    response = drain(client)
    Task.await(task, 10_000)

    assert calls(up) == 1
    assert response =~ ~r/^HTTP\/1.1 502/
    assert response =~ ~s({"error":{"code":"script_error")
  end

  test "a streamed step that fails leaves nothing stored", %{tenant: t} do
    pipeline!(t, %{}, @map_after)
    up = upstream(~s([{"Id":1},), ~s({"Id" 2}]), type: "application/json")

    {client, task} = open(t, up)
    cut = drain(client)
    Task.await(task, 10_000)
    refute String.ends_with?(cut, "0\r\n\r\n")
    settle()
    assert entries(t) == []
  end

  # -- the held path ---------------------------------------------------------

  test "a held After step: the copy is the upstream's body", %{tenant: t} do
    # A regex replace cannot stream (`Runner.plan_body/4`): the body is held.
    holds = %{
      "id" => "h",
      "plugin" => "transform",
      "settings" => %{
        "actions" => [
          %{"action" => "append", "value" => "!"},
          %{"action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
        ]
      }
    }

    pipeline!(t, %{}, %{after: [holds]})
    up = upstream("held ", "body")

    assert exchange(t, up).body == "held body!"
    settle()
    assert stored_body(t) == "held body"
    assert exchange(t, up).body == "held body!"
    assert calls(up) == 1
  end
end
