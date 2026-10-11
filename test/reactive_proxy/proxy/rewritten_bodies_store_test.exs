defmodule ReactiveProxy.Proxy.RewrittenBodiesStoreTest do
  @moduledoc """
  `RewrittenBodies.store/4`: the bodies a pipeline rewrote, kept next to an
  exchange's own. A body held in a file (`Pipelines.Body`, spooled while the
  steps ran) is renamed into place rather than copied, unless the tenant
  redacts bodies: then it is read, redacted and written like any other.
  """
  use ReactiveProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.RewrittenBodies
  alias ReactiveProxy.SettingsCache

  @url "http://api.example.com/orders"

  setup do
    {:ok, tenant: ReactiveProxy.TestHelpers.create_tenant()}
  end

  defp record_id, do: "rec-#{System.unique_integer([:positive])}"

  defp held_file(tenant, bytes) do
    path = BodyStorage.generate_file_path("#{record_id()}-held-response", tenant.id, @url, "")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    {:file, path, byte_size(bytes)}
  end

  defp redacting(tenant) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update_masking, %{
        redaction_enabled: true,
        redact_body_patterns: ["secret=\\w+"]
      })
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )

    tenant
  end

  test "an inline body is kept inline", %{tenant: tenant} do
    stored =
      RewrittenBodies.store(
        %{response: %{body: "after", content_type: "text/plain"}},
        record_id(),
        tenant.id,
        @url
      )

    assert stored == %{
             "response" => %{
               "storage_type" => "inline_text",
               "text" => "after",
               "size" => 5,
               "content_type" => "text/plain"
             }
           }
  end

  test "an inline handle is kept inline", %{tenant: tenant} do
    stored =
      RewrittenBodies.store(
        %{request: %{body: {:inline, "after"}, content_type: nil}},
        record_id(),
        tenant.id,
        @url
      )

    assert %{"request" => %{"storage_type" => "inline_text", "text" => "after"}} = stored
  end

  test "a held file is renamed into place, not copied", %{tenant: tenant} do
    bytes = :binary.copy("y", 100_000)
    {:file, source, _} = body = held_file(tenant, bytes)
    %{inode: inode} = File.stat!(source)

    stored =
      RewrittenBodies.store(
        %{response: %{body: body, content_type: "application/json"}},
        record_id(),
        tenant.id,
        @url
      )

    assert %{"response" => %{"storage_type" => "file", "file_path" => target, "size" => 100_000}} =
             stored

    on_exit(fn -> File.rm(target) end)
    refute File.exists?(source)
    assert File.stat!(target).inode == inode
    assert String.contains?(target, "-rewritten-response")

    exchange = %{tenant_id: tenant.id, rewritten_bodies: stored}
    assert RewrittenBodies.read(exchange, :response) == {:ok, bytes, "application/json"}
  end

  test "a held file under body redaction is read, redacted and written", %{tenant: tenant} do
    tenant = redacting(tenant)

    {:file, source, _} =
      body = held_file(tenant, "token secret=abc " <> :binary.copy("z", 100_000))

    stored =
      RewrittenBodies.store(
        %{request: %{body: body, content_type: "text/plain"}},
        record_id(),
        tenant.id,
        @url
      )

    assert %{"request" => %{"storage_type" => "file", "file_path" => target}} = stored
    on_exit(fn -> File.rm(target) end)
    refute File.exists?(source)
    content = File.read!(target)
    refute content =~ "secret=abc"
    assert content =~ "[REDACTED]"
  end

  test "a held file that cannot be renamed is recorded as capture_failed", %{tenant: tenant} do
    gone = {:file, "/nonexistent/#{record_id()}-held-response", 10}

    # config/test.exs silences the logger; the error line is the contract.
    Logger.put_module_level(RewrittenBodies, :error)
    on_exit(fn -> Logger.delete_module_level(RewrittenBodies) end)

    log =
      capture_log(fn ->
        assert %{"response" => %{"storage_type" => "capture_failed", "size" => 10}} =
                 RewrittenBodies.store(
                   %{response: %{body: gone, content_type: nil}},
                   record_id(),
                   tenant.id,
                   @url
                 )
      end)

    assert log =~ "rewritten body"
  end
end
