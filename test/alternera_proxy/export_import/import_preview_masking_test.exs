defmodule AlterneraProxy.ExportImport.ImportPreviewMaskingTest do
  @moduledoc """
  The import preview diffs the file against the tests the tenant already
  has, and shows the existing value of every field that would change. Those
  existing values are masked for a caller who may not see the tenant's data
  unmasked (`AlterneraProxy.MaskingAccess`), like every other read of a test
  (finding INT-4 of `docs/PROXY_SECURITY_REVIEW.md`).
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestMasking

  @mask DataMasker.mask_value()
  @bearer "Bearer stored-abc123"
  @card "4111-stored"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    viewer = MaskingFixtures.member(tenant, "log_viewer")

    stored =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Payment mock",
          type: :mock,
          status_code: 200,
          response_headers: %{"Authorization" => @bearer, "X-Plain" => "plain"},
          response_text_body: ~s({"card": "#{@card}", "note": "lunch"}),
          response_content_type: "application/json"
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)

    %{tenant: tenant, admin: admin, viewer: viewer, stored: stored}
  end

  # The stored test as a file would carry it, with other values in the two
  # masked places and one unmasked one.
  defp changed_document(stored) do
    stored
    |> Exporter.export_test()
    |> update_in(["response"], fn response ->
      Map.merge(response, %{
        "headers" => %{"Authorization" => "Bearer from-file", "X-Plain" => "changed"},
        "body" => ~s({"card": "from-file", "note": "dinner"})
      })
    end)
    |> Exporter.to_yaml()
  end

  defp preview!(document, tenant, opts) do
    assert {:ok, preview} =
             Importer.validate(document, tenant.id, [mode: :update_existing] ++ opts)

    preview
  end

  defp shown(preview), do: inspect(preview, limit: :infinity, printable_limit: :infinity)

  test "a viewer's preview shows the existing values masked", ctx do
    preview = preview!(changed_document(ctx.stored), ctx.tenant, actor: ctx.viewer)

    assert [%{action: :update, diff: diff}] = preview.changes
    assert diff["headers"].from["Authorization"] == @mask
    assert diff["headers"].from["X-Plain"] == "plain"
    assert diff["body"].from =~ "lunch"

    refute shown(preview) =~ "stored-abc123"
    refute shown(preview) =~ @card
  end

  test "so does a preview with no actor", ctx do
    preview = preview!(changed_document(ctx.stored), ctx.tenant, [])

    refute shown(preview) =~ "stored-abc123"
    refute shown(preview) =~ @card
  end

  test "an Administrator's preview shows them as stored", ctx do
    preview = preview!(changed_document(ctx.stored), ctx.tenant, actor: ctx.admin)

    assert [%{action: :update, diff: diff}] = preview.changes
    assert diff["headers"].from["Authorization"] == @bearer
    assert diff["body"].from =~ @card
  end

  test "a file the viewer exported masked previews as no change", ctx do
    document =
      ctx.stored
      |> TestMasking.mask(ctx.tenant.id)
      |> Exporter.export_test(scope: ctx.tenant.id)
      |> Exporter.to_yaml()

    preview = preview!(document, ctx.tenant, actor: ctx.viewer)

    assert preview.changes == []
    assert preview.summary.tests == %{create: 0, update: 0, skip: 1}
  end
end
