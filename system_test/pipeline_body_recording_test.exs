# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyRecordingTest do
  @moduledoc """
  How a large rewritten body is recorded (spec 047, T066: B-18…B-21), at
  the forward door in both evaluation modes, over HTTP/1.1 and h2c (M-fwd:
  recording does not depend on the door). Since D-3 was fixed (#255) a
  rewritten body follows the rules an exchange's own bodies follow:

    * B-18: with the host on `save_large_payload_to_file_domains`, a 5 MiB
      rewritten body held on disk is recorded by renaming the spool into
      place: the entry is a file, the `-held-` spool is gone, and reading
      the body after the pipelines gives the rewritten bytes.
    * B-19: with body redaction on, the 5 MiB rewritten copy is stored
      redacted, and so is a 40 MiB one (`:large_body`): a regex step's
      output is in memory and is redacted there. A 40 MiB streamed copy
      (an append's output, teed into a file) is over what can be read
      into memory to redact, so only its redacted start is kept
      (`truncated`, reason `too_large_to_redact`), never the whole copy
      unredacted.
    * B-20: with the host off that list, the rewritten copy keeps its first
      bytes only (`truncated`), as an original would.
    * B-21: the tenant's mask patterns apply when the spooled rewritten body
      is shown.

  The bodies after the pipelines have no HTTP endpoint; they are read the
  way the monitor reads them (`Proxy.RewrittenBodies.read/2`,
  `RewrittenBodyComponents.after_pipelines_record/3`), on the proxy node.
  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_recording_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c], doors: [:forward])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe
  alias AlterneraProxy.SystemTest.SystemTestHelper

  require Logger

  @moduletag :system_test

  @mib 1_048_576
  @secret "s3cretvaluezz"
  @marker "secret=#{@secret}&"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyRecording")

    PipelineMatrix.put_tenant_settings!(ctx, %{
      body_transformations_enabled: true,
      save_large_payload_to_file_domains: ["localhost"],
      redaction_enabled: false,
      redact_body_patterns: [],
      mask_body_patterns: []
    })

    H.create_pipeline!(ctx, "rewrite", "/rec-rewrite/", %{
      body_max_bytes: 64 * @mib,
      on_receive: [
        Map.put(
          H.transform([%{"action" => "regex_replace", "pattern" => "A", "replacement" => "a"}]),
          "id",
          "rec-rewrite"
        )
      ]
    })

    H.create_pipeline!(ctx, "append", "/rec-append/", %{
      on_receive: [
        Map.put(H.transform([%{"action" => "append", "value" => "+X"}]), "id", "rec-append")
      ]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  # A body with the marker first, then a generated body.
  defp body(bytes, seed),
    do: {:chunks, Stream.concat([@marker], BodyGen.stream(bytes, seed, :binary))}

  defp rewritten_sha(bytes, seed) do
    [@marker]
    |> Stream.concat(BodyGen.stream(bytes, seed, :binary))
    |> Stream.map(&String.replace(&1, "A", "a"))
    |> BodyGen.sha256_of()
  end

  defp send_rewritten(ctx, bytes, seed, path \\ "/rec-rewrite/echo") do
    response = PipelineMatrix.send!(ctx, method: "POST", path: path, body: body(bytes, seed))

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    H.recorded!(ctx, response.test_id)
  end

  defp entry(exchange), do: exchange.rewritten_bodies["request"]

  # The file-storage list as the database and as the proxy's settings cache
  # have it, for a failure message.
  defp file_domains(ctx) do
    db = SystemTestHelper.get_system_test_tenant().save_large_payload_to_file_domains

    cached =
      ProxyProbe.call!(AlterneraProxy.Settings, :get_save_large_payload_to_file_domains, [
        ctx.tenant.id
      ])

    "file domains: db #{inspect(db)}, proxy cache #{inspect(cached)}"
  end

  # Tenant settings for one test, put back after it.
  defp with_settings(ctx, attrs, fun) do
    original = Map.take(SystemTestHelper.get_system_test_tenant(), Map.keys(attrs))
    {:ok, _} = SystemTestHelper.update_tenant_via_api(ctx.tenant.id, attrs)

    try do
      fun.()
    after
      case SystemTestHelper.update_tenant_via_api(ctx.tenant.id, original) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("could not restore #{inspect(original)}: #{inspect(error)}")
      end
    end
  end

  defp read_after_pipelines(exchange),
    do: ProxyProbe.call!(AlterneraProxy.Proxy.RewrittenBodies, :read, [exchange, :request])

  test "B-18: a held rewritten body is recorded by renaming its spool", ctx do
    size = 5 * @mib
    exchange = send_rewritten(ctx, size, 70)
    entry = entry(exchange)

    assert entry["storage_type"] == "file",
           "#{ctx.label}: #{inspect(Map.delete(entry, "text"))}; #{file_domains(ctx)}"

    assert entry["size"] == size + byte_size(@marker)

    assert {:ok, body, _content_type} = read_after_pipelines(exchange)
    assert BodyGen.sha256_of(body) == rewritten_sha(size, 70)

    # The spool was renamed into place, not copied: no -held- file is left.
    settle(ctx)
  end

  test "B-19: under body redaction the rewritten copy is stored redacted", ctx do
    with_settings(ctx, %{redaction_enabled: true, redact_body_patterns: [@secret]}, fn ->
      exchange = send_rewritten(ctx, 5 * @mib, 71)
      assert {:ok, body, _content_type} = read_after_pipelines(exchange)
      refute body =~ @secret, "#{ctx.label}: the rewritten copy was stored unredacted"
      assert byte_size(body) > 5 * @mib - 64
    end)

    settle(ctx)
  end

  @tag :large_body
  test "B-19: 40 MiB rewritten copies are redacted, or keep only a redacted start", ctx do
    with_settings(ctx, %{redaction_enabled: true, redact_body_patterns: [@secret]}, fn ->
      held = send_rewritten(ctx, 40 * @mib, 72)

      assert %{"storage_type" => "file"} = entry(held),
             "#{ctx.label}: #{inspect(Map.delete(entry(held), "text"))}"

      assert {:ok, body, _content_type} = read_after_pipelines(held)
      refute body =~ @secret, "#{ctx.label}: a 40 MiB rewritten copy was stored unredacted"
      assert String.starts_with?(body, "secret=")

      streamed = send_rewritten(ctx, 40 * @mib, 75, "/rec-append/echo")

      assert %{
               "storage_type" => "inline_text",
               "truncated" => true,
               "reason" => "too_large_to_redact",
               "text" => text
             } = entry(streamed),
             "#{ctx.label}: #{inspect(Map.delete(entry(streamed), "text"))}"

      # The append step adds "+X" after the marker and the generated bytes.
      assert entry(streamed)["size"] == 40 * @mib + byte_size(@marker) + byte_size("+X")
      assert String.starts_with?(text, "secret=")
      refute text =~ @secret, "#{ctx.label}: the kept start of a 40 MiB copy is unredacted"
      assert read_after_pipelines(streamed) == {:error, :truncated}
    end)

    settle(ctx)
  end

  test "B-20: off the file-storage list, the rewritten copy keeps its first bytes", ctx do
    with_settings(ctx, %{save_large_payload_to_file_domains: []}, fn ->
      size = 2 * @mib
      exchange = send_rewritten(ctx, size, 73)
      entry = entry(exchange)

      assert entry["truncated"] == true, "#{ctx.label}: #{inspect(Map.delete(entry, "text"))}"
      assert entry["size"] == size + byte_size(@marker)
      assert entry["storage_type"] in ["inline_text", "inline_binary"]
      assert read_after_pipelines(exchange) == {:error, :truncated}
    end)

    settle(ctx)
  end

  test "B-21: the tenant's mask patterns apply to a spooled rewritten body shown", ctx do
    with_settings(ctx, %{mask_body_patterns: [@secret]}, fn ->
      exchange = send_rewritten(ctx, 5 * @mib, 74)
      assert entry(exchange)["storage_type"] == "file", "#{ctx.label}: #{file_domains(ctx)}"

      assert {:ok, record, _cut?} =
               ProxyProbe.call!(
                 AlterneraProxyWeb.Components.RewrittenBodyComponents,
                 :after_pipelines_record,
                 [
                   exchange,
                   :request,
                   ctx.tenant.id
                 ]
               )

      shown = record.request_text_body

      assert is_binary(shown) and shown =~ "secret=",
             "#{ctx.label}: #{inspect(shown && binary_part(shown, 0, min(200, byte_size(shown))))}"

      refute shown =~ @secret, "#{ctx.label}: the shown body was not masked"

      # Unmasked, the stored body still holds the value.
      assert {:ok, stored, _} = read_after_pipelines(exchange)
      assert stored =~ @secret
    end)

    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
