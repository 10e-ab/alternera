defmodule Alternera.Proxy.Streaming.H1PoolForwarderPipelineRequestShapeTest do
  @moduledoc """
  What a pipeline may do to the shape of the HTTP/1.1 request the
  upstream receives. A Transform step's header names and its rewritten path are the
  author's text, some of it filled in from the request at run time, and the
  forwarder writes them into the request head of a pooled upstream
  connection. A framing header the body pump does not follow, a header name
  that is not a name, or a target with a space in it would make the upstream
  read a different request than the one the proxy sent.

  Every pipeline here also adds `X-Rule: applied`, and every test asserts it
  arrived: without that, a pipeline that never matched would pass the "is not on
  the wire" assertions.
  """
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Repo

  @ok "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"

  # An upstream that hands the request head it received to the test.
  defp start_capturing_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      send(parent, {:upstream_head, read_head(sock, <<>>)})
      :gen_tcp.send(sock, @ok)
      :gen_tcp.close(sock)
    end)

    port
  end

  defp read_head(sock, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, _rest] ->
        head

      [_] ->
        case :gen_tcp.recv(sock, 0, 2_000) do
          {:ok, bytes} -> read_head(sock, acc <> bytes)
          {:error, _reason} -> acc
        end
    end
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)

    {client_sock, task}
  end

  # Sends `request` through a forwarder whose tenant has one pipeline carrying
  # `transformations`, and returns the head the upstream received as
  # `{request_line, [header_line]}`.
  defp upstream_head_with_rule(transformations, request_fun) do
    tenant = create_tenant()
    upstream_port = start_capturing_upstream()

    marker = %{"type" => "headers", "add" => %{"X-Rule" => "applied"}}

    rule =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "request shape",
        host_pattern: "127.0.0.1",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => upstream_port}],
        enabled: true,
        priority: 10,
        request_transformations: [marker]
      })

    # Written past the resource, the way a pipeline stored before
    # `Plugins.Rewrite.init/1` checked names and paths sits in
    # the table. The transformations under test are a step of their own:
    # the marker step applies whether or not theirs is refused when the
    # pipeline is prepared.
    # Both under `continue` in Before, as the migration stores older steps;
    # an Upstream Implementation, as the sections migration stores a
    # terminal pipeline.
    Repo.query!(
      ~s(UPDATE pipelines SET "before" = $1, "implementation" = $2, "after" = $3 WHERE id = $4),
      [
        [
          %{
            "plugin" => "rewrite",
            "on_error" => "continue",
            "settings" => %{"rewrites" => [marker]}
          },
          %{
            "plugin" => "rewrite",
            "on_error" => "continue",
            "settings" => %{"rewrites" => transformations}
          }
        ],
        [%{"id" => "upstream", "type" => "upstream"}],
        [],
        Ecto.UUID.dump!(rule.id)
      ]
    )

    Pipelines.Engine.clear_cache(tenant.id)

    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client_sock, request_fun.("127.0.0.1:#{upstream_port}"))

    assert_receive {:upstream_head, head}, 5_000
    _ = :gen_tcp.recv(client_sock, 0, 2_000)
    # Close before awaiting: the forwarder's lingering close waits up to
    # 500 ms for the client to close first, and every call here paid it.
    :ok = :gen_tcp.close(client_sock)
    Task.await(task, 5_000)

    [request_line | headers] = String.split(head, "\r\n")
    assert "X-Rule: applied" in headers, "the rule did not apply; upstream got: #{inspect(head)}"

    {request_line, headers}
  end

  defp get(path \\ "/original"),
    do: &"GET #{path} HTTP/1.1\r\nHost: #{&1}\r\nConnection: close\r\n\r\n"

  defp post(body) do
    &("POST /original HTTP/1.1\r\nHost: #{&1}\r\ncontent-length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body)
  end

  defp named(headers, name) do
    Enum.filter(headers, fn line ->
      line |> String.split(":", parts: 2) |> hd() |> String.trim() |> String.downcase() == name
    end)
  end

  describe "framing headers, in whatever case the rule writes them" do
    @describetag :capture_log

    test "a rule cannot replace Content-Length" do
      for action <- ["add", "set", "modify"] do
        {_line, headers} =
          upstream_head_with_rule(
            [%{"type" => "headers", action => %{"Content-Length" => "0"}}],
            post("hello")
          )

        assert named(headers, "content-length") == ["content-length: 5"],
               "#{action}: #{inspect(headers)}"
      end
    end

    test "a rule cannot add Transfer-Encoding or Content-Length to a request without a body" do
      {_line, headers} =
        upstream_head_with_rule(
          [
            %{
              "type" => "headers",
              "add" => %{"Transfer-Encoding" => "chunked", "CONTENT-LENGTH" => "10"}
            }
          ],
          get()
        )

      assert named(headers, "transfer-encoding") == []
      assert named(headers, "content-length") == []
    end

    test "a rule cannot remove Content-Length" do
      {_line, headers} =
        upstream_head_with_rule(
          [%{"type" => "headers", "remove" => ["Content-Length"]}],
          post("hello")
        )

      assert named(headers, "content-length") == ["content-length: 5"]
    end
  end

  describe "header names" do
    @describetag :capture_log

    test "a name that is not a token does not reach the upstream" do
      {_line, headers} =
        upstream_head_with_rule(
          [
            %{
              "type" => "headers",
              "add" => %{
                "X-Fine" => "yes",
                "X Space" => "no",
                "X-Colon: y" => "no",
                "Content-Length " => "7",
                "" => "no"
              }
            }
          ],
          get()
        )

      # The step is refused whole when the pipeline is prepared, so its
      # valid header does not arrive either.
      refute "X-Fine: yes" in headers
      refute Enum.any?(headers, &(&1 =~ "X Space"))
      refute Enum.any?(headers, &(&1 =~ "X-Colon"))
      refute Enum.any?(headers, &(String.downcase(&1) =~ "content-length"))
      refute Enum.any?(headers, &String.starts_with?(&1, ":"))
    end

    test "a rule's header keeps the case it was written in" do
      {_line, headers} =
        upstream_head_with_rule(
          [%{"type" => "headers", "add" => %{"X-Custom-Header" => "v"}}],
          get()
        )

      assert "X-Custom-Header: v" in headers
    end
  end

  describe "the request target" do
    @describetag :capture_log

    test "a rewritten path reaches the upstream" do
      {line, _headers} =
        upstream_head_with_rule(
          [%{"type" => "path", "action" => "rewrite", "value" => "/rewritten"}],
          get()
        )

      assert line == "GET /rewritten HTTP/1.1"
    end

    test "a rewritten path with a space or a control character is not used" do
      for value <- ["/a b", "/a\tb", "/a" <> <<0x7F>> <> "b", "/a\u0001b"] do
        {line, _headers} =
          upstream_head_with_rule(
            [%{"type" => "path", "action" => "rewrite", "value" => value}],
            get()
          )

        assert line == "GET /original HTTP/1.1", "#{inspect(value)}: #{inspect(line)}"
      end
    end

    # The path is a template: what a variable resolves to is the client's.
    test "a prefix that would put a space into the target is not used" do
      {line, _headers} =
        upstream_head_with_rule(
          [%{"type" => "path", "action" => "prefix", "value" => "/pre fix"}],
          get()
        )

      assert line == "GET /original HTTP/1.1"
    end
  end
end
