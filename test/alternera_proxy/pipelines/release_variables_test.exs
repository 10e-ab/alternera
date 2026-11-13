defmodule AlterneraProxy.Pipelines.ReleaseVariablesTest do
  @moduledoc """
  A release's manifest of tenant variables across environments: the export
  carries plain values as suggestions and secrets by name, the import offers
  to create what is missing and can finish with items left, and Activate
  refuses until every variable is defined here with its kind.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.ReleaseApi
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.VariableManifest
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})

    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)

    {:ok, dev} = Releases.turn_on(dev, dev_user)
    {:ok, prod} = Releases.turn_on(prod, prod_user)

    create_variable(dev.id, "BASE_URL", "https://dev.example")
    create_variable(dev.id, "REGION", "eu")
    create_variable(dev.id, "API_KEY", "dev-s3cr3t", secret: true)

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: dev.id,
        name: "Calls out",
        host_pattern: "moved.example.com",
        before: [
          %{
            "id" => "set-header",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{
                  "type" => "headers",
                  "set" => %{
                    "X-Base" => "{{BASE_URL}}",
                    "X-Region" => "{{REGION}}",
                    "X-Key" => "{{secret.API_KEY}}"
                  }
                }
              ]
            }
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: dev.id,
      actor: dev_user
    )
    |> Ash.create!(tenant: dev.id)

    {:ok, release} = Releases.create(dev.id, dev_user, name: "Moved")

    %{dev: dev, prod: prod, dev_user: dev_user, prod_user: prod_user, release: release}
  end

  defp yaml!(release, scope \\ :unmasked) do
    {:ok, map} = Exporter.export_release(release, scope)
    Exporter.to_yaml(map)
  end

  defp landed!(ctx) do
    {:ok, releases} = Releases.list(ctx.prod.id, ctx.prod_user)
    Enum.find(releases, &is_nil(&1.activated_at))
  end

  test "the file carries plain values, never a secret's, even masked", ctx do
    {:ok, map} = Exporter.export_release(ctx.release, :masked)

    assert %{"variables" => variables} = map["requires"]
    by_name = Map.new(variables, &{&1["name"], &1})

    assert by_name["BASE_URL"]["value"] == "https://dev.example"
    assert by_name["API_KEY"]["kind"] == "secret"
    refute Map.has_key?(by_name["API_KEY"], "value")
    refute yaml!(ctx.release, :masked) =~ "dev-s3cr3t"
  end

  test "the preview lists what is missing, differing and of the other kind", ctx do
    create_variable(ctx.prod.id, "REGION", "us")
    create_variable(ctx.prod.id, "BASE_URL", "x", secret: true)

    {:ok, preview} = Importer.validate(yaml!(ctx.release), ctx.prod.id, actor: ctx.prod_user)

    states = Map.new(preview.variables, &{&1.name, {&1.status, &1.suggestion}})

    assert states == %{
             "API_KEY" => {:missing, nil},
             "BASE_URL" => {:wrong_kind, "https://dev.example"},
             "REGION" => {:differs, "eu"}
           }

    refute Enum.any?(preview.warnings, &(&1 =~ "does not define"))
  end

  test "an import can finish with items left; Activate refuses until they are set", ctx do
    create_variable(ctx.prod.id, "REGION", "us")

    {:ok, results} =
      Importer.apply_import(yaml!(ctx.release), ctx.prod.id, :create_only,
        actor: ctx.prod_user,
        variables: %{
          "BASE_URL" => %{"value" => "https://prod.example"},
          "API_KEY" => %{"value" => ""},
          "REGION" => %{"value" => "eu", "update" => "false"}
        }
      )

    assert results.variables.created == ["BASE_URL"]
    assert Enum.map(results.variables_left, & &1.name) == ["API_KEY"]

    landed = landed!(ctx)
    assert landed.imported_from["variable_suggestions"]["BASE_URL"] == "https://dev.example"

    # Unticked: the differing value is kept.
    {:ok, items, _unseen} = Releases.variable_check(landed)
    assert %{status: :differs, current: "us"} = Enum.find(items, &(&1.name == "REGION"))

    assert {:error, {:missing_variables, [%{name: "API_KEY"}]}} =
             Releases.activate(ctx.prod, landed.id, ctx.prod_user)

    assert {:error, %{message: message}} =
             ReleaseApi.activate(%{id: landed.id}, %{tenant: ctx.prod.id, actor: ctx.prod_user})

    assert message =~ "{{secret.API_KEY}}"

    create_variable(ctx.prod.id, "API_KEY", "prod-s3cr3t", secret: true)

    assert {:ok, %{activated_at: %DateTime{}}} =
             Releases.activate(ctx.prod, landed.id, ctx.prod_user)
  end

  test "Activate checks the tenant as it is then", ctx do
    {:ok, _results} =
      Importer.apply_import(yaml!(ctx.release), ctx.prod.id, :create_only,
        actor: ctx.prod_user,
        variables: %{
          "BASE_URL" => %{"value" => "https://prod.example"},
          "REGION" => %{"value" => "eu"},
          "API_KEY" => %{"value" => "prod-s3cr3t"}
        }
      )

    landed = landed!(ctx)
    {:ok, items, _unseen} = Releases.variable_check(landed)
    # A value set here that is not the source's differs, which never stops it.
    assert VariableManifest.missing(items) == []
    assert %{status: :differs} = Enum.find(items, &(&1.name == "BASE_URL"))

    destroy_variable!(ctx.prod.id, "REGION")

    assert {:error, {:missing_variables, [%{name: "REGION"}]}} =
             Releases.activate(ctx.prod, landed.id, ctx.prod_user)

    assert {:ok, %{variables: variables}} =
             ReleaseApi.get(%{id: landed.id}, %{tenant: ctx.prod.id, actor: ctx.prod_user})

    assert %{status: :missing, suggested_value: "eu"} =
             Enum.find(variables, &(&1.name == "REGION"))

    create_variable(ctx.prod.id, "REGION", "eu")
    {:ok, _activated} = Releases.activate(ctx.prod, landed.id, ctx.prod_user)
    destroy_variable!(ctx.prod.id, "REGION")

    # Activated already: that is the refusal, not the variable.
    assert {:error, error} = Releases.activate(ctx.prod, landed.id, ctx.prod_user)
    refute match?({:missing_variables, _}, error)
  end

  test "a kind mismatch filled in becomes the kind the pipelines use", ctx do
    create_variable(ctx.prod.id, "BASE_URL", "x", secret: true)

    {:ok, results} =
      Importer.apply_import(yaml!(ctx.release), ctx.prod.id, :create_only,
        actor: ctx.prod_user,
        variables: %{"BASE_URL" => %{"value" => "https://prod.example"}}
      )

    assert results.variables.updated == ["BASE_URL"]

    {:ok, items, _unseen} = Releases.variable_check(landed!(ctx))

    assert %{status: :differs, current: "https://prod.example"} =
             Enum.find(items, &(&1.name == "BASE_URL"))
  end

  defp destroy_variable!(tenant_id, key) do
    AlterneraProxy.Testing.Variable
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one!(tenant: tenant_id, authorize?: false)
    |> Ash.destroy!(tenant: tenant_id, authorize?: false)
  end
end
