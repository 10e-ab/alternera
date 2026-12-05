defmodule Alternera.Proxy.Streaming.H1ResponseBodyHeldTest do
  # Response body transformations on the H1 codec that reach the instance's
  # shared stores: a body spooled to the body storage directory, a spool that
  # cannot write, and the held-bytes budget a held body claims from. The rest
  # are tested async in `H1ResponseBodyTransformTest`.
  #
  # async: false — the body storage directory is the global `:storage_paths`
  # config (`spool_storage/0`), and the held-bytes budget's limit and line are
  # the instance's, which every test holding a body claims from.
  use Alternera.DataCase, async: false

  import Alternera.BodySpoolHelpers
  import Alternera.H1ResponseBodyTransformHelpers

  import Alternera.PipelineExecutionHelpers, only: [await_body_outcome: 2]

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.BodyStorage
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.H1PoolForwarder

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    watch_body_inspection(tenant.id)
    {:ok, tenant: tenant}
  end

  test "with Bypass, a body the held-bytes budget cannot take goes through, recorded as such", %{
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), holds()],
      %{over_limit: "bypass"}
    )

    tenant = allow_transformations(tenant)
    with_held_bytes_limit(4)

    {_head, body} = exchange(tenant, upstream_response("hello world"))
    assert body =~ "hello world"
    refute body =~ "!"

    assert {%{"status" => "skipped", "reason" => "held-bytes budget"}, _summary, _} =
             await_body_outcome(tenant.id, :response)
  end

  # The response waits in the held-bytes budget's line (the test holds the
  # whole budget); the client hangs up meanwhile and the wait ends at its
  # next check, well before the 10 s it would otherwise last.
  @tag skip:
         if(match?({:unix, os} when os in [:linux, :darwin], :os.type()),
           do: false,
           else: "no TCP state on this system (Streaming.PeerClosed)"
         )
  test "a response waiting for memory leaves the line when the client hangs up", %{
    tenant: tenant
  } do
    create_pipeline(tenant, [path_condition("/orders")], [
      body_op("append", %{"value" => "!"}),
      holds()
    ])

    tenant = allow_transformations(tenant)
    with_held_bytes_limit(1_000)
    {:ok, whole} = HeldBytesBudget.claim(1_000)
    on_exit(fn -> HeldBytesBudget.release(whole) end)

    upstream_port = start_upstream(upstream_response("hello world"))
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    assert Enum.any?(1..200, fn _ ->
             HeldBytesBudget.stats().waiting == 1 or (Process.sleep(10) && false)
           end)

    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.close(client)

    assert Enum.any?(1..200, fn _ ->
             HeldBytesBudget.stats().waiting == 0 or (Process.sleep(10) && false)
           end)

    assert System.monotonic_time(:millisecond) - started < 2_000
    Task.await(task, 5_000)
  end

  describe "a response body over the spool threshold" do
    setup do
      spool_storage()
    end

    defp spooling_pipeline(tenant, transformations, over_limit \\ "refuse") do
      create_pipeline(tenant, [path_condition("/orders")], transformations ++ [holds()], %{
        body_max_bytes: 1_048_576,
        over_limit: over_limit
      })

      allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
    end

    test "is spooled, rewritten, and the file is gone after", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      big = :binary.copy("x", 200_000)

      {head, body} = exchange(tenant, upstream_response(big))
      assert body == big <> "!"
      assert declared_length(head) == 200_001

      assert_received {:spilled, %{path: path, record_id: record_id}}
      assert record_id =~ "-held-response"
      assert BodyStorage.held_file?(path), path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-response-edited-"
      refute File.exists?(path)
      assert_no_held_files(scratch)
    end

    test "a body the steps leave as it was goes out from the file byte for byte", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("json_remove", %{"field" => "missing"})])
      big = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      {head, body} = exchange(tenant, upstream_response(big))
      # Sent as it came, re-framed as chunked like any buffered body.
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == big
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a chunked, gzip response is decoded into a spool and compressed again", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = :binary.copy("abcdefgh", 25_000)
      gzipped = :zlib.gzip(plain)
      size = Integer.to_string(byte_size(gzipped), 16)

      {head, body} =
        exchange(
          tenant,
          "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n#{size}\r\n" <> gzipped <> "\r\n0\r\n\r\n"
        )

      assert declared_length(head) == byte_size(body)
      assert :zlib.gunzip(body) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-response-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(scratch)
    end

    # A body that does not shrink much compresses into a spool of its own
    # (`BodySpool.open_encoded/1`), sent from its file and gone after.
    test "a gzip response compressed again past the threshold goes out from a file", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = Base.encode16(:crypto.strong_rand_bytes(150_000))
      gzipped = :zlib.gzip(plain)

      {head, body} =
        exchange(
          tenant,
          "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: " <>
            "#{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <> gzipped
        )

      body = if head =~ ~r/transfer-encoding: chunked/i, do: dechunk(body), else: body
      assert :zlib.gunzip(body) == plain <> "!"

      assert_encoded_spill(:response)
      assert_no_held_files(scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      break_storage(scratch)
      big = :binary.copy("x", 200_000)

      {_head, body} = exchange(tenant, upstream_response(big))
      assert dechunk(body) == big

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :response)
    end

    test "a spy evaluates the start of a spooled body", %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      create_spy(tenant, [body_contains("START")])
      big = "START" <> :binary.copy("x", 200_000)

      {head, body} = exchange(tenant, upstream_response(big))
      assert body == big <> "!"
      assert spy_result(head) == "success"
      assert_no_held_files(scratch)
    end
  end

  # The spool keeps the body as sent for the recording only: when it
  # cannot write, the client still gets every byte.
  test "a spool that cannot write loses only the recording's copy", %{tenant: tenant} do
    %{scratch: scratch} = spool_storage()
    create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
    tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
    break_storage(scratch)
    big = :binary.copy("s", 200_000)

    {head, body} = exchange(tenant, upstream_response(big))
    assert head =~ ~r/transfer-encoding: chunked/i
    assert dechunk(body) == big <> "!"
    assert_no_held_files(scratch)
  end
end
