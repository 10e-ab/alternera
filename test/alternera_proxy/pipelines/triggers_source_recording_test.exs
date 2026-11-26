defmodule AlterneraProxy.Pipelines.TriggersSourceRecordingTest do
  @moduledoc """
  What a source trigger's `record_source_calls` records of its source's
  own calls: the context `Triggers.Source.context/4` builds, used as a
  source uses it (`Outbound.call/3` as the trigger's proxy user), through
  the real forward side to an upstream on a local port, and the rows the
  recording wrote.

  async: false — the forward side's rows are written by the application's
  recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Triggers.Source
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Test.SourceRecordingPlugin
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000

  @capabilities %{max_batch: 10, max_wait_ms: 1_000, max_hold_ms: 60_000}

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    # A recorded source call keeps its trace off the wire even where the
    # tenant sends it on every call.
    tenant = set_tenant!(tenant, %{pipeline_calls_send_traceparent: true})

    user =
      create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{tenant: tenant, user: user, upstream: start_upstream()}
  end

  # The calls a consumer makes, each under its own path: an empty receive,
  # one that brought messages, a settle, and a receive that failed.
  defp consumer_calls(ctx, level) do
    trigger_id = Ecto.UUID.generate()

    context =
      Source.context(
        %{
          id: trigger_id,
          tenant_id: ctx.tenant.id,
          proxy_user_id: ctx.user.id,
          source: "source_recording_test",
          source_settings: %{},
          record_source_calls: level
        },
        SourceRecordingPlugin,
        [],
        @capabilities
      )

    prefix = "/#{level}-#{System.unique_integer([:positive])}"

    for {method, path} <- [
          {"GET", "/empty/receive"},
          {"GET", "/full/receive"},
          {"POST", "/settle"},
          {"GET", "/failed/receive"}
        ] do
      request = %{method: method, url: url(ctx, prefix <> path), headers: [], body: ""}

      assert {:ok, %{}} =
               Outbound.call(context, request, as: {:proxy_user, ctx.user.id}, timeout_ms: 5_000)
    end

    %{prefix: prefix, trigger_id: trigger_id}
  end

  defp url(ctx, path), do: "http://127.0.0.1:#{ctx.upstream.port}#{path}"

  # A call recorded the ordinary way, after the others: once its row is in,
  # so are theirs, whatever was left out.
  defp marker(ctx, prefix) do
    request = %{method: "GET", url: url(ctx, prefix <> "/marker"), headers: [], body: ""}

    assert {:ok, %{}} =
             Outbound.call(
               %{tenant_id: ctx.tenant.id, time_left_ms: 5_000},
               request,
               as: {:proxy_user, ctx.user.id}
             )

    rows(ctx.tenant.id, prefix, &Enum.any?(&1, fn row -> row.path == "/marker" end))
  end

  defp rows(tenant_id, prefix, done?, attempts \\ 150) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT url, trace_id, proxy_user_id, status_code FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(tenant_id), "%" <> prefix <> "/%"]
      )

    rows =
      Enum.map(rows, fn [url, trace, user, status] ->
        %{
          path: url |> URI.parse() |> Map.fetch!(:path) |> String.replace_prefix(prefix, ""),
          trace_id: trace && Ecto.UUID.load!(trace),
          proxy_user_id: user && Ecto.UUID.load!(user),
          status: status
        }
      end)

    cond do
      done?.(rows) ->
        rows

      attempts > 0 ->
        Process.sleep(20)
        rows(tenant_id, prefix, done?, attempts - 1)

      true ->
        flunk("the recorded rows under #{prefix} never came: #{inspect(rows)}")
    end
  end

  defp paths(rows), do: rows |> Enum.map(& &1.path) |> Enum.sort()

  test "off records none of the source's calls", ctx do
    %{prefix: prefix} = consumer_calls(ctx, :off)

    assert paths(marker(ctx, prefix)) == ["/marker"]
  end

  test "messages records every call but the receive that brought nothing", ctx do
    %{prefix: prefix, trigger_id: trigger_id} = consumer_calls(ctx, :messages)

    rows = marker(ctx, prefix)

    assert paths(rows) == ["/failed/receive", "/full/receive", "/marker", "/settle"]

    # In the trigger's trace, as its proxy user.
    for row <- rows, row.path != "/marker" do
      assert row.trace_id == trigger_id
      assert row.proxy_user_id == ctx.user.id
    end
  end

  test "all records every call, the empty receive too, in the trigger's trace", ctx do
    %{prefix: prefix, trigger_id: trigger_id} = consumer_calls(ctx, :all)

    rows = marker(ctx, prefix)

    assert paths(rows) ==
             ["/empty/receive", "/failed/receive", "/full/receive", "/marker", "/settle"]

    assert rows |> Enum.reject(&(&1.path == "/marker")) |> Enum.map(& &1.trace_id) |> Enum.uniq() ==
             [trigger_id]

    # The trace stays the proxy's: no traceparent reached the broker,
    # though the tenant sends one on every other call.
    requests = drain_upstream_requests()
    assert Enum.any?(requests, &(&1 =~ "/empty/receive "))

    for request <- requests, not (request =~ "/marker ") do
      refute request =~ ~r/^traceparent:/im
    end
  end

  # A source's call carries no caller's token, so nothing stamped can be in
  # it: its row names no part a secret was written to, where it once read
  # "URL, request headers, request body" for an SQS receive.
  test "a recorded call names no part as holding a secret", ctx do
    %{prefix: prefix} = consumer_calls(ctx, :all)
    marker(ctx, prefix)

    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT metadata FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(ctx.tenant.id), "%" <> prefix <> "/%"]
      )

    assert length(rows) == 5

    for [metadata] <- rows do
      assert ExchangeMetadata.get(metadata, :secrets) == []
    end
  end

  test "a source whose check raises has the call recorded", ctx do
    context =
      Source.context(
        %{
          id: Ecto.UUID.generate(),
          tenant_id: ctx.tenant.id,
          proxy_user_id: ctx.user.id,
          source: "source_recording_test",
          source_settings: %{},
          record_source_calls: :messages
        },
        SourceRecordingPlugin,
        [],
        @capabilities
      )

    prefix = "/raises-#{System.unique_integer([:positive])}"
    request = %{method: "GET", url: url(ctx, prefix <> "/receive-raises"), headers: [], body: ""}

    assert {:ok, %{}} =
             Outbound.call(context, request, as: {:proxy_user, ctx.user.id}, timeout_ms: 5_000)

    assert "/receive-raises" in paths(marker(ctx, prefix))
  end

  describe "record_exchange/2" do
    test "off and a spec without the setting record nothing; all records" do
      assert Source.record_exchange(%{record_source_calls: :off}, SourceRecordingPlugin) == false
      assert Source.record_exchange(%{}, SourceRecordingPlugin) == false
      assert Source.record_exchange(%{record_source_calls: :all}, SourceRecordingPlugin) == true
    end

    test "messages names the source module that tells an empty receive" do
      assert Source.record_exchange(%{record_source_calls: :messages}, SourceRecordingPlugin) ==
               {:unless_empty_receive, SourceRecordingPlugin.Source}
    end

    test "an unrecorded context carries no trace" do
      context =
        Source.context(
          %{
            id: Ecto.UUID.generate(),
            tenant_id: "t",
            proxy_user_id: "u",
            source: "x",
            source_settings: %{},
            record_source_calls: :off
          },
          SourceRecordingPlugin,
          [],
          @capabilities
        )

      assert context.record_exchange == false
      refute Map.has_key?(context, :trace_id)
    end
  end

  describe "the response probe" do
    alias AlterneraProxy.Proxy.Streaming.Recording

    test "a source's call keeps the answer's first bytes whatever the tee keeps" do
      # No body storage config: the tee only counts size.
      acc =
        Recording.start_stream(
          record_exchange: {:unless_empty_receive, SourceRecordingPlugin.Source}
        )
        |> Recording.capture_response_data("[")
        |> Recording.capture_response_data("]")

      assert acc.response_probe == "[]"

      big = Recording.capture_response_data(acc, :binary.copy("x", 65_536))
      assert big.response_probe == :overflow
    end

    test "any other recording keeps none" do
      for record <- [true, false, nil] do
        acc =
          [record_exchange: record]
          |> Recording.start_stream()
          |> Recording.capture_response_data("[]")

        assert acc.response_probe == nil
      end
    end

    test "the door's record_exchange follows the call's auth_info" do
      unless = {:unless_empty_receive, SourceRecordingPlugin.Source}

      assert Recording.record_exchange_of(nil) == true
      assert Recording.record_exchange_of(%{record_exchange: false}) == false
      assert Recording.record_exchange_of(%{record_exchange: unless}) == unless

      assert Recording.record_exchange_of(%{record_exchange: {:unless_empty_receive, "x"}}) ==
               true
    end
  end

  ## ── the upstream ─────────────────────────────────────────────────────

  # Answers `[]` to an empty receive, `[1]` to a full one, 500 to a failed
  # one and `{}` to anything else, and reports each request's head.
  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    pid = spawn_link(fn -> accept_loop(listener, parent) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    %{port: port}
  end

  defp accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn(fn -> serve(sock, parent) end)
        accept_loop(listener, parent)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(sock, parent) do
    head = read_head(sock, <<>>)
    send(parent, {:upstream_request, head})
    [line | _] = String.split(head, "\r\n")

    {status, body} =
      cond do
        line =~ "/empty/receive " -> {"200 OK", "[]"}
        line =~ "/full/receive " -> {"200 OK", "[1]"}
        line =~ "/failed/receive " -> {"500 Oops", "[]"}
        line =~ "/receive-raises " -> {"200 OK", "[]"}
        true -> {"200 OK", "{}"}
      end

    :gen_tcp.send(
      sock,
      "HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
    )

    :gen_tcp.close(sock)
  end

  defp read_head(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        _closed -> acc
      end
    end
  end

  defp drain_upstream_requests(acc \\ []) do
    receive do
      {:upstream_request, head} -> drain_upstream_requests([head | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
