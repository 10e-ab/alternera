# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineSecretsSurfacesTest do
  @moduledoc """
  Where a secret must not show up, and how it fails (spec 047, T034: V-6,
  V-7, V-11, V-19, V-23), in every door × evaluation mode over HTTP/1.1:

    1. An undefined `{{secret.NAME}}` fails the step `unresolved_variable`
       (502 `pipeline_failed`) and nothing reaches the upstream.
    2. A secret whose stored ciphertext cannot be decrypted. Pins D-2: the
       step stamps the reference and the wire refuses it (502), instead of
       the step failing `unresolved_variable` as 046's spec said; nothing
       reaches the upstream either way.
    3. The execution row (`transformed_url`, the summary, a Script's vars)
       holds the reference, never the value or a token.
    4. With redaction on and the header's name listed, the recording shows
       the redaction marker, not the reference or the value.
    5. The proxy's log lines written while a secret exchange fails hold
       neither the value nor a token (046 FR-017).

  The preview's "Call upstream now" (V-18) has no API, only the LiveView
  editor, and stays covered by `preview_upstream_wire_secrets_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_surfaces_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.PipelineUpstream
  alias ReactiveProxy.SystemTest.ProxyProbe
  alias ReactiveProxy.SystemTest.SecretVars
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @key "ST047_SF_KEY"
  @secret_value "sf-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 SecretSurfaces")
    SecretVars.sweep(ctx, "ST047_SF_")
    SecretVars.create!(ctx, @key, @secret_value, true)

    H.create_pipeline!(ctx, "undefined", "/sf-undefined", %{
      on_receive: [Map.put(H.set_header("X-T", SecretVars.ref("ST047_SF_NOPE")), "id", "undefined-secret")]
    })

    H.create_pipeline!(ctx, "surfaces", "/sf-surfaces", %{
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"X-Partner-Token" => "Bearer #{SecretVars.ref(@key)}"}},
              %{"type" => "query", "add" => %{"k" => SecretVars.ref(@key)}}
            ]
          }
        },
        H.script(~s{return tenant.secret("#{@key}")}, %{"target" => %{"in" => "vars", "name" => "held"}})
      ]
    })

    {:ok, ctx}
  end

  test "1. an undefined secret fails the step and sends nothing", ctx do
    response = PipelineMatrix.send!(ctx, path: "/sf-undefined/echo")

    assert response.status == 502, "#{ctx.label}: #{response.status} #{response.body}"
    assert response.body =~ "pipeline_failed"
    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == []

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "undefined-secret", "failed", error_type: "unresolved_variable")
  end

  test "2. an undecryptable secret is refused at the wire (pins D-2)", ctx do
    name = "ST047_SF_BROKEN_#{ctx.mode |> Atom.to_string() |> String.upcase()}"
    id = SecretVars.create!(ctx, name, "broken-#{System.unique_integer([:positive])}", true)

    # Corrupt the stored ciphertext before any exchange loads it; the create
    # above invalidated the tenant's variable cache.
    {:ok, %{num_rows: 1}} =
      ReactiveProxy.Repo.query(
        "UPDATE variables SET encrypted_value = $1 WHERE id = $2",
        [:crypto.strong_rand_bytes(48), Ecto.UUID.dump!(id)]
      )

    path = "/sf-broken-#{ctx.mode}"
    H.create_pipeline!(ctx, "broken #{ctx.mode}", path, %{on_receive: [H.set_header("X-B", SecretVars.ref(name))]})

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    # Pins D-2 (spec 047): 502 at the wire, not a step failure. Flip to an
    # `unresolved_variable` step outcome if D-2 is ever changed.
    assert response.status == 502, "#{ctx.label}: #{response.status} #{response.body}"
    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == []
  end

  test "3. the execution row holds the reference, not the value", ctx do
    response = PipelineMatrix.send!(ctx, path: "/sf-surfaces/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"

    execution = H.execution!(ctx, response.test_id)
    SecretVars.refute_leak(execution, @key, @secret_value, "the execution row (#{ctx.label})")

    assert URI.decode(execution["transformed_url"] || "") =~ "k=#{SecretVars.ref(@key)}",
           "transformed_url: #{inspect(execution["transformed_url"])}"

    assert inspect(execution["summary"], printable_limit: :infinity) =~ SecretVars.ref(@key),
           "the summary should show the Script's var as the reference"
  end

  test "4. with redaction on, a listed header is recorded redacted", ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    original = Map.take(tenant, [:redaction_enabled, :redact_headers])

    {:ok, _} =
      SystemTestHelper.update_tenant_redaction_settings(tenant, %{
        redaction_enabled: true,
        redact_headers: ["x-partner-token" | tenant.redact_headers || []]
      })

    on_exit(fn ->
      SystemTestHelper.update_tenant_redaction_settings(SystemTestHelper.get_system_test_tenant(), %{
        redaction_enabled: original.redaction_enabled || false,
        redact_headers: original.redact_headers || []
      })
    end)

    response = PipelineMatrix.send!(ctx, path: "/sf-surfaces/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"

    exchange = H.recorded!(ctx, response.test_id)
    recorded = SecretVars.header(exchange.request_headers, "x-partner-token")
    refute recorded in [nil, "Bearer #{SecretVars.ref(@key)}"], "not redacted: #{inspect(recorded)}"
    refute String.contains?(recorded, @secret_value)
    SecretVars.refute_leak(Map.take(exchange, [:request_headers, :url]), @key, @secret_value, "the recording")
  end

  test "5. the proxy's log lines hold no secret value", ctx do
    # The proxy node names its working directory; the logs are under it.
    logs = Enum.map(~w(error.log debug.log), &Path.join(ProxyProbe.log_dir(), &1))
    offsets = Map.new(logs, &{&1, size(&1)})

    # A failing exchange (undefined secret) and a working one (the secret sent).
    PipelineMatrix.send!(ctx, path: "/sf-undefined/echo")
    ok = PipelineMatrix.send!(ctx, path: "/sf-surfaces/echo")
    assert ok.status == 200
    _ = H.recorded!(ctx, ok.test_id)
    Process.sleep(500)

    for log <- logs do
      written = read_from(log, Map.fetch!(offsets, log))
      SecretVars.refute_leak(written, @key, @secret_value, "#{Path.basename(log)} (#{ctx.label})")
    end
  end

  defp size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  defp read_from(path, offset) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        {:ok, _} = :file.position(file, offset)
        data = IO.binread(file, :eof)
        File.close(file)
        if is_binary(data), do: data, else: ""

      {:error, reason} ->
        flunk("cannot read #{path}: #{inspect(reason)}")
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
