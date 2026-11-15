defmodule AlterneraProxy.Accounts.TenantSlugTest do
  @moduledoc """
  A tenant's slug (`Accounts.TenantSlug`): derived from the name when none
  is given, made unique with a suffix, kept when given, checked for format
  and uniqueness, changeable through the basic settings, and left out of
  the settings export.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.{Tenant, TenantSlug}
  alias AlterneraProxy.ExportImport.Exporter

  doctest TenantSlug

  defp create_tenant(attrs) do
    Tenant
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(authorize?: false)
  end

  defp unique, do: System.unique_integer([:positive])

  describe "derive/1 and available/2" do
    test "runs of other characters become one dash, ends trimmed" do
      assert TenantSlug.derive("  Acme -- Corp!  ") == "acme-corp"
      assert TenantSlug.derive("ÅÄÖ åäö") == "aao-aao"
      assert TenantSlug.derive("中文") == "tenant"
    end

    test "a long name is cut to 63 characters with no trailing dash" do
      slug = TenantSlug.derive(String.duplicate("a", 62) <> " b")
      assert slug == String.duplicate("a", 62)
      assert TenantSlug.valid?(TenantSlug.derive(String.duplicate("x", 200)))
    end

    test "available/2 adds -2, -3, … and keeps the suffix within 63 characters" do
      assert TenantSlug.available("acme", &(&1 in [])) == "acme"
      assert TenantSlug.available("acme", &(&1 in ["acme", "acme-2"])) == "acme-3"

      long = String.duplicate("a", 63)
      next = TenantSlug.available(long, &(&1 == long))
      assert next == String.duplicate("a", 61) <> "-2"
      assert TenantSlug.valid?(next)
    end
  end

  describe "on create" do
    test "a tenant given no slug gets one from its name" do
      n = unique()
      {:ok, tenant} = create_tenant(%{name: "Slug Derived #{n}"})
      assert tenant.slug == "slug-derived-#{n}"
    end

    test "a taken slug gets a suffix" do
      n = unique()
      {:ok, first} = create_tenant(%{name: "Slug Clash #{n}"})
      {:ok, second} = create_tenant(%{name: "slug clash #{n}!"})

      assert first.slug == "slug-clash-#{n}"
      assert second.slug == "slug-clash-#{n}-2"
    end

    test "a slug given is kept" do
      slug = "given-#{unique()}"
      {:ok, tenant} = create_tenant(%{name: "Slug Given #{unique()}", slug: slug})
      assert tenant.slug == slug
    end

    test "a malformed slug is refused" do
      for bad <- ["Upper", "-lead", "has space", "under_score", String.duplicate("a", 64)] do
        assert {:error, error} = create_tenant(%{name: "Slug Bad #{unique()}", slug: bad})
        assert Exception.message(error) =~ "slug", inspect(error)
      end
    end

    test "a slug another tenant has is refused" do
      slug = "dup-#{unique()}"
      {:ok, _} = create_tenant(%{name: "Slug Dup A #{unique()}", slug: slug})

      assert {:error, error} = create_tenant(%{name: "Slug Dup B #{unique()}", slug: slug})
      assert Exception.message(error) =~ "slug", inspect(error)
    end
  end

  describe "on update" do
    test "the basic settings change the slug and keep it unique" do
      {:ok, tenant} = create_tenant(%{name: "Slug Update #{unique()}"})
      {:ok, other} = create_tenant(%{name: "Slug Other #{unique()}"})
      new = "renamed-#{unique()}"

      assert {:ok, %{slug: ^new}} =
               tenant
               |> Ash.Changeset.for_update(:update_basic, %{slug: new})
               |> Ash.update(authorize?: false)

      assert {:error, _} =
               other
               |> Ash.Changeset.for_update(:update_basic, %{slug: new})
               |> Ash.update(authorize?: false)
    end

    test "a rename keeps the slug" do
      {:ok, tenant} = create_tenant(%{name: "Slug Rename #{unique()}"})

      {:ok, renamed} =
        tenant
        |> Ash.Changeset.for_update(:update_basic, %{name: "Slug Renamed #{unique()}"})
        |> Ash.update(authorize?: false)

      assert renamed.slug == tenant.slug
    end
  end

  describe "who may change it" do
    setup do
      AlterneraProxy.Licensing.put_test_override(:pro, true)
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
      {:ok, tenant} = create_tenant(%{name: "Slug Policy #{unique()}"})
      admin = AlterneraProxy.TestHelpers.create_user()
      AlterneraProxy.TestHelpers.create_membership(admin, tenant)
      %{tenant: tenant, admin: admin}
    end

    for action <- [:update, :update_basic] do
      test "a tenant admin may not, through #{action}", %{tenant: tenant, admin: admin} do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Ash.update(tenant, %{slug: "taken-over-#{unique()}"},
                   action: unquote(action),
                   actor: admin
                 )
      end

      test "a tenant admin may rename while the slug stays, through #{action}",
           %{tenant: tenant, admin: admin} do
        name = "Slug Policy Renamed #{unique()}"

        assert {:ok, %{name: ^name, slug: slug}} =
                 Ash.update(tenant, %{name: name, slug: tenant.slug},
                   action: unquote(action),
                   actor: admin
                 )

        assert slug == tenant.slug
      end
    end

    test "a licensed super admin may", %{tenant: tenant} do
      super_admin = AlterneraProxy.TestHelpers.create_user(%{is_super_admin: true})
      new = "by-super-#{unique()}"

      assert {:ok, %{slug: ^new}} =
               Ash.update(tenant, %{slug: new}, action: :update_basic, actor: super_admin)
    end
  end

  test "available/2 gives up after 1000 candidates" do
    assert_raise ArgumentError, ~r/no free tenant slug/, fn ->
      TenantSlug.available("full", fn _ -> true end)
    end
  end

  test "the settings export leaves the slug out" do
    {:ok, tenant} = create_tenant(%{name: "Slug Export #{unique()}"})
    exported = Exporter.export_settings(tenant)

    refute inspect(exported) =~ tenant.slug
  end
end
