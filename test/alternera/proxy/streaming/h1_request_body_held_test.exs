defmodule Alternera.Proxy.Streaming.H1RequestBodyHeldTest do
  # Request body transformations on the H1 codec that reach the instance's
  # shared stores: a body spooled to the body storage directory, the
  # instance's ceiling on a held body, its disk budget for held bodies and
  # the held-bytes budget a held body claims from. The rest are tested async
  # in `H1RequestBodyTransformTest`.
  #
  # async: false — the body storage directory is the global `:storage_paths`
  # config (`spool_storage/0`), the ceiling the global `:proxy` config, and
  # the disk and held-bytes budgets' limits are the instance's, which every
  # test holding a body claims from.
  use Alternera.DataCase, async: false

  import Alternera.BodySpoolHelpers
  import Alternera.H1RequestBodyTransformHelpers

  import Alternera.PipelineExecutionHelpers, only: [await_body_outcome: 2]

  @moduletag :use_traffic_repo

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.BodyStorage
  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldDiskBudget

  setup do
    tenant = create_tenant(%{body_transformations_enabled: false})
    watch_body_inspection(tenant.id)
    {:ok, tenant: tenant}
  end

  test "with Bypass, a body the held-bytes budget cannot take goes through, recorded as such",
       %{tenant: tenant} do
    create_pipeline(
      tenant,
      [path_condition("/orders")],
      [body_op("append", %{"value" => "!"}), holds()],
      %{over_limit: "bypass"}
    )

    tenant = allow_transformations(tenant)
    with_held_bytes_limit(4)

    assert post(tenant, "/orders", "hello world") == "upstream"
    assert {_head, "hello world"} = split(upstream_request())

    assert {%{"status" => "skipped", "reason" => "held-bytes budget"}, _summary, _} =
             await_body_outcome(tenant.id, :request)
  end

  # Over the exchange's spool threshold a held body is written to the body
  # storage directory while the steps run (`Proxy.BodySpool`), and the file
  # is gone once the exchange is done.
  describe "a body over the spool threshold" do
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

    test "is spooled while the steps run, rewritten, and the file is gone after", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 200_001

      assert_received {:spilled, %{path: path, record_id: record_id}}
      assert record_id =~ "-held-request"
      assert BodyStorage.held_file?(path), path
      # The steps' body went on from the file the runner wrote it out to
      # (`Runner`'s `settle_body/3`), gone after as well.
      assert_received {:spilled, %{record_id: edited_id}}
      assert edited_id =~ "-held-request-edited-"
      refute File.exists?(path)
      assert_no_held_files(scratch)
    end

    test "a body the steps leave as it was is forwarded from the file byte for byte", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("json_remove", %{"field" => "missing"})])
      body = ~s({"data":") <> :binary.copy("y", 200_000) <> ~s("})

      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert declared_length(head) == byte_size(body)
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a chunked body over the threshold is spooled and forwarded with a Content-Length", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      chunk = :binary.copy("z", 50_000)
      framed = String.duplicate("C350\r\n" <> chunk <> "\r\n", 4) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed
             ) == "upstream"

      {head, forwarded} = split(upstream_request())
      refute head =~ ~r/transfer-encoding/i
      assert forwarded == String.duplicate(chunk, 4) <> "!"
      assert declared_length(head) == 200_001
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "with Bypass, a chunked body over the limit goes on from its spool's file", %{
      tenant: tenant,
      scratch: scratch
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), holds()],
        %{body_max_bytes: 100_000, over_limit: "bypass"}
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      chunks = for c <- ~w(a b c d), do: :binary.copy(c, 40_000)
      framed = Enum.map_join(chunks, &("9C40\r\n" <> &1 <> "\r\n")) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed
             ) == "upstream"

      # The held start (spilled to a file) went first, then the rest from
      # the socket, in order and unchanged.
      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == Enum.join(chunks)
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    # A limit above the 16 MiB a bypass once had to stay under: the held
    # start, past 16 MiB, goes on from the spool's file, never read whole.
    test "with Bypass and a limit above 16 MiB, a body over it goes on from its spool's file",
         %{tenant: tenant, scratch: scratch} do
      limit = 16_777_216 + 1

      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("append", %{"value" => "!"}), holds()],
        %{body_max_bytes: limit, over_limit: "bypass"}
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      chunks = for i <- 0..259, do: :binary.copy(<<?a + rem(i, 26)>>, 65_536)
      framed = Enum.map_join(chunks, &("10000\r\n" <> &1 <> "\r\n")) <> "0\r\n\r\n"

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
                 "Connection: close\r\n\r\n" <> framed,
               timeout: 15_000
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert dechunk(forwarded) == Enum.join(chunks)

      # The body was held, spilled to this tenant's request spool, and
      # crossed the limit: the steps were skipped for it.
      tenant_id = tenant.id
      assert_received {:spilled, %{tenant_id: ^tenant_id, record_id: record_id}}
      assert record_id =~ "-held-request"

      assert {%{"status" => "skipped", "reason" => "body over the limit"}, _summary, _} =
               await_body_outcome(tenant.id, :request)

      assert_no_held_files(scratch)
    end

    test "a gzip body is decoded into a spool of its own", %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = :binary.copy("abcdefgh", 25_000)
      gzipped = :zlib.gzip(plain)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <>
                 gzipped
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert :zlib.gunzip(forwarded) == plain <> "!"
      assert_received {:spilled, %{path: spool_path, record_id: record_id}}
      assert record_id =~ "-held-request-decoded"
      assert BodyStorage.held_file?(spool_path), spool_path
      assert_no_held_files(scratch)
    end

    # A body that does not shrink much compresses into a spool of its own
    # (`BodySpool.open_encoded/1`), sent from its file and gone after.
    test "a gzip body compressed again past the threshold is sent from a file", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])
      plain = Base.encode16(:crypto.strong_rand_bytes(150_000))
      gzipped = :zlib.gzip(plain)

      assert request(
               tenant,
               "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Encoding: gzip\r\n" <>
                 "Content-Length: #{byte_size(gzipped)}\r\nConnection: close\r\n\r\n" <>
                 gzipped
             ) == "upstream"

      {_head, forwarded} = split(upstream_request())
      assert :zlib.gunzip(forwarded) == plain <> "!"
      assert_encoded_spill(:request)
      assert_no_held_files(scratch)
    end

    # The JSON action cannot stream, so the body is held (an append alone
    # would stream: no body is over an unlimited limit, D-10).
    test "a pipeline without a limit (0) holds a body past the tenant's cap", %{
      tenant: tenant,
      scratch: scratch
    } do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("json_remove", %{"field" => "missing"}), body_op("append", %{"value" => "!"})],
        %{
          body_max_bytes: 0
        }
      )

      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          body_inspect_max_bytes: 1024
        })

      body = :binary.copy("u", 300_000)
      assert post(tenant, "/orders", body) == "upstream"

      {head, forwarded} = split(upstream_request())
      assert forwarded == body <> "!"
      assert declared_length(head) == 300_001
      assert_received {:spilled, _}
      assert_no_held_files(scratch)
    end

    test "a spooled body whose content type alone changed is recorded by its file", %{
      tenant: tenant,
      scratch: scratch
    } do
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "retype #{System.unique_integer([:positive])}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [path_condition("/orders")],
        body_max_bytes: 1_048_576,
        on_receive: [
          %{"plugin" => "script", "settings" => %{"source" => ~s|return req.body, "text/csv"|}}
        ]
      })

      Pipelines.Engine.clear_cache(tenant.id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

      # A large body is kept as a file only for a host on the file-storage
      # list, the rewritten copy as the original.
      tenant =
        allow_transformations(tenant, %{
          spool_threshold_bytes: 65_536,
          save_large_payload_to_file_domains: ["127.0.0.1"]
        })

      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      {head, forwarded} = split(upstream_request())
      assert forwarded == body
      assert head =~ ~r/content-type: text\/csv/i

      recorded = await_recorded_exchange(tenant.id)

      assert %{"request" => %{"storage_type" => "file", "file_path" => path, "size" => 200_000}} =
               recorded.rewritten

      assert File.read!(path) == body
      assert_no_held_files(scratch)
    end

    test "with Bypass, a spool that cannot write bypasses the steps and sends the bytes untouched",
         %{tenant: tenant, scratch: scratch} do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      break_storage(scratch)
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "spool failed"}, _summary, _} =
               await_body_outcome(tenant.id, :request)
    end
  end

  # No hold is larger than the instance's ceiling on one held body
  # (`HeldDiskBudget.body_max_bytes/0`): a pipeline's limit of 0 holds up
  # to it, and a body past it is refused whatever On error answers.
  describe "the instance's ceiling on a held body" do
    setup do
      before = Application.get_env(:alternera, :proxy, [])

      Application.put_env(
        :alternera,
        :proxy,
        Keyword.put(before, :held_body_max_bytes, 100_000)
      )

      on_exit(fn -> Application.put_env(:alternera, :proxy, before) end)
      spool_storage()
    end

    defp ceiling_pipeline(tenant, extra) do
      create_pipeline(
        tenant,
        [path_condition("/orders")],
        [body_op("json_remove", %{"field" => "missing"})],
        Map.merge(%{body_max_bytes: 0}, extra)
      )

      allow_transformations(tenant, %{spool_threshold_bytes: 65_536, body_inspect_max_bytes: 1024})
    end

    test "a declared body past it is answered 413, even when On error answers 200", %{
      tenant: tenant
    } do
      tenant =
        ceiling_pipeline(tenant, %{
          on_error: [%{"plugin" => "respond", "settings" => %{"status" => "200", "body" => "ok"}}]
        })

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 150000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("x", 150_000),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      refute_upstream_request()
    end

    test "a chunked body that crosses it is answered 413 and its spool removed", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = ceiling_pipeline(tenant, %{})
      chunk = :binary.copy("x", 40_000)
      chunked = "9C40\r\n" <> chunk <> "\r\n"

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n" <> chunked <> chunked <> chunked <> "0\r\n\r\n",
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 413/
      assert head =~ ~r/\r\nconnection: close/i
      refute_upstream_request()
      assert_no_held_files(scratch)
    end

    test "a body under it is held as before", %{tenant: tenant, scratch: scratch} do
      tenant = ceiling_pipeline(tenant, %{})
      body = ~s({"a":") <> :binary.copy("u", 80_000) <> ~s("})

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())
      assert_no_held_files(scratch)
    end
  end

  # Spool files claim the instance's disk budget (`HeldDiskBudget`) as they
  # grow; a full budget is the instance's load, so a request refused for it
  # is answered 503 with a Retry-After.
  describe "the disk budget for held bodies" do
    setup do
      before = HeldDiskBudget.set_limit(1)
      on_exit(fn -> HeldDiskBudget.set_limit(before) end)
      spool_storage()
    end

    test "with Refuse, a body the budget cannot take is answered 503 with Retry-After", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})])

      {head, _answer} =
        request(
          tenant,
          "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nContent-Length: 200000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("x", 200_000),
          full: true
        )

      assert head =~ ~r/^HTTP\/1.1 503/
      assert head =~ ~r/\r\nretry-after: 2\r\n/i
      refute_upstream_request()
      assert_no_held_files(scratch)
    end

    test "with Bypass, the body goes through untouched, recorded as such", %{
      tenant: tenant,
      scratch: scratch
    } do
      tenant = spooling_pipeline(tenant, [body_op("append", %{"value" => "!"})], "bypass")
      body = :binary.copy("x", 200_000)

      assert post(tenant, "/orders", body) == "upstream"
      assert {_head, ^body} = split(upstream_request())

      assert {%{"status" => "skipped", "reason" => "held-disk budget"}, _summary, _} =
               await_body_outcome(tenant.id, :request)

      assert_no_held_files(scratch)
    end
  end

  # A request whose body steps all stream (`Runner.plan_body/4`) is not
  # held: its head goes upstream at once, chunked, and the body passes
  # through the steps as the client sends it.

  # A request whose body steps all stream keeps the body as sent in a spool
  # for the recording.
  describe "a request whose steps all stream" do
    # The spool keeping the body as sent has spilled to a file by then: a
    # client that leaves mid-body must not leave it behind.
    test "a client that leaves mid-body leaves no file", %{tenant: tenant} do
      %{scratch: scratch} = spool_storage()
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
      {client, task, host} = open_client(tenant, start_reporting_upstream())

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("p", 200_000)
        )

      await_upstream_part(String.duplicate("p", 100))
      assert_receive {:spilled, %{path: spool_path, record_id: record_id}}, 2_000
      assert record_id =~ "-held-streamed-request"
      assert BodyStorage.held_file?(spool_path), spool_path
      :ok = :gen_tcp.close(client)

      Task.await(task, 3_000)
      assert_no_held_files(scratch)
    end

    # The same spool, kept for the recording of a request that completes, is
    # released once the exchange is recorded, whether the response goes
    # through as it came or a response step streams it too.
    for {label, response_ops} <- [
          {"as it came", []},
          {"through a response step", [%{"type" => "body", "action" => "append", "value" => "?"}]}
        ] do
      test "an answered request leaves no file, its response #{label}", %{tenant: tenant} do
        %{scratch: scratch} = spool_storage()

        create_pipeline(
          tenant,
          [path_condition("/orders")],
          [body_op("append", %{"value" => "!"})],
          %{response_transformations: unquote(Macro.escape(response_ops))}
        )

        tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
        {client, task, host} = open_client(tenant, start_reporting_upstream())

        :ok =
          :gen_tcp.send(
            client,
            "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
              "Connection: close\r\n\r\n" <> :binary.copy("p", 300_000)
          )

        assert_receive {:spilled, %{record_id: record_id}}, 2_000
        assert record_id =~ "-held-streamed-request"
        assert recv_all(client) =~ "upstream"

        Task.await(task, 3_000)
        assert_no_held_files(scratch)
      end
    end

    # The whole body has gone upstream, then the upstream fails: the spool
    # goes with the 502's recording, as it does with an answer's.
    test "a request whose upstream fails after the body leaves no file", %{tenant: tenant} do
      %{scratch: scratch} = spool_storage()
      create_pipeline(tenant, [path_condition("/orders")], [body_op("append", %{"value" => "!"})])
      tenant = allow_transformations(tenant, %{spool_threshold_bytes: 65_536})
      {client, task, host} = open_client(tenant, start_resetting_upstream("0\r\n\r\n"))

      :ok =
        :gen_tcp.send(
          client,
          "POST /orders HTTP/1.1\r\nHost: #{host}\r\nContent-Length: 300000\r\n" <>
            "Connection: close\r\n\r\n" <> :binary.copy("p", 300_000)
        )

      assert_receive {:spilled, %{record_id: record_id}}, 2_000
      assert record_id =~ "-held-streamed-request"
      assert recv_all(client) =~ "HTTP/1.1 502"

      Task.await(task, 3_000)
      assert_no_held_files(scratch)
    end
  end
end
