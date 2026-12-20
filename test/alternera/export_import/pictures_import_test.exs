defmodule Alternera.ExportImport.PicturesImportTest do
  @moduledoc """
  A system's and a person's picture travel with them in an archive: the
  kind, letters, icon and colour as fields, an uploaded image as a data
  URI that the import stores again.
  """
  use Alternera.DataCase, async: true

  import Alternera.PictureFixtures

  alias Alternera.ExportImport.{Archive, Importer, TenantResources}
  alias Alternera.Landscape.{People, Pictures, Systems}
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)
    admin = admin(source)

    {:ok, erp} = Systems.create(source.id, admin, %{key: "erp", name: "ERP"})
    {:ok, crm} = Systems.create(source.id, admin, %{key: "crm", name: "CRM"})
    {:ok, _plain} = Systems.create(source.id, admin, %{key: "wms", name: "Warehouse"})
    {:ok, sam} = People.create(source.id, admin, %{name: "Sam Cole"})

    {:ok, _} =
      Pictures.set(erp, admin, %{"kind" => "icon", "icon" => "database", "colour" => "teal"})

    {:ok, _} =
      Pictures.set(crm, admin, %{"kind" => "initials", "letters" => "CR", "colour" => "rose"})

    {:ok, _} = Pictures.set(sam, admin, %{"kind" => "image", "image" => png(64, 64)})

    %{source: source, target: target, admin: admin, target_admin: admin(target)}
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    user
  end

  defp export!(tenant) do
    {:ok, resources} = TenantResources.export(tenant.id)
    {:ok, zip} = Archive.create_archive([], [], tenant, tenant_resources: resources)
    zip
  end

  test "the export states every picture, the plain one as initials", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)
    systems = Map.new(docs.systems, &{&1["key"], &1})

    assert systems["erp"]["picture"] == %{
             "kind" => "icon",
             "icon" => "database",
             "colour" => "teal"
           }

    assert systems["crm"]["picture"] == %{
             "kind" => "initials",
             "letters" => "CR",
             "colour" => "rose"
           }

    assert systems["wms"]["picture"] == %{"kind" => "initials"}

    assert [%{"name" => "Sam Cole", "picture" => %{"kind" => "image", "image" => uri}}] =
             docs.people

    assert "data:image/png;base64," <> _ = uri
  end

  test "an import brings the pictures and the photo back", ctx do
    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.systems.created == 3, inspect(results.systems)
    assert results.people.created == 1, inspect(results.people)

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert {erp.picture_kind, erp.picture_icon, erp.picture_colour} == {:icon, :database, :teal}

    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert {crm.picture_kind, crm.picture_letters} == {:initials, "CR"}

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert sam.picture_kind == :image
    assert {:ok, image} = Pictures.image(:people, sam.id)
    assert image.data == png(64, 64)
    assert image.tenant_id == ctx.target.id
  end

  test "a picture stated as nothing resets it; one left out is kept", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, docs} = TenantResources.export(ctx.source.id)

    docs =
      Map.update!(docs, :systems, fn systems ->
        Enum.map(systems, fn
          %{"key" => "erp"} = doc -> Map.put(doc, "picture", nil)
          %{"key" => "crm"} = doc -> Map.delete(doc, "picture")
          doc -> doc
        end)
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_or_update)

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert {erp.picture_kind, erp.picture_icon} == {:initials, nil}

    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert crm.picture_letters == "CR"
  end

  test "a picture taken back to initials is taken back on an update", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, erp} = Systems.get(ctx.source.id, ctx.admin, "erp")
    {:ok, sam} = People.get(ctx.source.id, ctx.admin, "Sam Cole")
    {:ok, _} = Pictures.set(erp, ctx.admin, %{"kind" => "initials"})
    {:ok, _} = Pictures.set(sam, ctx.admin, %{"kind" => "initials"})

    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_or_update)

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert {erp.picture_kind, erp.picture_icon, erp.picture_colour} == {:initials, nil, nil}

    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert {sam.picture_kind, sam.picture_digest} == {:initials, nil}
    assert Pictures.image(:people, sam.id) == :none
  end

  test "letters in a file are stored as the dialog stores them", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)

    docs =
      Map.update!(docs, :systems, fn systems ->
        Enum.map(systems, fn
          %{"key" => "crm"} = doc -> put_in(doc, ["picture", "letters"], " cr ")
          doc -> doc
        end)
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only)

    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert crm.picture_letters == "CR"
  end

  test "an image's type is read from its bytes, not from the data URI", ctx do
    svg =
      ~s|<svg viewBox="0 0 10 10"><script>alert(1)</script><rect width="10" height="10"/></svg>|

    {:ok, docs} = TenantResources.export(ctx.source.id)

    docs =
      Map.update!(docs, :systems, fn systems ->
        Enum.map(systems, fn
          %{"key" => "crm"} = doc ->
            put_in(doc, ["picture"], %{
              "kind" => "image",
              "image" => "data:image/png;base64," <> Base.encode64(svg)
            })

          doc ->
            doc
        end)
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only)

    {:ok, crm} = Systems.get(ctx.target.id, ctx.target_admin, "crm")
    assert {:ok, image} = Pictures.image(:systems, crm.id)
    assert image.content_type == "image/svg+xml"
    assert image.data =~ "<rect"
    refute image.data =~ "script"
  end

  test "people may not import an SVG declared as a photo", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)
    svg = ~s(<svg viewBox="0 0 10 10"><rect width="10" height="10"/></svg>)

    docs =
      Map.update!(docs, :people, fn [sam] ->
        [put_in(sam, ["picture", "image"], "data:image/png;base64," <> Base.encode64(svg))]
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.people.failed == 1
  end

  test "an image that is not a data URI is refused", ctx do
    {:ok, docs} = TenantResources.export(ctx.source.id)

    docs =
      Map.update!(docs, :people, fn [sam] ->
        [put_in(sam, ["picture", "image"], "https://example.com/me.png")]
      end)

    {:ok, zip} = Archive.create_archive([], [], ctx.source, tenant_resources: docs)
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.people.failed == 1
  end
end
