defmodule Alternera.ExportImport.PreClientNamesRefusalTest do
  @moduledoc """
  Proxy users and callers became clients (format version 20) without a
  conversion, so an older export that holds one of the old names is
  refused with a message that says why, in the preview and on apply,
  rather than imported without its clients. An older export that holds
  none of them still imports.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.{Exporter, Format, Importer}

  @refusal Format.pre_client_names_refusal()

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    %{tenant: tenant, user: user}
  end

  defp pipeline(version, step) do
    Exporter.to_yaml(%{
      "format_version" => version,
      "resource_type" => "pipeline",
      "name" => "Old pipeline",
      "host_pattern" => "api.example.com",
      "before" => [step],
      "implementation" => [%{"plugin" => "upstream", "configuration" => %{}}]
    })
  end

  defp refused?(source, tenant) do
    case Importer.validate(source, tenant.id) do
      {:ok, preview} -> not preview.valid and @refusal in preview.errors
      {:error, errors} -> @refusal in errors
    end
  end

  defp zip(entries) do
    {:ok, {_name, zip}} = :zip.create(~c"old-export.zip", entries, [:memory])
    zip
  end

  describe "a single pipeline document of version 19" do
    test "naming a step's proxy user is refused, in the preview and on apply", ctx do
      yaml =
        pipeline(19, %{
          "plugin" => "request",
          "configuration" => %{"url" => "https://x.test/", "proxy_user_name" => "Partner"}
        })

      assert refused?(yaml, ctx.tenant)

      assert {:error, errors} =
               Importer.apply_import(yaml, ctx.tenant.id, :create_only, actor: ctx.user)

      assert @refusal in errors
    end

    test "reading the caller in a template or a script is refused", ctx do
      for value <- ["${caller.name}", "return req.caller.id"] do
        yaml =
          pipeline(19, %{
            "plugin" => "set",
            "configuration" => %{"to" => "header:X-Who", "value" => value}
          })

        assert refused?(yaml, ctx.tenant), value
      end
    end

    test "with none of the old names is not refused", ctx do
      yaml =
        pipeline(19, %{
          "plugin" => "set",
          "configuration" => %{"to" => "header:X-Who", "value" => "the caller's own"}
        })

      refute refused?(yaml, ctx.tenant)
    end
  end

  test "the same names in a version 20 document are not refused", ctx do
    yaml =
      pipeline(20, %{
        "plugin" => "set",
        "configuration" => %{"to" => "header:X-Who", "value" => "${caller.name}"}
      })

    refute refused?(yaml, ctx.tenant)
  end

  describe "an archive with a proxy_users/ entry" do
    setup do
      %{
        zip:
          zip([
            {~c"meta.yaml", "format_version: 19\nresource_counts:\n  proxy_users: 1\n"},
            {~c"proxy_users/partner.yaml", "display_name: Partner\n"}
          ])
      }
    end

    test "the preview names the change", ctx do
      assert {:ok, preview} = Importer.validate(ctx.zip, ctx.tenant.id)
      refute preview.valid
      assert @refusal in preview.errors
    end

    test "apply refuses it", ctx do
      assert {:error, errors} =
               Importer.apply_import(ctx.zip, ctx.tenant.id, :create_only, actor: ctx.user)

      assert @refusal in errors
    end
  end

  describe "an archive without a proxy_users/ entry" do
    defp archive(step) do
      zip([
        {~c"meta.yaml", "format_version: 19\n"},
        {~c"pipelines/old.yaml", pipeline(19, step)}
      ])
    end

    test "whose pipeline names a step's proxy user is refused", ctx do
      zip =
        archive(%{
          "plugin" => "request",
          "configuration" => %{"url" => "https://x.test/", "proxy_user_name" => "Partner"}
        })

      assert refused?(zip, ctx.tenant)
    end

    test "whose pipeline holds none of the old names is not refused", ctx do
      zip = archive(%{"plugin" => "set", "configuration" => %{"to" => "header:X-Who"}})

      refute refused?(zip, ctx.tenant)
    end
  end

  test "pre_client_names?/1 finds whole words only" do
    assert Format.pre_client_names?(%{"proxy_user_id" => "x"})
    assert Format.pre_client_names?([%{"type" => "caller_group"}])
    assert Format.pre_client_names?(%{"plugin" => "assert_caller"})
    refute Format.pre_client_names?(%{"as_client_id" => "x", "note" => "callers"})
    refute Format.pre_client_names?(%{"plugin" => "pass_client_identity"})
  end
end
