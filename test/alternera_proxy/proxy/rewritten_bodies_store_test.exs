defmodule AlterneraProxy.Proxy.RewrittenBodiesStoreTest do
  @moduledoc """
  `RewrittenBodies.store/4`: the bodies a pipeline rewrote, kept next to an
  exchange's own and under the same rules. A large body for a host on the
  tenant's file-storage list is a file; for any other host only its start
  is kept. A body held in a file (`Pipelines.Body`, spooled while the steps
  ran) is renamed into place rather than copied, unless the tenant redacts
  bodies: then it is read, redacted and written like any other.

  The 32 MiB redaction ceiling and the recording size limit are in
  `RewrittenBodiesStoreLimitsTest` (it changes application env).
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.RewrittenBodies
  alias AlterneraProxy.SettingsCache

  @url "http://api.example.com/orders"

  setup do
    {:ok, tenant: AlterneraProxy.TestHelpers.create_tenant()}
  end

  defp record_id, do: "rec-#{System.unique_integer([:positive])}"

  defp held_file(tenant, bytes) do
    path = BodyStorage.generate_file_path("#{record_id()}-held-response", tenant.id, @url, "")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    {:file, path, byte_size(bytes)}
  end

  defp redacting(tenant) do
    update_tenant(tenant, :update_masking, %{
      redaction_enabled: true,
      redact_body_patterns: ["secret=\\w+"]
    })
  end

  defp storing_to_file(tenant) do
    update_tenant(tenant, :update_recording, %{
      save_large_payload_to_file_domains: ["api.example.com"]
    })
  end

  defp update_tenant(tenant, action, params) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(action, params)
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
    tenant = storing_to_file(tenant)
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
    tenant = tenant |> storing_to_file() |> redacting()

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

  # A Configuration step's Large bodies decides ahead of the tenant's list,
  # for the rewritten copy as for the originals.
  describe "a matched Configuration step's large_body_recording" do
    test "file keeps a large copy whole for a host off the list", %{tenant: tenant} do
      body = :binary.copy("x", BodyStorage.inline_threshold() + 10_000)

      stored =
        RewrittenBodies.store(
          %{response: %{body: body, content_type: "text/plain"}},
          record_id(),
          tenant.id,
          @url,
          large_body_recording: :spill_to_file
        )

      assert %{"response" => %{"storage_type" => "file", "file_path" => path}} = stored
      on_exit(fn -> File.rm(path) end)
      assert File.read!(path) == body
    end

    test "truncate keeps only the start for a host on the list", %{tenant: tenant} do
      storing_to_file(tenant)
      body = :binary.copy("x", BodyStorage.inline_threshold() + 10_000)

      stored =
        RewrittenBodies.store(
          %{response: %{body: body, content_type: "text/plain"}},
          record_id(),
          tenant.id,
          @url,
          large_body_recording: :truncate
        )

      assert %{"response" => %{"storage_type" => "inline_text", "truncated" => true}} = stored
    end
  end

  describe "a body over the inline threshold for a host off the file-storage list" do
    test "keeps the start of a text body, marked truncated, with the whole size",
         %{tenant: tenant} do
      threshold = BodyStorage.inline_threshold()
      # A two-byte character straddles the threshold: the cut keeps it out.
      bytes = :binary.copy("a", threshold - 1) <> "é" <> :binary.copy("b", 10_000)

      stored =
        RewrittenBodies.store(
          %{response: %{body: bytes, content_type: "text/plain"}},
          record_id(),
          tenant.id,
          @url
        )

      assert %{
               "response" => %{
                 "storage_type" => "inline_text",
                 "truncated" => true,
                 "size" => size,
                 "text" => text
               }
             } = stored

      assert size == byte_size(bytes)
      assert text == :binary.copy("a", threshold - 1)

      exchange = %{tenant_id: tenant.id, rewritten_bodies: stored}
      assert RewrittenBodies.read(exchange, :response) == {:error, :truncated}

      assert RewrittenBodies.read_shown(exchange, :response) ==
               {:ok, text, "text/plain", true}
    end

    test "reads only the start of a held file, and releases it", %{tenant: tenant} do
      threshold = BodyStorage.inline_threshold()
      {:file, source, _} = body = held_file(tenant, :binary.copy("y", threshold * 3))

      assert %{"request" => %{"storage_type" => "inline_text", "text" => text, "size" => size}} =
               RewrittenBodies.store(
                 %{request: %{body: body, content_type: "application/json"}},
                 record_id(),
                 tenant.id,
                 @url
               )

      assert byte_size(text) == threshold
      assert size == threshold * 3
      refute File.exists?(source)
    end

    test "keeps the start of a binary body base64-encoded", %{tenant: tenant} do
      threshold = BodyStorage.inline_threshold()
      bytes = :crypto.strong_rand_bytes(threshold + 1_000)

      stored =
        RewrittenBodies.store(
          %{response: %{body: bytes, content_type: "application/octet-stream"}},
          record_id(),
          tenant.id,
          @url
        )

      assert %{"response" => %{"storage_type" => "inline_binary", "truncated" => true}} = stored
      exchange = %{tenant_id: tenant.id, rewritten_bodies: stored}

      assert RewrittenBodies.read_shown(exchange, :response) ==
               {:ok, binary_part(bytes, 0, threshold), "application/octet-stream", true}
    end

    test "redacts a match the cut would split", %{tenant: tenant} do
      tenant = redacting(tenant)
      threshold = BodyStorage.inline_threshold()
      bytes = :binary.copy("a", threshold - 5) <> " secret=abcdefgh " <> :binary.copy("b", 10)

      assert %{"request" => %{"text" => text, "truncated" => true}} =
               RewrittenBodies.store(
                 %{request: %{body: bytes, content_type: "text/plain"}},
                 record_id(),
                 tenant.id,
                 @url
               )

      refute text =~ "secret=abc"
    end
  end

  test "a body over the tenant's own recording size limit keeps only its start", %{tenant: tenant} do
    tenant = update_tenant(tenant, :update_storage_settings, %{body_max_size_bytes: 1_000})
    {:file, source, _} = body = held_file(tenant, :binary.copy("y", 2_000))

    assert %{"response" => %{"truncated" => true, "reason" => "over_size_limit", "size" => 2_000}} =
             RewrittenBodies.store(
               %{response: %{body: body, content_type: nil}},
               record_id(),
               tenant.id,
               @url
             )

    refute File.exists?(source)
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
