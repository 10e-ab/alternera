# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodySpoolTest do
  @moduledoc """
  Held bodies on disk (spec 047, T062: B-7, B-11…B-14), in every door ×
  evaluation mode × HTTP/1.1 and h2c (h2c at the forward door only):

    * B-7: `body_max_bytes: 0` (no limit) and a regex over 20 MiB request
      and response bodies, and a 100 MiB request (`:large_body`): spooled,
      rewritten whole; the output is checked by hash.
    * B-11: a 2 MiB body held while a slow step runs: a `-held-` file
      exists during the step and is gone after it.
    * B-12: a Configuration step lowers the spool threshold to 64 KiB: a
      200 KB body is spooled; without it, it is not.
    * B-13: a 5 MiB gzip response: decoded into a spool of its own,
      rewritten and compressed again; the client's decoded body matches.
    * B-14 (forward door, HTTP/1.1): the tenant's storage directory made
      read-only for the test: the spool fails and, with `over_limit:
      bypass`, the step is skipped with "spool failed" and the bytes go on
      untouched.
    * B-15: a body of unknown length (chunked, or h2c without a length)
      under a 64 MiB spool threshold claims memory a step at a time: with
      the held-bytes budget at 512 KiB, far under the threshold a claim of
      the whole hold would take, it is still held for the slow step, spills
      to disk when a step does not fit and goes on whole; with the budget
      as configured the same body stays in memory. The slow step sends the
      body by its handle, so the step itself claims nothing.

  The slow step is a Request step that sends the held body to the file's
  upstream, which waits 2.5 s before answering. Every test ends with
  `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_spool_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe

  require Logger

  @moduletag :system_test

  @mib 1_048_576
  @stall_ms 2_500

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodySpool")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    caller = H.caller!(ctx)

    service =
      "http://localhost:#{ctx.upstreams.plain.port}/service/gen/16/1/binary?stall_after=1&stall_ms=#{@stall_ms}"

    slow =
      H.request_as(caller, %{
        "method" => "POST",
        "url" => service,
        "source" => %{"in" => "request_body"},
        "target" => %{"in" => "vars", "name" => "svc"},
        "timeout_ms" => 20_000
      })

    H.create_pipeline!(ctx, "b7 unlimited", "/spool-b7/", %{
      body_max_bytes: 0,
      on_receive: [rewrite("b7-req")],
      on_send: [rewrite("b7-resp")]
    })

    H.create_pipeline!(ctx, "b11 slow", "/spool-b11/", %{
      body_max_bytes: 4 * @mib,
      on_receive: [rewrite("b11-req"), slow]
    })

    H.create_pipeline!(ctx, "b12 threshold", "/spool-b12/", %{
      on_receive: [
        H.configuration(%{"spool_threshold_bytes" => 65_536}),
        rewrite("b12-req"),
        slow
      ]
    })

    H.create_pipeline!(ctx, "b12 default", "/spool-b12d/", %{
      on_receive: [rewrite("b12d-req"), slow]
    })

    H.create_pipeline!(ctx, "b13 gzip", "/spool-b13/", %{
      body_max_bytes: 8 * @mib,
      on_send: [rewrite("b13-resp")]
    })

    H.create_pipeline!(ctx, "b14 read-only", "/spool-b14/", %{
      body_max_bytes: 4 * @mib,
      over_limit: "bypass",
      on_receive: [rewrite("b14-req")]
    })

    H.create_pipeline!(ctx, "b15 steps", "/spool-b15/", %{
      on_receive: [H.configuration(%{"spool_threshold_bytes" => 64 * @mib}), slow]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp rewrite(id),
    do:
      Map.put(
        H.transform([%{"action" => "regex_replace", "pattern" => "A", "replacement" => "a"}]),
        "id",
        id
      )

  defp post(ctx, path, bytes, opts \\ []),
    do:
      PipelineMatrix.send!(
        ctx,
        [method: "POST", path: path, body: {:gen, bytes, 31, :binary}, read: :full] ++ opts
      )

  defp rewritten_sha(bytes, seed) do
    bytes
    |> BodyGen.stream(seed, :binary)
    |> Stream.map(&String.replace(&1, "A", "a"))
    |> BodyGen.sha256_of()
  end

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp echo(ctx, response) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)} #{inspect(response.body)}"

    Jason.decode!(response.body)
  end

  defp body_phase(ctx, response, side),
    do: get_in(H.execution!(ctx, response.test_id), ["summary", "body", side])

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  # Sends the request in a task and samples the tenant's spool files until
  # it is answered: the largest new file seen, or nil.
  defp send_watching_spool(ctx, path, bytes, opts \\ []) do
    task = Task.async(fn -> post(ctx, path, bytes, opts) end)
    watch(ctx, task, nil, System.monotonic_time(:millisecond) + 120_000)
  end

  defp watch(ctx, task, largest, deadline) do
    largest =
      ctx.tenant.id
      |> ProxyProbe.spool_files()
      |> Enum.reject(&MapSet.member?(ctx.baseline.spool, &1.path))
      |> Enum.reduce(largest, fn file, acc ->
        if acc && acc.bytes >= file.bytes, do: acc, else: file
      end)

    case Task.yield(task, 100) do
      {:ok, result} ->
        {result, largest}

      nil ->
        if System.monotonic_time(:millisecond) > deadline do
          Task.shutdown(task, :brutal_kill)
          flunk("the request did not finish in 120 s")
        end

        watch(ctx, task, largest, deadline)
    end
  end

  @tag :large_body
  test "B-7: without a limit, 20 MiB bodies are spooled and rewritten whole", ctx do
    size = 20 * @mib

    request = post(ctx, "/spool-b7/echo", size)
    assert echo(ctx, request)["body_sha256"] == hex(rewritten_sha(size, 31))
    assert %{"status" => "applied"} = body_phase(ctx, request, "request")

    response =
      PipelineMatrix.send!(ctx, path: "/spool-b7/gen/#{size}/32/binary?length=1", read: :hash)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_sha256 == rewritten_sha(size, 32)
    assert %{"status" => "applied"} = body_phase(ctx, response, "response")

    settle(ctx)
  end

  @tag :large_body
  test "B-7: without a limit, a 100 MiB request is spooled and rewritten whole", ctx do
    size = 100 * @mib

    request = post(ctx, "/spool-b7/echo", size)
    assert echo(ctx, request)["body_sha256"] == hex(rewritten_sha(size, 31))
    assert %{"status" => "applied"} = body_phase(ctx, request, "request")

    settle(ctx)
  end

  test "B-11: a held 2 MiB body has a spool file while a slow step runs, none after", ctx do
    size = 2 * @mib

    {response, largest} = send_watching_spool(ctx, "/spool-b11/echo", size)
    assert echo(ctx, response)["body_sha256"] == hex(rewritten_sha(size, 31))
    assert largest != nil, "#{ctx.label}: no -held- file appeared during the slow step"
    assert largest.bytes >= size

    settle(ctx)
  end

  test "B-12: a Configuration step lowers the spool threshold, so a 200 KB body is spooled",
       ctx do
    size = 200_000

    {lowered, spooled} = send_watching_spool(ctx, "/spool-b12/echo", size)
    assert echo(ctx, lowered)["body_sha256"] == hex(rewritten_sha(size, 31))
    assert spooled != nil, "#{ctx.label}: a 200 KB body over a 64 KiB threshold was not spooled"

    # The first file goes once that exchange is recorded: until then the
    # watch below would take it for the second one's.
    settle(ctx)

    {default, kept} = send_watching_spool(ctx, "/spool-b12d/echo", size)
    assert echo(ctx, default)["body_sha256"] == hex(rewritten_sha(size, 31))

    assert kept == nil,
           "#{ctx.label}: a 200 KB body under the 1 MiB default was spooled: #{inspect(kept)}"

    settle(ctx)
  end

  test "B-15: a body of unknown length claims memory in steps and spills when one does not fit",
       ctx do
    size = 2 * @mib

    # Claimed whole, the 64 MiB threshold would not fit; the first step
    # does, and the step after 512 KiB is refused, so the body moves to disk.
    {stepped, spooled} =
      ProxyProbe.with_budget!(512 * 1024, fn ->
        send_watching_spool(ctx, "/spool-b15/echo", size, chunked: true)
      end)

    assert echo(ctx, stepped)["body_sha256"] == hex(BodyGen.sha256(size, 31, :binary))

    assert spooled != nil,
           "#{ctx.label}: a body the held-bytes budget could not take in memory was not spooled"

    settle(ctx)

    # The budget as configured: 2 MiB under the 64 MiB threshold stays in memory.
    {kept, none} = send_watching_spool(ctx, "/spool-b15/echo", size, chunked: true)
    assert echo(ctx, kept)["body_sha256"] == hex(BodyGen.sha256(size, 31, :binary))
    assert none == nil, "#{ctx.label}: a 2 MiB body under a 64 MiB threshold was spooled"

    settle(ctx)
  end

  test "B-13: a 5 MiB gzip response is decoded, rewritten and compressed again", ctx do
    size = 5 * @mib

    response =
      PipelineMatrix.send!(ctx, path: "/spool-b13/gen/#{size}/33/binary?gzip=1", read: :full)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    coding = PipelineClient.header(response, "content-encoding")
    decoded = if coding == "gzip", do: :zlib.gunzip(response.body), else: response.body
    assert coding == "gzip", "#{ctx.label}: the response came back #{inspect(coding)}"
    assert byte_size(decoded) == size
    assert BodyGen.sha256_of(decoded) == rewritten_sha(size, 33)
    assert %{"status" => "applied"} = body_phase(ctx, response, "response")

    settle(ctx)
  end

  test "B-14: when the spool cannot be written, the body goes on untouched", ctx do
    if ctx.door != :forward or ctx.protocol != :http1 do
      IO.puts("B-14 runs at the forward door over HTTP/1.1 only (#{ctx.label})")
    else
      dir = ProxyProbe.storage_dir(ctx.tenant.id)

      case File.stat(dir) do
        {:ok, %File.Stat{mode: mode}} ->
          size = 2 * @mib
          File.chmod!(dir, 0o500)

          response =
            try do
              post(ctx, "/spool-b14/echo", size)
            after
              File.chmod!(dir, Bitwise.band(mode, 0o7777))
            end

          assert echo(ctx, response)["body_sha256"] == hex(BodyGen.sha256(size, 31, :binary))

          assert %{"status" => "skipped", "reason" => "spool failed"} =
                   body_phase(ctx, response, "request")

          settle(ctx)

        {:error, reason} ->
          Logger.warning(
            "B-14 skipped: the storage directory #{dir} is not on this machine (#{inspect(reason)})"
          )
      end
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
