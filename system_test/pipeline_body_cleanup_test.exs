# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyCleanupTest do
  @moduledoc """
  What a held body leaves behind when an exchange ends badly (spec 047,
  T063: B-15…B-17), in every door × evaluation mode × HTTP/1.1 (with a
  content-length and chunked) and h2c (forward door only):

    * B-15: the client aborts a 50 MiB upload at 25 MiB while the body is
      held and spooled: no `-held-` file is left and no held bytes.
    * B-16: the upstream drops the connection 25 MiB into a 50 MiB
      response the pipeline holds: the client gets a 502 (nothing was sent
      yet) or a reset, and no file is left.
    * B-17 (forward door, HTTP/1.1): the process holding a body is killed
      mid-spool, leaving an orphan file. The held sweep removes it; and
      since D-4 was fixed (#251) the full scan also removes an orphan in a
      date directory older than yesterday, which the hourly pass never
      reads.

  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_cleanup_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @mib 1_048_576

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyCleanup")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    H.create_pipeline!(ctx, "held", "/clean-held/", %{
      body_max_bytes: 0,
      on_receive: [rewrite("held-req")],
      on_send: [rewrite("held-resp")]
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

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp h1?(ctx), do: ctx.protocol == :http1

  defp new_spool_files(ctx),
    do:
      ctx.tenant.id
      |> ProxyProbe.spool_files()
      |> Enum.reject(&MapSet.member?(ctx.baseline.spool, &1.path))

  test "B-15: a client aborting a held upload leaves no spool file and no held bytes", ctx do
    for chunked? <- if(h1?(ctx), do: [false, true], else: [false]) do
      label = "#{ctx.label} chunked=#{chunked?}"

      aborted =
        PipelineMatrix.send!(ctx,
          method: "POST",
          path: "/clean-held/echo",
          body: {:gen, 50 * @mib, 41, :binary},
          chunked: chunked?,
          abort_after: 25 * @mib
        )

      assert aborted.aborted?,
             "#{label}: the client did not abort: #{inspect(aborted.status)} #{inspect(aborted.error)}"

      assert PipelineUpstream.seen(ctx.upstreams, aborted.test_id) == [],
             "#{label}: a held body reached the upstream"

      ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)
    end

    settle(ctx)
  end

  test "B-16: an upstream dropping a held response leaves no spool file", ctx do
    response =
      PipelineMatrix.send!(ctx,
        path: "/clean-held/gen/#{50 * @mib}/42/binary?reset_after=#{25 * @mib}",
        read: :hash
      )

    # Nothing of the held body was sent, so the proxy can still answer; a
    # reset of the stream or connection is the other outcome it may choose.
    assert response.status == 502 or (response.status == nil and response.error != nil),
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)} (#{response.body_bytes} bytes)"

    assert response.body_bytes < 25 * @mib
    settle(ctx)
  end

  test "B-17: a killed body holder leaves an orphan the held sweeps remove", ctx do
    if ctx.door != :forward or ctx.protocol != :http1 do
      IO.puts("B-17 runs at the forward door over HTTP/1.1 only (#{ctx.label})")
    else
      upload =
        Task.async(fn ->
          PipelineMatrix.send!(ctx,
            method: "POST",
            path: "/clean-held/echo",
            body: {:gen, 20 * @mib, 43, :binary},
            stall: {8 * @mib, 10_000}
          )
        end)

      orphan = await_spooled(ctx, 6 * @mib)
      ProxyProbe.kill_body_holder!()
      Task.await(upload, 60_000)

      # The spool lives on the proxy's node; ask there, not this one.
      assert ProxyProbe.call!(File, :exists?, [orphan.path]),
             "#{ctx.label}: the killed holder's spool file went with it"

      assert Enum.any?(new_spool_files(ctx), &(&1.path == orphan.path))

      # An orphan in a date directory older than yesterday, aged past the
      # sweep's hour: only the full scan (D-4, fixed in #251) reads it.
      old = copy_into_old_date_dir!(ctx, orphan.path, 3)

      try do
        # mtimes have one-second resolution: an orphan written this second
        # is not older than an age of 0.
        Process.sleep(1_100)
        stats = ProxyProbe.force_held_sweep!(0)

        assert Enum.any?(stats.deleted_files, &(&1.path == orphan.path)),
               "#{ctx.label}: the held sweep left #{orphan.path}: #{inspect(stats)}"

        assert ProxyProbe.call!(File, :exists?, [old]),
               "the recent-scope sweep reached a 3-day-old directory"

        {:ok, _stats} = ProxyProbe.call!(AlterneraProxy.TempFileCleanup, :trigger_cleanup, [])

        refute ProxyProbe.call!(File, :exists?, [old]),
               "#{ctx.label}: the full held scan left #{old}"
      after
        ProxyProbe.call!(File, :rm, [old])
      end

      settle(ctx)
    end
  end

  # The new spool file once it holds `bytes`.
  defp await_spooled(ctx, bytes, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 30_000

    case Enum.find(new_spool_files(ctx), &(&1.bytes >= bytes)) do
      nil ->
        if System.monotonic_time(:millisecond) > deadline,
          do:
            flunk(
              "#{ctx.label}: no spool file reached #{bytes} bytes: #{inspect(new_spool_files(ctx))}"
            )

        Process.sleep(100)
        await_spooled(ctx, bytes, deadline)

      file ->
        file
    end
  end

  # A copy of `path` in the tenant's date directory `days` ago, its mtime
  # two hours back. Returns the copy's path.
  defp copy_into_old_date_dir!(ctx, path, days) do
    # The date directory is relative to the proxy's working directory:
    # expanded there, not against this node's.
    relative =
      ProxyProbe.call!(AlterneraProxy.BodyStorage, :date_dir, [
        ctx.tenant.id,
        Date.add(ProxyProbe.proxy_today(), -days)
      ])

    dir = ProxyProbe.call!(Path, :expand, [relative])

    copy = Path.join(dir, Path.basename(path))
    :ok = ProxyProbe.call!(File, :mkdir_p, [dir])
    :ok = ProxyProbe.call!(File, :cp, [path, copy])
    two_hours_ago = System.os_time(:second) - 7_200
    :ok = ProxyProbe.call!(File, :touch, [copy, two_hours_ago])
    copy
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
