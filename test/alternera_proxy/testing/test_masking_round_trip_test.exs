defmodule AlterneraProxy.Testing.TestMaskingRoundTripTest do
  @moduledoc """
  A caller who reads a Test masked (`AlterneraProxy.MaskingAccess`) can save
  it back without overwriting a hidden value with the mask token itself: the
  token round-trips to the stored value on write, or the write is refused —
  see `AlterneraProxy.Testing.TestMasking.restore/3`. A caller who reads
  unmasked can write any literal.

  The masked-but-write-permitted actor here is a `test_admin` member: unlike
  a `tenant_admin`, a `test_admin` may update/destroy tests
  (`AlterneraProxy.Testing.Test`'s own policy) but is NOT unmasked
  (`AlterneraProxy.MaskingAccess` only exempts `tenant_admin`), which is
  exactly the web test editor's situation for that role.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Testing.Test

  @secret "sup3r-s3cret-value"
  @bearer "Bearer abc123"
  @mask DataMasker.mask_value()

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_body_patterns: ["client_secret=[^&\\s]*"]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    editor = create_user(%{})
    create_membership(editor, tenant, "test_admin")

    test_record =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "round trip",
        type: :mock,
        status_code: 200,
        response_headers: %{"authorization" => @bearer, "content-type" => "text/plain"},
        response_text_body: "client_secret=#{@secret}",
        conditions: %{
          "0" => %{
            "type" => "header",
            "field" => "authorization",
            "operator" => "equals",
            "value" => @bearer
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, admin: admin, editor: editor, test_record: test_record}
  end

  describe "a masked caller (test_admin)" do
    test "an unchanged masked header keeps the stored value", ctx do
      assert {:ok, updated} =
               ctx.test_record
               |> Ash.Changeset.for_update(
                 :update,
                 %{response_headers: %{"authorization" => @mask, "content-type" => "text/plain"}},
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)

      assert updated.response_headers["authorization"] == @bearer
      assert updated.response_headers["content-type"] == "text/plain"
    end

    test "the masked form of the stored body keeps the stored body", ctx do
      masked_body = DataMasker.mask_body(ctx.test_record.response_text_body, ctx.tenant.id)

      assert {:ok, updated} =
               ctx.test_record
               |> Ash.Changeset.for_update(:update, %{response_text_body: masked_body},
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)

      assert updated.response_text_body == ctx.test_record.response_text_body
    end

    test "a masked body that was edited is refused", ctx do
      masked_body = DataMasker.mask_body(ctx.test_record.response_text_body, ctx.tenant.id)
      edited = masked_body <> " extra"

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               ctx.test_record
               |> Ash.Changeset.for_update(:update, %{response_text_body: edited},
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)

      assert Enum.any?(errors, &(&1.field == :response_text_body))
    end

    test "a mask token on create is refused: nothing stored to restore", ctx do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Test
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   tenant_id: ctx.tenant.id,
                   name: "new",
                   type: :mock,
                   status_code: 200,
                   response_headers: %{"authorization" => @mask}
                 },
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.create(actor: ctx.editor, tenant: ctx.tenant.id)

      assert Enum.any?(errors, &(&1.field == :response_headers))
    end

    test "a masked header condition value round-trips to the stored condition", ctx do
      assert {:ok, updated} =
               ctx.test_record
               |> Ash.Changeset.for_update(
                 :update,
                 %{
                   conditions: %{
                     "0" => %{
                       "type" => "header",
                       "field" => "authorization",
                       "operator" => "equals",
                       "value" => @mask
                     }
                   }
                 },
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)

      assert get_in(updated.conditions, ["0", "value"]) == @bearer
    end

    test "a masked header condition value with nothing stored is refused", ctx do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               ctx.test_record
               |> Ash.Changeset.for_update(
                 :update,
                 %{
                   conditions: %{
                     "0" => %{
                       "type" => "header",
                       "field" => "x-new-header",
                       "operator" => "equals",
                       "value" => @mask
                     }
                   }
                 },
                 actor: ctx.editor,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)

      assert Enum.any?(errors, &(&1.field == :conditions))
    end
  end

  describe "a permitted (unmasked) caller — tenant_admin" do
    test "the literal mask token round-trip is unaffected: it is saved as-is", ctx do
      assert {:ok, updated} =
               ctx.test_record
               |> Ash.Changeset.for_update(
                 :update,
                 %{response_headers: %{"authorization" => @mask, "content-type" => "text/plain"}},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)

      assert updated.response_headers["authorization"] == @mask
    end

    test "an edited body containing the mask token is saved as-is", ctx do
      masked_body = DataMasker.mask_body(ctx.test_record.response_text_body, ctx.tenant.id)
      edited = masked_body <> " extra"

      assert {:ok, updated} =
               ctx.test_record
               |> Ash.Changeset.for_update(:update, %{response_text_body: edited},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)

      assert updated.response_text_body == edited
    end
  end
end
