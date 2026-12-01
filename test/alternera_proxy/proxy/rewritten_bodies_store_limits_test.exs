defmodule AlterneraProxy.Proxy.RewrittenBodiesStoreLimitsTest do
  @moduledoc """
  `RewrittenBodies.store/4` and the size limits: the redaction ceiling
  (`Defaults.max_decompressed_body_bytes/0`), past which a held file is
  never read whole, so under body redaction it is redacted in its file,
  and not kept at all when that fails, rather than kept unredacted; and
  the recording size limit
  (`body_max_size_bytes`), past which no body is kept.
  """

  # async: false — lowers both limits through the global :proxy_defaults app env.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.RewrittenBodies
  alias AlterneraProxy.SettingsCache

  @url "http://api.example.com/orders"
  @ceiling 100_000
  @limit 1_000_000

  setup do
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    Application.put_env(
      :alternera_proxy,
      :proxy_defaults,
      defaults
      |> Keyword.put(:max_decompressed_body_bytes, @ceiling)
      |> Keyword.put(:body_max_size_bytes, @limit)
    )

    on_exit(fn -> Application.put_env(:alternera_proxy, :proxy_defaults, defaults) end)

    tenant =
      update_tenant(AlterneraProxy.TestHelpers.create_tenant(), :update_recording, %{
        save_large_payload_to_file_domains: ["api.example.com"]
      })

    {:ok, tenant: tenant}
  end

  defp update_tenant(tenant, action, params) do
    tenant |> Ash.Changeset.for_update(action, params) |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(Tenant, tenant.id, authorize?: false)
    )

    tenant
  end

  defp record_id, do: "rec-#{System.unique_integer([:positive])}"

  defp held_file(tenant, bytes) do
    path = BodyStorage.generate_file_path("#{record_id()}-held-request", tenant.id, @url, "")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    {:file, path, byte_size(bytes)}
  end

  defp store(tenant, body) do
    RewrittenBodies.store(
      %{request: %{body: body, content_type: "text/plain"}},
      record_id(),
      tenant.id,
      @url
    )
  end

  test "under body redaction, a held file over the ceiling is redacted in its file",
       %{tenant: tenant} do
    tenant =
      update_tenant(tenant, :update_masking, %{
        redaction_enabled: true,
        redact_body_patterns: ["secret=\\w+"]
      })

    tail = :binary.copy("z", @ceiling)
    {:file, source, _size} = body = held_file(tenant, "secret=abc " <> tail <> " secret=def")

    stored = store(tenant, body)

    assert %{"request" => %{"storage_type" => "file", "file_path" => target, "size" => size}} =
             stored

    on_exit(fn -> File.rm(target) end)
    refute File.exists?(source)
    refute Map.has_key?(stored["request"], "truncated")

    exchange = %{tenant_id: tenant.id, rewritten_bodies: stored}
    assert {:ok, redacted, "text/plain"} = RewrittenBodies.read(exchange, :request)
    refute redacted =~ "secret=abc"
    refute redacted =~ "secret=def"
    assert redacted =~ tail
    assert size == byte_size(redacted)
    assert RewrittenBodies.truncation_text(exchange, :request) == nil
  end

  test "a held file over the ceiling the redactor gives up is not kept", %{tenant: tenant} do
    # A match that runs on past StagedFile's 8 MiB carry is given up. The
    # body is over @limit, so the recording limit is raised for it.
    Application.put_env(
      :alternera_proxy,
      :proxy_defaults,
      Keyword.put(Application.get_env(:alternera_proxy, :proxy_defaults), :body_max_size_bytes, 0)
    )

    tenant =
      update_tenant(tenant, :update_masking, %{
        redaction_enabled: true,
        redact_body_patterns: ["x[a-z]*"]
      })

    {:file, source, size} = body = held_file(tenant, "x" <> :binary.copy("q", 9 * 1_048_576))

    Logger.put_module_level(RewrittenBodies, :error)
    on_exit(fn -> Logger.delete_module_level(RewrittenBodies) end)

    log =
      capture_log(fn ->
        assert %{"request" => %{"storage_type" => "capture_failed", "size" => ^size} = entry} =
                 store(tenant, body)

        refute Map.has_key?(entry, "file_path")
      end)

    assert log =~ "Failed to redact a rewritten body"
    refute File.exists?(source)
  end

  # Stored before 2026-12-01: the redacted start of a held file over the
  # ceiling, still read as cut.
  test "an entry kept as a start too large to redact still reads that way", %{tenant: tenant} do
    entry = %{
      "storage_type" => "inline_text",
      "truncated" => true,
      "reason" => "too_large_to_redact",
      "size" => @ceiling + 1,
      "text" => "start"
    }

    exchange = %{tenant_id: tenant.id, rewritten_bodies: %{"request" => entry}}
    assert RewrittenBodies.read(exchange, :request) == {:error, :truncated}

    assert RewrittenBodies.truncation_text(exchange, :request) ==
             "it is too large for body redaction"
  end

  test "redaction without body patterns still renames a held file over the ceiling",
       %{tenant: tenant} do
    tenant =
      update_tenant(tenant, :update_masking, %{redaction_enabled: true, redact_body_patterns: []})

    body = held_file(tenant, :binary.copy("z", @ceiling + 1))

    assert %{"request" => %{"storage_type" => "file", "file_path" => target}} =
             store(tenant, body)

    on_exit(fn -> File.rm(target) end)
  end

  test "without body redaction, a held file over the ceiling is renamed", %{tenant: tenant} do
    body = held_file(tenant, :binary.copy("z", @ceiling + 1))

    assert %{"request" => %{"storage_type" => "file", "file_path" => target}} =
             store(tenant, body)

    on_exit(fn -> File.rm(target) end)
  end

  test "a body over the recording size limit keeps its start", %{tenant: tenant} do
    {:file, source, _} = body = held_file(tenant, :binary.copy("y", @limit + 1))

    Logger.put_module_level(RewrittenBodies, :warning)
    on_exit(fn -> Logger.delete_module_level(RewrittenBodies) end)

    log =
      capture_log(fn ->
        stored = store(tenant, body)

        assert %{
                 "request" => %{
                   "storage_type" => "inline_text",
                   "truncated" => true,
                   "reason" => "over_size_limit",
                   "size" => size,
                   "text" => text
                 }
               } = stored

        assert size == @limit + 1
        assert text == :binary.copy("y", AlterneraProxy.BodyStorage.inline_threshold())

        exchange = %{tenant_id: tenant.id, rewritten_bodies: stored}
        assert RewrittenBodies.read(exchange, :request) == {:error, :truncated}

        assert RewrittenBodies.truncation_text(exchange, :request) ==
                 "it is over the recording size limit"
      end)

    assert log =~ "recording limit"
    refute File.exists?(source)
  end

  # A streamed body's as-sent spool is cut at the recording limit as it is
  # written (`BodySpool.to_recorded_body/1`): the entry's body is only the
  # start, and its `size` is the whole body's.
  test "an entry whose size is over its body's keeps the start with the whole size",
       %{tenant: tenant} do
    {:file, source, _} = body = held_file(tenant, :binary.copy("z", 200_000))

    Logger.put_module_level(RewrittenBodies, :warning)
    on_exit(fn -> Logger.delete_module_level(RewrittenBodies) end)

    capture_log(fn ->
      stored =
        RewrittenBodies.store(
          %{response: %{body: body, content_type: "text/plain", size: @limit + 5}},
          record_id(),
          tenant.id,
          @url
        )

      assert %{
               "response" => %{
                 "storage_type" => "inline_text",
                 "truncated" => true,
                 "reason" => "over_size_limit",
                 "size" => size,
                 "text" => text
               }
             } = stored

      assert size == @limit + 5
      assert text == :binary.copy("z", AlterneraProxy.BodyStorage.inline_threshold())
    end)

    refute File.exists?(source)
  end

  # Stored before 2026-10-15: not kept, and still read that way.
  test "an entry stored as not kept still reads as not kept", %{tenant: tenant} do
    for reason <- ["over_size_limit", "too_large_to_redact"] do
      entry = %{"storage_type" => "not_kept", "reason" => reason, "size" => 1}
      exchange = %{tenant_id: tenant.id, rewritten_bodies: %{"request" => entry}}
      assert RewrittenBodies.read(exchange, :request) == {:error, String.to_existing_atom(reason)}
      assert RewrittenBodies.truncation_text(exchange, :request) == nil
    end
  end
end
