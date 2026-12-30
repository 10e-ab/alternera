defmodule Alternera.Assistant.Agent.SseTest do
  @moduledoc """
  What a model server answers is read up to a bound: a tenant chooses the
  server, and the memory is the node's.
  """
  # async: false — one test counts the node's connection pools.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Assistant.Agent.Sse

  # A server that answers one connection with `head` and then `piece` for
  # as long as the client reads, at most `pieces` times.
  defp server(head, piece, pieces) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test = self()

    pid =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
        send(test, {:request, request})
        :ok = :gen_tcp.send(socket, head)

        sent = Enum.find(1..pieces//1, pieces, fn _n -> :gen_tcp.send(socket, piece) != :ok end)
        send(test, {:sent, sent})
        :gen_tcp.close(socket)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  @head "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n"
  @mib String.duplicate("a", 1024 * 1024)

  defp url(port), do: "http://127.0.0.1:#{port}/v1/x"
  defp collect(event, data, acc), do: [{event, data} | acc]

  for {name, opts} <- [{"a pool", []}, {"a checked address", [server_name: "model.example"]}] do
    describe "through #{name}" do
      @opts opts

      test "an event that never ends is given up on" do
        port = server(@head <> "data: ", @mib, 64)

        capture_log(fn ->
          assert {:error, {:too_large, _bytes}} =
                   Sse.post(url(port), [], %{}, [], &collect/3, @opts)
        end)

        assert_receive {:sent, sent}, 5_000
        assert sent < 64
      end

      test "so is a model list that never ends" do
        port = server(@head, @mib, 64)

        capture_log(fn ->
          assert {:error, {:too_large, _bytes}} =
                   Sse.get_model_ids(url(port), [], req_options: @opts)
        end)

        assert_receive {:sent, sent}, 5_000
        assert sent < 64
      end

      test "events and a model list are read" do
        port = server(@head, "event: a\ndata: {\"n\":1}\n\ndata: [DONE]\n\n", 1)

        assert {:ok, [{nil, "[DONE]"}, {"a", %{"n" => 1}}]} =
                 Sse.post(url(port), [{"x-key", "k"}], %{q: 1}, [], &collect/3, @opts)

        assert_receive {:request, request}
        assert request =~ "x-key: k"
        assert request =~ "POST /v1/x HTTP/1.1"

        if name = @opts[:server_name], do: assert(request =~ ~r/host: #{name}/i)

        head = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nconnection: close\r\n\r\n"
        port = server(head, ~s({"data":[{"id":"m1"},{"id":"m2"}]}), 1)

        assert {:ok, ["m1", "m2"]} =
                 Sse.get_model_ids(url(port), [], params: [limit: 5], req_options: @opts)

        assert_receive {:request, "GET /v1/x?limit=5 HTTP/1.1" <> _rest}
      end

      test "a compressed model list is not unpacked" do
        body = :zlib.gzip(~s({"data":[{"id":"m1"}]}))
        head = "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-encoding: gzip\r\n\r\n"
        port = server(head, body, 1)

        capture_log(fn ->
          assert {:error, {:http, 200, _body}} =
                   Sse.get_model_ids(url(port), [], req_options: @opts)
        end)
      end

      test "a refusal is told with its status, a closed port as unreachable" do
        port = server("HTTP/1.1 401 No\r\nconnection: close\r\n\r\n", "bad key", 1)

        capture_log(fn ->
          assert {:error, {:http, 401, "bad key"}} =
                   Sse.post(url(port), [], %{}, [], &collect/3, @opts)

          assert {:error, {:unreachable, %Req.TransportError{reason: :econnrefused}}} =
                   Sse.post("http://127.0.0.1:1/v1", [], %{}, [], &collect/3, @opts)
        end)
      end
    end
  end

  # Req starts a pool, never stopped, for each new set of `connect_options`.
  test "a checked address starts no connection pool for its name" do
    pools = fn -> DynamicSupervisor.count_children(Req.FinchSupervisor).active end
    port = server(@head, ~s({"data":[]}), 1)
    before = pools.()

    name = "m#{System.unique_integer([:positive])}.example"
    assert {:ok, []} = Sse.get_model_ids(url(port), [], req_options: [server_name: name])
    assert pools.() == before
  end
end
