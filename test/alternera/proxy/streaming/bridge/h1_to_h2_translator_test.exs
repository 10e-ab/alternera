defmodule Alternera.Proxy.Streaming.Bridge.H1ToH2TranslatorTest do
  @moduledoc """
  Contract test for `H1ToH2Translator` (feature 024 T041).

  Drives the translator against a real Bandit HTTP/2 upstream + a real
  `H2ConnectionHolder`. The test acts as the H1 inbound peer — it owns a
  loopback socket pair, hands one end to the translator, then reads the
  H1 response bytes off the other end.
  """

  # async: false — `setup` stops every holder in the global `H2HolderRegistry`,
  # which would kill the holders of H2 tests running at the same time.
  use ExUnit.Case, async: false

  alias Alternera.BodyStorage
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.Bridge.H1ToH2Translator
  alias Alternera.Proxy.Streaming.{H2FrameRouter, H2HolderRegistry, H2HpackCodecPair}

  setup do
    # The request path reads settings/pipelines and the dial gets recorded; own
    # both sandbox connections so neither depends on another test's owner.
    Alternera.TestHelpers.checkout_proxy_repos!()

    # Drain registry between tests.
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      if Process.alive?(pid) do
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    :ok
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "h2-upstream-echoed:" <> body)
    end
  end

  # Streams the response (no Content-Length). For a HEAD request the H2
  # upstream emits response HEADERS with END_STREAM and no body — the exact
  # "HEAD response without Content-Length" case the framing fix targets.
  defmodule LargePlug do
    @behaviour Plug

    @size 6 * 1024 * 1024

    def size, do: @size

    @impl Plug
    def init(opts), do: opts

    # 6 MiB in 64 KiB chunks, no content-length: more than the holder's
    # 4 MiB stream window.
    @impl Plug
    def call(conn, _opts) do
      conn = Plug.Conn.send_chunked(conn, 200)
      chunk = String.duplicate("x", 65_536)

      Enum.reduce(1..div(@size, 65_536), conn, fn _, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        conn
      end)
    end
  end

  # 200,000 bytes: `x`s, or a JSON object around `y`s on /json.
  defmodule SpoolSizedPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      body =
        case Keyword.get(opts, :kind, :text) do
          :text -> String.duplicate("x", 200_000)
          :json -> ~s({"data":") <> String.duplicate("y", 200_000) <> ~s("})
        end

      Plug.Conn.send_resp(conn, 200, body)
    end
  end

  defmodule HeadNoCLPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn = Plug.Conn.put_resp_content_type(conn, "text/plain")
      conn = Plug.Conn.send_chunked(conn, 200)
      # Actually emit a chunk so Bandit keeps the response in chunked mode
      # (an empty send_chunked is optimized to `content-length: 0`). The H2
      # response then carries NO content-length; for a HEAD request the body
      # is suppressed, yielding the no-Content-Length HEAD case under test.
      {:ok, conn} = Plug.Conn.chunk(conn, "would-be-body")
      conn
    end
  end

  # Sends a 103 Early Hints head carrying a Link, then a final 200 without.
  defmodule EarlyHintsPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.inform(103, [{"link", "</style.css>; rel=preload; as=style"}])
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "final")
    end
  end

  defp start_bandit(plug \\ EchoPlug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1],
        http_2_options: [default_local_settings: [max_concurrent_streams: 500]]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
  end

  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  # Recv response bytes until end-of-headers or chunked terminator detected.
  defp recv_until(sock, terminator, timeout_ms) do
    recv_until_loop(sock, terminator, <<>>, timeout_ms)
  end

  defp recv_until_loop(sock, terminator, acc, timeout_ms) do
    if String.contains?(acc, terminator) do
      acc
    else
      case :gen_tcp.recv(sock, 0, timeout_ms) do
        {:ok, bytes} -> recv_until_loop(sock, terminator, acc <> bytes, timeout_ms)
        {:error, :closed} -> acc
        {:error, _} -> acc
      end
    end
  end

  describe "happy path — H1→H2 exchange" do
    test "GET request bridges to H2 upstream; response flows back as chunked H1" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"GET", "/bridge-h1-get", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"accept", "text/plain"},
        {"user-agent", "h1-h2-translator-test/1"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      # Read response. Bandit returns Content-Length-framed responses for
      # small bodies, so wait for "h2-upstream-echoed:" in the body section.
      raw = recv_until(test_sock, "h2-upstream-echoed:", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert String.contains?(raw, "x-method: GET\r\n")
      assert String.contains?(raw, "x-path: /bridge-h1-get\r\n")
      assert raw =~ "h2-upstream-echoed:"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end

    test "POST request body flows through to H2 upstream" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"POST", "/bridge-h1-post", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"content-type", "text/plain"},
        {"content-length", "12"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_body: "bridge-data!",
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      raw = recv_until(test_sock, "h2-upstream-echoed:bridge-data!", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert raw =~ "h2-upstream-echoed:bridge-data!"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end

    test "HEAD response without Content-Length is framed bodyless, not chunked" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit(HeadNoCLPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"HEAD", "/bridge-h1-head", "HTTP/1.1"}
      h1_headers = [{"host", "127.0.0.1:#{upstream_port}"}]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      # A HEAD response has no body, so the bytes end at the head terminator.
      raw = recv_until(test_sock, "\r\n\r\n", 5_000)

      assert String.starts_with?(raw, "HTTP/1.1 200")
      # The fix: a HEAD response is bodyless regardless of missing
      # Content-Length — no spurious Transfer-Encoding: chunked + 0\r\n\r\n.
      refute raw =~ ~r/transfer-encoding/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
    end

    # RFC 9112 §6.1: no Transfer-Encoding to an HTTP/1.0 client (F38). A
    # response without content-length goes close-delimited instead.
    for {version, close_delimited?} <- [{"HTTP/1.0", true}, {"HTTP/1.1", false}] do
      test "a response without Content-Length to an #{version} client" do
        Process.flag(:trap_exit, true)
        {bandit_sup, upstream_port} = start_bandit(HeadNoCLPlug)

        on_exit(fn ->
          if Process.alive?(bandit_sup) do
            try do
              Supervisor.stop(bandit_sup, :normal, 1_000)
            catch
              :exit, _ -> :ok
            end
          end
        end)

        {test_sock, server_sock} = loopback_pair()
        :ok = :gen_tcp.controlling_process(server_sock, self())

        {:ok, handle} =
          H1ToH2Translator.start(
            server_sock,
            {"GET", "/bridge-h1-get", unquote(version)},
            [{"host", "127.0.0.1:#{upstream_port}"}],
            {"127.0.0.1", upstream_port, :http},
            tenant_id: Ecto.UUID.generate(),
            request_end_stream?: true,
            owner_pid: self()
          )

        ref = handle.ref

        assert_receive {:h1_to_h2_translator, ^ref,
                        {:exchange_done, %{status: 200, reason: :complete} = summary}},
                       5_000

        # The translator does not own the socket: what it wrote is all there.
        # The test owns it, so closing it ends the bytes the client reads.
        :ok = :gen_tcp.close(server_sock)
        [head, body] = :binary.split(recv_until(test_sock, "never", 5_000), "\r\n\r\n")

        if unquote(close_delimited?) do
          refute head =~ ~r/transfer-encoding/i
          refute head =~ ~r/content-length/i
          assert head =~ ~r/\r\nconnection: close(\r\n|$)/
          assert body == "would-be-body"
          assert summary.keep_alive? == false
          assert summary.response_sent_headers == [{"connection", "close"}]
        else
          assert head =~ ~r/\r\ntransfer-encoding: chunked(\r\n|$)/
          assert body == "D\r\nwould-be-body\r\n0\r\n\r\n"
          refute Map.has_key?(summary, :keep_alive?)
        end

        :gen_tcp.close(test_sock)
      end
    end
  end

  describe "response body transformations" do
    defp transforming_tenant(attrs \\ %{}) do
      tenant =
        Alternera.TestHelpers.create_tenant()
        |> Ash.Changeset.for_update(
          :update,
          Map.merge(%{body_transformations_enabled: true}, attrs),
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      tenant
    end

    defp start_rewriting_translator(tenant, transformations, opts \\ []) do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit(Keyword.get(opts, :plug, EchoPlug))

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      # `opts[:steps]`: On send steps before the body Transform.
      pipeline =
        Map.merge(
          %{id: Ecto.UUID.generate()},
          Runner.prepare(%{
            on_send:
              Keyword.get(opts, :steps, []) ++
                [%{"plugin" => "transform", "settings" => %{"actions" => transformations}}]
          })
        )
        |> Map.merge(Keyword.get(opts, :fields, %{}))

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          {"GET", "/rewrite", "HTTP/1.1"},
          [{"host", "127.0.0.1:#{upstream_port}"}],
          {"127.0.0.1", upstream_port, :http},
          tenant_id: tenant.id,
          request_end_stream?: true,
          owner_pid: self(),
          applied_pipelines: [pipeline],
          spy_info: Keyword.get(opts, :spy_info),
          exchange: Keyword.get(opts, :exchange),
          spool: Keyword.get(opts, :spool)
        )

      {test_sock, handle.ref}
    end

    # The exchange the H1 forwarder hands over (`Pipelines.Runner.exchange/1`)
    # reaches the response phases: a variable set on the request becomes a
    # response header, and a body step's header write goes on the head.
    test "the response steps read the exchange and write the head" do
      tenant = transforming_tenant()

      exchange = %{
        Runner.exchange(%{headers: %{"host" => "h"}})
        | vars: %{"trace" => "t-1"}
      }

      transform = fn source, target ->
        %{"plugin" => "transform", "settings" => %{"source" => source, "target" => target}}
      end

      steps = [
        transform.(%{"in" => "vars", "name" => "trace"}, %{
          "in" => "response_headers",
          "name" => "X-Trace-Echo"
        }),
        transform.(%{"in" => "response_body"}, %{"in" => "response_headers", "name" => "X-Body"})
      ]

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          steps: steps,
          exchange: exchange
        )

      raw = recv_until(sock, "\r\n\r\nrewritten", 5_000)
      [head, "rewritten"] = :binary.split(raw, "\r\n\r\n")

      assert head =~ ~r/\r\nx-trace-echo: t-1\r\n/i
      assert head =~ ~r/\r\nX-Body: h2-upstream-echoed:(\r\n|$)/

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, %{reason: :complete}}}, 5_000
      :gen_tcp.close(sock)
    end

    # The response phases run here, not in the owner: what they cost rides
    # home on the summary, with the request body's the exchange brought.
    test "the summary carries what each phase cost the door" do
      tenant = transforming_tenant()
      exchange = Runner.charge_phase(Runner.exchange(%{headers: %{}}), :request_body, 5)

      header = %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
      }

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          steps: [header],
          exchange: exchange
        )

      recv_until(sock, "rewritten", 5_000)

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done,
                       %{
                         pipeline_phase_us: %{
                           request_body: 5,
                           response: response,
                           response_body: response_body
                         }
                       }}},
                     5_000

      assert is_integer(response) and is_integer(response_body)
      :gen_tcp.close(sock)
    end

    test "a body over the tenant's cap but under a pipeline's limit is rewritten" do
      tenant = transforming_tenant(%{body_inspect_max_bytes: 4})

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          fields: %{body_max_bytes: 4_096, over_limit: "bypass", name: "large"}
        )

      raw = recv_until(sock, "rewritten", 5_000)
      [_head, body] = :binary.split(raw, "\r\n\r\n")
      assert body == "rewritten"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:applied, _}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    test "with bypass, a body over the pipeline's limit goes through, skipped as over the limit" do
      tenant = transforming_tenant(%{body_inspect_max_bytes: 4})

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          fields: %{body_max_bytes: 8, over_limit: "bypass", name: "small"}
        )

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done,
                       %{response_body_rewrite: {:skipped, "body over the limit"}}}},
                     5_000

      raw = recv_until(sock, "0\r\n\r\n", 5_000)
      refute raw =~ "rewritten"
      :gen_tcp.close(sock)
    end

    test "a body over a refusing pipeline's limit is answered 502 and the upstream reset" do
      tenant = transforming_tenant(%{body_inspect_max_bytes: 4})

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          fields: %{body_max_bytes: 8, over_limit: "refuse", name: "small"}
        )

      raw = recv_until(sock, "request_id", 5_000)
      assert raw =~ ~r/^HTTP\/1.1 502/
      assert raw =~ ~s({"error":{"code":"body_too_large")
      refute raw =~ "rewritten"

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, %{status: 502}}}, 5_000
      :gen_tcp.close(sock)
    end

    # The translator acks what it buffers, so a body larger than the
    # holder's 4 MiB stream window fills the buffer instead of stalling.
    test "a body larger than the stream window is buffered and rewritten" do
      tenant = transforming_tenant()

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "append", "value" => "!"}],
          fields: %{body_max_bytes: 8 * 1024 * 1024, over_limit: "bypass", name: "large"},
          plug: LargePlug
        )

      raw = recv_until(sock, "x!", 20_000)
      [_head, body] = :binary.split(raw, "\r\n\r\n")
      assert byte_size(body) == LargePlug.size() + 1

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:applied, _}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    test "with Bypass, a body the held-bytes budget cannot take is not held" do
      tenant = transforming_tenant()
      before = HeldBytesBudget.set_limit(4)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          fields: %{over_limit: "bypass"}
        )

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:skipped, "held-bytes budget"}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    test "the upstream body is rewritten and framed by its new length" do
      tenant = transforming_tenant()

      {sock, ref} =
        start_rewriting_translator(tenant, [
          %{"action" => "replace", "value" => "rewritten"}
        ])

      raw = recv_until(sock, "rewritten", 5_000)
      [head, body] = :binary.split(raw, "\r\n\r\n")

      assert head =~ "Content-Length: 9\r\n"
      refute head =~ ~r/transfer-encoding/i
      assert body == "rewritten"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done,
                       %{
                         status: 200,
                         reason: :complete,
                         response_body_rewrite:
                           {:applied, [[%{plugin: "transform", outcome: :applied}]]},
                         response_rewritten_body: %{body: "rewritten"}
                       }}},
                     5_000

      :gen_tcp.close(sock)
    end

    # The pipelines' response steps run before the spy: it evaluates the
    # response the client receives, the rewritten body with its new length
    # and the rewritten headers.
    test "a spy evaluates the transformed body and headers" do
      tenant = transforming_tenant()

      spy_info = %{
        test_id: "spy-after-pipeline",
        test_name: "spy after pipeline",
        tenant_id: tenant.id,
        assertions: %{
          "assertions" => [
            %{"type" => "response_body", "operator" => "contains", "value" => "rewritten"},
            %{
              "type" => "response_header",
              "header_name" => "x-rewritten",
              "operator" => "equals",
              "value" => "yes"
            },
            %{
              "type" => "response_header",
              "header_name" => "content-length",
              "operator" => "equals",
              "value" => "9"
            }
          ]
        }
      }

      header_step = %{
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [%{"type" => "headers", "set" => %{"x-rewritten" => "yes"}}]
        }
      }

      {sock, ref} =
        start_rewriting_translator(
          tenant,
          [%{"action" => "replace", "value" => "rewritten"}],
          steps: [header_step],
          spy_info: spy_info
        )

      raw = recv_until(sock, "\r\n\r\nrewritten", 5_000)
      [head, body] = :binary.split(raw, "\r\n\r\n")

      assert body == "rewritten"
      assert head =~ ~r/\r\nx-rewritten: yes\r\n/i
      assert head =~ ~r/\r\nalternera-test-result: success(\r\n|$)/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{reason: :complete, spy_result: %{status: :success}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    test "a spy on a response the rewrite skips evaluates the body as forwarded" do
      tenant = Alternera.TestHelpers.create_tenant(%{body_transformations_enabled: false})

      spy_info = %{
        test_id: "spy-rewrite-skipped",
        test_name: "spy rewrite skipped",
        tenant_id: tenant.id,
        assertions: %{
          "assertions" => [
            %{
              "type" => "response_body",
              "operator" => "contains",
              "value" => "h2-upstream-echoed:"
            }
          ]
        }
      }

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "replace", "value" => "rewritten"}],
          spy_info: spy_info,
          fields: %{over_limit: "bypass"}
        )

      raw = recv_until(sock, "0\r\n\r\n", 5_000)
      refute raw =~ "rewritten"
      assert raw =~ ~r/\r\nalternera-test-result: success\r\n/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{spy_result: %{status: :success}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    test "with the setting off and Bypass the body streams untouched and the skip is reported" do
      {sock, ref} =
        start_rewriting_translator(
          Alternera.TestHelpers.create_tenant(%{body_transformations_enabled: false}),
          [%{"action" => "replace", "value" => "rewritten"}],
          fields: %{over_limit: "bypass"}
        )

      raw = recv_until(sock, "h2-upstream-echoed:", 5_000)
      refute raw =~ "rewritten"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:skipped, reason}}}},
                     5_000

      assert reason =~ "off"
      :gen_tcp.close(sock)
    end

    test "with the setting off and Refuse the body step fails body_unavailable" do
      {sock, ref} =
        start_rewriting_translator(
          Alternera.TestHelpers.create_tenant(%{body_transformations_enabled: false}),
          [%{"action" => "replace", "value" => "rewritten"}]
        )

      raw = recv_until(sock, "request_id", 5_000)
      assert raw =~ ~r/^HTTP\/1.1 502/
      assert raw =~ ~s({"error":{"code":"body_unavailable")

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:unchanged, outcomes}}}},
                     5_000

      assert Enum.any?(List.flatten(outcomes), &(&1[:error_type] == "body_unavailable"))

      :gen_tcp.close(sock)
    end
  end

  # Over the spool threshold the bridge's held response body is written to
  # the body storage directory while the steps run (`Proxy.BodySpool`).
  describe "a response body over the spool threshold" do
    import Alternera.BodySpoolHelpers

    setup do
      spool_storage()
    end

    defp spool(tenant),
      do: [
        exchange_id: Ecto.UUID.generate(),
        threshold: 65_536,
        tenant_id: tenant.id,
        url: "/rewrite"
      ]

    defp limit_fields, do: %{body_max_bytes: 1_048_576, over_limit: "refuse", name: "large"}

    test "is spooled, rewritten, and the file is gone after", %{scratch: scratch} do
      tenant = transforming_tenant()

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "append", "value" => "!"}],
          plug: {SpoolSizedPlug, kind: :text},
          fields: limit_fields(),
          spool: spool(tenant)
        )

      raw = recv_until(sock, "x!", 5_000)
      [head, body] = :binary.split(raw, "\r\n\r\n")
      assert body == String.duplicate("x", 200_000) <> "!"
      assert head =~ ~r/content-length: 200001/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done,
                       %{
                         response_body_rewrite: {:applied, _},
                         response_rewritten_body: %{body: {:file, _, _} = recorded}
                       }}},
                     5_000

      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-response"
      assert BodyStorage.held_file?(spool_path), spool_path

      # The edited body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`); the recording gets a link of its own,
      # which the owner releases with the exchange (`H1PoolForwarder`), as
      # this test does in its place.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-response-edited-"
      Body.release(recorded)
      assert_no_held_files(scratch)
      :gen_tcp.close(sock)
    end

    test "a body the steps leave as it was goes out from the file byte for byte", %{
      scratch: scratch
    } do
      tenant = transforming_tenant()

      {sock, ref} =
        start_rewriting_translator(
          tenant,
          [%{"action" => "json_remove", "field" => "missing"}],
          plug: {SpoolSizedPlug, kind: :json},
          fields: limit_fields(),
          spool: spool(tenant)
        )

      raw = recv_until(sock, "\r\n0\r\n\r\n", 5_000)
      [_head, body] = :binary.split(raw, "\r\n\r\n")
      assert dechunk(body) == ~s({"data":") <> String.duplicate("y", 200_000) <> ~s("})

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, %{reason: :complete}}}, 5_000
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
      :gen_tcp.close(sock)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         %{scratch: scratch} do
      tenant = transforming_tenant()
      break_storage(scratch)

      {sock, ref} =
        start_rewriting_translator(tenant, [%{"action" => "append", "value" => "!"}],
          plug: {SpoolSizedPlug, kind: :text},
          fields: %{limit_fields() | over_limit: "bypass"},
          spool: spool(tenant)
        )

      raw = recv_until(sock, "\r\n0\r\n\r\n", 5_000)
      [_head, body] = :binary.split(raw, "\r\n\r\n")
      assert dechunk(body) == String.duplicate("x", 200_000)

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{response_body_rewrite: {:skipped, "spool failed"}}}},
                     5_000

      :gen_tcp.close(sock)
    end

    defp dechunk(body), do: dechunk(body, [])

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

  describe "response steps and interim (1xx) heads" do
    # The pipelines' response steps run on the final head only, as the H1
    # forwarder and the holder codec run them: a 103 is forwarded as the
    # upstream sent it, and the recording's original response is the final
    # head's, not the interim one's.
    test "a 103 is forwarded untouched and the final head alone is transformed" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit(EarlyHintsPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      pipeline =
        Map.merge(
          %{id: Ecto.UUID.generate()},
          Runner.prepare(%{
            on_send: [
              %{
                "plugin" => "rewrite",
                "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => ["link"]}]}
              }
            ]
          })
        )

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          {"GET", "/early-hints", "HTTP/1.1"},
          [{"host", "127.0.0.1:#{upstream_port}"}],
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true,
          owner_pid: self(),
          applied_pipelines: [pipeline]
        )

      ref = handle.ref
      raw = recv_until(test_sock, "final", 5_000)

      [interim, final] = String.split(raw, "HTTP/1.1 200", parts: 2)
      assert interim =~ "HTTP/1.1 103"
      assert interim =~ ~r/\r\nlink: <\/style.css>/i
      refute final =~ ~r/\r\nlink:/i

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, summary}}, 5_000

      assert summary.status == 200
      # The step removed nothing from the final head, so no original
      # response rides home, and the response headers are the final head's.
      assert summary.response_original_h1_headers == nil
      refute Enum.any?(summary.response_h1_headers, fn {name, _} -> name == "link" end)
      assert %{} != summary.response_step_outcomes

      :gen_tcp.close(test_sock)
    end

    # The 502 written when a spy-buffered response is reset before any of it
    # reached the client: the summary is what the client saw, so neither the
    # upstream's original headers nor the steps' outcomes on its head remain.
    test "a spy-buffered response reset upstream reports no response step outcomes" do
      Process.flag(:trap_exit, true)
      # Bandit will not reset a stream on demand: the upstream is scripted at
      # the frame level, a head and one DATA frame, then RST_STREAM.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)
      upstream = spawn_link(fn -> scripted_resetting_upstream(listener) end)
      on_exit(fn -> Process.exit(upstream, :kill) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())
      tenant_id = Ecto.UUID.generate()

      pipeline =
        Map.merge(
          %{id: Ecto.UUID.generate()},
          Runner.prepare(%{
            on_send: [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "set" => %{"x-stepped" => "yes"}}]
                }
              }
            ]
          })
        )

      spy_info = %{
        test_id: "spy-reset",
        test_name: "spy reset",
        tenant_id: tenant_id,
        assertions: %{
          "assertions" => [
            %{"type" => "response_body", "operator" => "contains", "value" => "part"}
          ]
        }
      }

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          {"GET", "/reset-mid-body", "HTTP/1.1"},
          [{"host", "127.0.0.1:#{upstream_port}"}],
          {"127.0.0.1", upstream_port, :http},
          tenant_id: tenant_id,
          request_end_stream?: true,
          owner_pid: self(),
          applied_pipelines: [pipeline],
          spy_info: spy_info
        )

      ref = handle.ref
      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, summary}}, 5_000

      assert summary.status == 502
      assert summary.response_original_h1_headers == nil
      assert summary.response_step_outcomes == %{}
      assert recv_until(test_sock, "\r\n\r\n", 2_000) =~ "HTTP/1.1 502"

      :gen_tcp.close(test_sock)
    end
  end

  describe "spy body-buffer abort preserves the evaluated spy_result" do
    test "inbound close during the buffered spy flush still records spy_result" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"GET", "/bridge-spy-abort", "HTTP/1.1"}
      h1_headers = [{"host", "127.0.0.1:#{upstream_port}"}, {"accept", "text/plain"}]
      tenant_id = Ecto.UUID.generate()

      # A response-body assertion engages the spy buffer: the translator holds the
      # head, accumulates the body, then flushes head+body+terminator in one write
      # — the exact leg whose inbound-close abort used to discard the evaluated
      # spy result.
      spy_info = %{
        test_id: "spy-abort-test",
        test_name: "spy abort",
        tenant_id: tenant_id,
        assertions: %{
          "assertions" => [
            %{
              "type" => "response_body",
              "operator" => "contains",
              "value" => "h2-upstream-echoed"
            }
          ]
        }
      }

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: tenant_id,
          request_end_stream?: true,
          owner_pid: self(),
          request_seq: 1,
          spy_info: spy_info
        )

      ref = handle.ref

      # Close the inbound socket NOW. The translator never reads it — it only
      # writes during the spy-buffer flush — so the upstream round-trip still
      # completes and the spy still evaluates, but the flush's inbound_send fails
      # deterministically, driving the {:inbound_closed, _, state} abort path.
      :gen_tcp.close(server_sock)
      :gen_tcp.close(test_sock)

      assert_receive {:h1_to_h2_translator, ^ref, {:exchange_done, summary}}, 5_000

      # The exchange aborted (inbound closed)...
      refute summary.reason == :complete,
             "expected an inbound-close abort, got reason: #{inspect(summary.reason)}"

      # ...but the regression this locks: the summary STILL carries the evaluated
      # spy_result. Pre-fix the catch aborted with the pre-flush snapshot, so
      # spy_result was nil and no test_executions row was persisted.
      assert is_map(summary.spy_result),
             "aborted spy flush must still record the evaluated spy_result, got: " <>
               inspect(summary.spy_result)

      assert summary.spy_result.spy_info.test_id == "spy-abort-test"
    end
  end

  describe "refused-stream retry (upstream GOAWAY before processing)" do
    # Regression for the h2 connection-reuse race behind the flaky
    # `h2c with all HTTP methods` system test: the holder hands out a
    # connection, the upstream's GOAWAY(last_stream_id < ours) lands right
    # after the stream opened, and the request was provably never processed
    # (RFC 7540 §8.1.4 — safe to retry). Pre-fix the translator finalized
    # into a best-effort 502; now it must retry once on a fresh connection
    # and complete normally.
    test "GOAWAY(last_id=0) right after stream open retries on a fresh connection → 200" do
      parent = self()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      # Scripted h2c upstream. Connection 1: full H2 handshake, then GOAWAY
      # (last_stream_id=0, NO_ERROR) the moment the request HEADERS arrive —
      # our stream id (1) > 0, so the holder must synthesize
      # RST_STREAM(REFUSED_STREAM) for it. Connection 2 (the retry): serve a
      # real 200 with a marker body.
      upstream = spawn_link(fn -> scripted_refusing_upstream(listener, parent) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"GET", "/refused-retry", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"accept", "text/plain"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          # Unique tenant so the holder registry key can't collide with other
          # tests' holders for recycled ports.
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true,
          owner_pid: self()
        )

      ref = handle.ref

      # The retry MUST have dialed a second upstream connection.
      assert_receive {:upstream_conn, 1}, 5_000
      assert_receive {:upstream_conn, 2}, 5_000

      # And the client sees the retried 200, not a 502.
      raw = recv_until(test_sock, "retried-ok", 5_000)
      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert raw =~ "retried-ok"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 200, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
      Process.exit(upstream, :kill)
    end

    # RFC 9113 §8.1: a server may answer in full before the request body has
    # arrived (a 303 to a POST whose body it never reads). The holder then
    # releases the stream on the response's END_STREAM, and the translator's
    # final body send finds no stream. Before the fix that became a 502 with
    # the real 303 unread in the mailbox (seen live 2026-10-14 in the
    # status_code_edge_cases system test).
    test "a complete response before the request body ended is served, not a 502" do
      parent = self()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      upstream = spawn_link(fn -> scripted_early_answering_upstream(listener, parent) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"POST", "/see-other", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"content-length", "4"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          owner_pid: self()
        )

      ref = handle.ref

      # The upstream has answered. The client reading the 303 head proves the
      # holder dispatched it, and with it released the stream on its
      # END_STREAM, before the body's final frame is sent.
      assert_receive {:upstream_answered}, 5_000
      raw = recv_until(test_sock, "\r\n\r\n", 5_000)

      :ok = H1ToH2Translator.feed_body(handle, "data", true)

      assert String.starts_with?(raw, "HTTP/1.1 303")
      assert raw =~ ~r/location: \/result/i

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 303, reason: :complete}}},
                     5_000

      :gen_tcp.close(test_sock)
      Process.exit(upstream, :kill)
    end

    # A Request step's call: the retry's dial ends at the call's deadline,
    # and the exchange is answered 504 there instead of waiting out the
    # tenant's connect timeout while the caller stops the owner.
    test "a retry whose dial stalls ends at a call's deadline with a 504" do
      parent = self()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      upstream = spawn_link(fn -> scripted_refusing_then_stalling_upstream(listener, parent) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      started = System.monotonic_time(:millisecond)

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          {"GET", "/refused-then-stalled", "HTTP/1.1"},
          [{"host", "127.0.0.1:#{upstream_port}"}],
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true,
          owner_pid: self(),
          connect_timeout_ms: 10_000,
          deadline: started + 400
        )

      ref = handle.ref

      assert_receive {:upstream_conn, 1}, 2_000
      assert_receive {:upstream_conn, 2}, 2_000

      raw = recv_until(test_sock, "this call", 3_000)
      assert String.starts_with?(raw, "HTTP/1.1 504")
      assert raw =~ "before the deadline of the step that made this call"

      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 504, reason: :call_deadline}}},
                     3_000

      assert System.monotonic_time(:millisecond) - started < 2_000

      :gen_tcp.close(test_sock)
      Process.exit(upstream, :kill)
    end

    test "refusal after trailers is NOT retried (trailers cannot be replayed)" do
      parent = self()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      # Scripted upstream: handshake, read request HEADERS and the trailer
      # HEADERS, then GOAWAY(last_id=0). If (buggily) a retry dials a second
      # connection, report it so the assertion below fails loudly.
      upstream = spawn_link(fn -> scripted_trailer_refusing_upstream(listener, parent) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      request_line = {"POST", "/refused-after-trailers", "HTTP/1.1"}

      h1_headers = [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"transfer-encoding", "chunked"},
        {"trailer", "x-checksum"}
      ]

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          request_line,
          h1_headers,
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          owner_pid: self()
        )

      ref = handle.ref
      assert_receive {:upstream_conn, 1}, 5_000

      # Zero-chunk chunked body: only trailers end the request half — the
      # exact shape whose replay is impossible (trailers are not retained).
      :ok = H1ToH2Translator.feed_trailers(handle, [{"x-checksum", "abc"}])
      assert_receive {:upstream_trailers_seen}, 5_000

      # The refusal must finalize PROMPTLY as a refused-style failure — not
      # retry into a half-open stream that stalls to the idle timeout. Both
      # reasons are valid depending on whether the goaway broadcast or the
      # synthetic RST is processed first.
      assert_receive {:h1_to_h2_translator, ^ref,
                      {:exchange_done, %{status: 502, reason: reason}}},
                     3_000

      assert match?({:goaway_refused, _}, reason) or match?({:rst_stream, 0x7}, reason),
             "expected refused-style finalize reason, got: #{inspect(reason)}"

      # And no second upstream connection was dialed. The exchange is done,
      # so a retry has dialed by now; the upstream accepts connections in the
      # order they arrived, so the test's own sentinel connection is the one
      # it takes only if there was none.
      {:ok, sentinel} = :gen_tcp.connect({127, 0, 0, 1}, upstream_port, [:binary, active: false])
      :ok = :gen_tcp.send(sentinel, "sentinel")
      assert_receive :upstream_sentinel, 5_000
      refute_received {:upstream_conn, 2}
      :gen_tcp.close(sentinel)

      :gen_tcp.close(test_sock)
      Process.exit(upstream, :kill)
    end
  end

  # ── scripted refusing upstream (fake h2c server) ─────────────────────────

  describe "upload backpressure towards the owner" do
    # The holder raises `:flow_paused` only when the upstream's H2 send window
    # runs out. An upstream that opens its windows all the way and then stops
    # reading its TCP socket never makes it do so: the holder blocks in `send`
    # and the translator's casts wait in its mailbox. The translator bounds
    # what it has cast and the holder has not reported written.
    test "an upstream that stops reading pauses the owner; draining resumes it" do
      Process.flag(:trap_exit, true)
      parent = self()

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, recbuf: 16_384])

      {:ok, upstream_port} = :inet.port(listener)
      upstream = spawn_link(fn -> scripted_stalled_upstream(listener, parent) end)

      {test_sock, server_sock} = loopback_pair()
      :ok = :gen_tcp.controlling_process(server_sock, self())

      {:ok, handle} =
        H1ToH2Translator.start(
          server_sock,
          {"POST", "/stalled-upload", "HTTP/1.1"},
          [{"host", "127.0.0.1:#{upstream_port}"}, {"transfer-encoding", "chunked"}],
          {"127.0.0.1", upstream_port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          owner_pid: self()
        )

      ref = handle.ref
      assert_receive :upstream_ready, 5_000

      # 8 MiB, far past what the socket buffers of a peer that reads nothing
      # take — an owner that ignored the pause, as this test does.
      chunk = :binary.copy(<<0>>, 65_536)
      for _ <- 1..128, do: H1ToH2Translator.feed_body(handle, chunk, false)

      assert_receive {:h1_to_h2_translator, ^ref, :flow_paused}, 5_000
      # Every piece taken and the pause still on: a resume needs three
      # quarters of the in-flight mark reported written, which a holder
      # blocked on a peer that reads nothing cannot report. The short window
      # is for a report already on its way when the barrier was answered.
      assert :ok = H1ToH2Translator.barrier(handle, 5_000)
      refute_receive {:h1_to_h2_translator, ^ref, :flow_resumed}, 100

      send(upstream, {:drain, 128 * 65_536})

      assert_receive {:h1_to_h2_translator, ^ref, :flow_resumed}, 10_000
      # Told once each way: the owner's pause state is the last event it saw.
      # Once the upstream has every byte and the translator has answered a
      # barrier, nothing is left to cast: what can still come is a written
      # report, which only lowers what is in flight, so no pause can follow.
      assert_receive :upstream_drained, 10_000
      assert :ok = H1ToH2Translator.barrier(handle, 5_000)
      refute_received {:h1_to_h2_translator, ^ref, :flow_paused}

      :gen_tcp.close(test_sock)
    end
  end

  # h2c upstream with its windows wide open that reads nothing past the
  # request HEADERS until told to `{:drain, bytes}`, then reads and discards
  # for ever, telling the test `:upstream_drained` once `bytes` of DATA came.
  defp scripted_stalled_upstream(listener, parent) do
    max_window = 2_147_483_647
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    {:ok, _preface} = :gen_tcp.recv(sock, 24, 5_000)

    :ok =
      :gen_tcp.send(sock, [
        encode_frame(0x4, 0x0, 0, <<0x4::16, max_window::32>>),
        encode_frame(0x8, 0x0, 0, <<0::1, max_window - 65_535::31>>),
        encode_frame(0x4, 0x1, 0, <<>>)
      ])

    {_headers, ps} =
      server_recv_frame_of_type(sock, %{router: H2FrameRouter.new(), pending: []}, :headers)

    send(parent, :upstream_ready)

    receive do
      {:drain, bytes} -> discard_forever(sock, ps.router, data_bytes(ps.pending), bytes, parent)
    end
  end

  defp discard_forever(sock, router, got, target, parent) do
    if got >= target, do: send(parent, :upstream_drained)

    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
        target = if got >= target, do: :infinity, else: target
        discard_forever(sock, router, got + data_bytes(frames), target, parent)

      {:error, _} ->
        :ok
    end
  end

  defp data_bytes(frames) do
    Enum.reduce(frames, 0, fn
      {:data, _sid, _end?, payload, _size}, acc -> acc + byte_size(payload)
      _other, acc -> acc
    end)
  end

  # Connection 1 refuses the stream with GOAWAY; connection 2, the retry's,
  # is accepted and never answers the client preface.
  defp scripted_refusing_then_stalling_upstream(listener, parent) do
    {:ok, s1} = :gen_tcp.accept(listener, 5_000)
    send(parent, {:upstream_conn, 1})
    ps1 = h2_server_handshake(s1)
    {_headers_frame, _ps1} = server_recv_frame_of_type(s1, ps1, :headers)
    :ok = :gen_tcp.send(s1, encode_frame(0x7, 0, 0, <<0::1, 0::31, 0::32>>))

    {:ok, _s2} = :gen_tcp.accept(listener, 5_000)
    send(parent, {:upstream_conn, 2})

    receive do
      :never -> :ok
    end
  end

  defp scripted_refusing_upstream(listener, parent) do
    # Connection 1: handshake, read request HEADERS, refuse via GOAWAY.
    {:ok, s1} = :gen_tcp.accept(listener, 5_000)
    send(parent, {:upstream_conn, 1})
    ps1 = h2_server_handshake(s1)
    {_headers_frame, _ps1} = server_recv_frame_of_type(s1, ps1, :headers)

    # GOAWAY(last_stream_id=0, NO_ERROR): stream 1 provably unprocessed.
    :ok = :gen_tcp.send(s1, encode_frame(0x7, 0, 0, <<0::1, 0::31, 0::32>>))

    # Connection 2 (the translator's retry): serve a 200.
    {:ok, s2} = :gen_tcp.accept(listener, 5_000)
    send(parent, {:upstream_conn, 2})
    ps2 = h2_server_handshake(s2)
    {{:headers, sid, _es?, _eh?, _block}, _ps2} = server_recv_frame_of_type(s2, ps2, :headers)

    hpack = H2HpackCodecPair.new(4096, 4096)
    body = "retried-ok"

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(hpack, [
        {":status", "200"},
        {"content-type", "text/plain"},
        {"content-length", Integer.to_string(byte_size(body))}
      ])

    # HEADERS (END_HEADERS) + DATA (END_STREAM).
    :ok = :gen_tcp.send(s2, encode_frame(0x1, 0x4, sid, header_block))
    :ok = :gen_tcp.send(s2, encode_frame(0x0, 0x1, sid, body))

    # Hold both sockets open until the test tears us down — closing early
    # would race a holder `{:closed, _}` broadcast into the exchange.
    receive do
      :never -> :ok
    end
  end

  # Handshake, read the request HEADERS and answer at once with a complete
  # 303 (HEADERS + END_STREAM) without waiting for the request body, then
  # RST_STREAM(NO_ERROR) as RFC 9113 §8.1 allows.
  defp scripted_early_answering_upstream(listener, parent) do
    {:ok, s} = :gen_tcp.accept(listener, 5_000)
    ps = h2_server_handshake(s)
    {{:headers, sid, _es?, _eh?, _block}, _ps} = server_recv_frame_of_type(s, ps, :headers)

    hpack = H2HpackCodecPair.new(4096, 4096)

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(hpack, [
        {":status", "303"},
        {"location", "/result"},
        {"content-length", "0"}
      ])

    # HEADERS (END_HEADERS | END_STREAM), then RST_STREAM(NO_ERROR).
    :ok = :gen_tcp.send(s, encode_frame(0x1, 0x5, sid, header_block))
    :ok = :gen_tcp.send(s, encode_frame(0x3, 0, sid, <<0::32>>))
    send(parent, {:upstream_answered})

    receive do
      :never -> :ok
    end
  end

  # Like `scripted_refusing_upstream/2`, but refuses AFTER the trailer
  # HEADERS arrived (last_id=0 still — the stream was never processed) and
  # then watches for a second connection: a (buggy) retry would dial one,
  # which the test asserts never happens.
  defp scripted_trailer_refusing_upstream(listener, parent) do
    {:ok, s1} = :gen_tcp.accept(listener, 5_000)
    send(parent, {:upstream_conn, 1})
    ps = h2_server_handshake(s1)

    # Request head (HEADERS, no END_STREAM), then the trailer HEADERS.
    {{:headers, _sid, _es?, _eh?, _}, ps} = server_recv_frame_of_type(s1, ps, :headers)
    {{:headers, _sid2, _es2?, _eh2?, _}, _ps} = server_recv_frame_of_type(s1, ps, :headers)
    send(parent, {:upstream_trailers_seen})

    :ok = :gen_tcp.send(s1, encode_frame(0x7, 0, 0, <<0::1, 0::31, 0::32>>))

    # A retry (which must NOT happen) would dial a second connection; the
    # test's sentinel connection says "sentinel" where a dial's preface says
    # "PRI * H".
    case :gen_tcp.accept(listener, 5_000) do
      {:ok, s2} ->
        case :gen_tcp.recv(s2, 8, 5_000) do
          {:ok, "sentinel"} -> send(parent, :upstream_sentinel)
          _other -> send(parent, {:upstream_conn, 2})
        end

      {:error, _} ->
        :ok
    end

    receive do
      :never -> :ok
    end
  end

  # Server side of the H2Connector handshake: consume the 24-byte client
  # preface, then advertise empty server SETTINGS and ACK the client's
  # SETTINGS (mirrors the fake servers in `h2_connector_test.exs`).
  # A head and one DATA frame, neither with END_STREAM, then RST_STREAM
  # (CANCEL); the socket stays open so the reset, not a close, ends it.
  defp scripted_resetting_upstream(listener) do
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    ps = h2_server_handshake(sock)
    {{:headers, sid, _es?, _eh?, _block}, _ps} = server_recv_frame_of_type(sock, ps, :headers)

    {:ok, header_block, _hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":status", "200"},
        {"content-type", "text/plain"}
      ])

    :ok = :gen_tcp.send(sock, encode_frame(0x1, 0x4, sid, header_block))
    :ok = :gen_tcp.send(sock, encode_frame(0x0, 0x0, sid, "part"))
    Process.sleep(100)
    :ok = :gen_tcp.send(sock, encode_frame(0x3, 0x0, sid, <<0x8::32>>))

    receive do
      :never -> :ok
    end
  end

  defp h2_server_handshake(sock) do
    {:ok, _preface} = :gen_tcp.recv(sock, 24, 5_000)
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x0, 0, <<>>))
    :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
    %{router: H2FrameRouter.new(), pending: []}
  end

  # Read frames (via H2FrameRouter) until one of the wanted type arrives,
  # skipping the connector/holder's SETTINGS / ACKs / WINDOW_UPDATEs.
  defp server_recv_frame_of_type(sock, %{pending: [frame | rest]} = ps, type) do
    if elem(frame, 0) == type do
      {frame, %{ps | pending: rest}}
    else
      server_recv_frame_of_type(sock, %{ps | pending: rest}, type)
    end
  end

  defp server_recv_frame_of_type(sock, %{pending: []} = ps, type) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(ps.router, bytes)
        server_recv_frame_of_type(sock, %{ps | router: router, pending: frames}, type)

      other ->
        raise "scripted upstream recv failed: #{inspect(other)}"
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end
end
