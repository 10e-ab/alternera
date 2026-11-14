defmodule AlterneraProxy.Pipelines.VariableManifestTest do
  @moduledoc """
  `Pipelines.VariableManifest`: what a set of pipelines needs of the tenant's
  variables, its file form, and the check against a tenant that the import
  wizard and the Activate gate share.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines.VariableManifest

  defp header(value),
    do: %{
      "id" => "set-header",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => value}}]}
    }

  defp pipeline(name, before, extra \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "enabled" => true,
        "before" => before,
        "implementation" => [%{"id" => "upstream", "type" => "upstream"}]
      },
      extra
    )
  end

  describe "of/1" do
    test "lists each variable once by kind, with where it is used" do
      manifest =
        VariableManifest.of([
          pipeline("a", [header("{{BASE_URL}}/x {{secret.API_KEY}}")]),
          pipeline("b", [header("{{BASE_URL}}")], %{
            "conditions" => [%{"type" => "header", "name" => "x", "value" => "{{REGION}}"}]
          })
        ])

      assert [
               %{name: "API_KEY", kind: :secret, used_in: [%{pipeline: "a", step: "set-header"}]},
               %{name: "BASE_URL", kind: :plain, used_in: used},
               %{name: "REGION", kind: :plain, used_in: [%{pipeline: "b", step: nil}]}
             ] = manifest.variables

      assert used == [%{pipeline: "a", step: "set-header"}, %{pipeline: "b", step: "set-header"}]
      assert manifest.unseen == []
    end

    test "reads the variables of the schedules a pipeline carries" do
      schedule = %{
        "name" => "orders",
        "inputs" => %{"region" => "{{REGION}}"},
        "source_settings" => %{
          "queue_url" => "{{QUEUE_URL}}",
          "secret_access_key" => "{{secret.AWS_SECRET}}"
        }
      }

      manifest = VariableManifest.of([pipeline("a", [], %{"schedules" => [schedule]})])
      place = %{pipeline: "a", step: nil, schedule: "orders"}

      assert [
               %{name: "AWS_SECRET", kind: :secret, used_in: [^place]},
               %{name: "QUEUE_URL", kind: :plain, used_in: [^place]},
               %{name: "REGION", kind: :plain, used_in: [^place]}
             ] = manifest.variables

      assert VariableManifest.place_text(place) == ~s("a", schedule orders)

      assert %{
               "variables" => [%{"used_in" => [%{"pipeline" => "a", "schedule" => "orders"}]} | _]
             } =
               VariableManifest.to_file(manifest, nil)
    end

    test "a disabled pipeline needs nothing" do
      manifest =
        VariableManifest.of([pipeline("off", [header("{{X}}")], %{"enabled" => false})])

      assert VariableManifest.empty?(manifest)
    end

    test "a script that reads a variable by a computed name is listed as unseen" do
      script = fn id, source ->
        %{
          "id" => id,
          "plugin" => "script",
          "settings" => %{"language" => "lua", "source" => source}
        }
      end

      manifest =
        VariableManifest.of([
          pipeline("s", [
            script.("literal", ~s|local v = tenant.var("PLAIN_ONE")|),
            script.("computed", ~s|local n = "PRE_FIX"
local v = tenant.var(n)|)
          ])
        ])

      assert Enum.map(manifest.variables, & &1.name) == ["PLAIN_ONE"]
      assert manifest.unseen == [%{pipeline: "s", step: "computed"}]
    end
  end

  describe "to_file/2 and suggestions/1" do
    test "a plain variable carries its value here; a secret never does" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      create_variable(tenant.id, "BASE_URL", "https://dev.example")
      create_variable(tenant.id, "API_KEY", "s3cr3t", secret: true)

      file =
        [pipeline("a", [header("{{BASE_URL}} {{secret.API_KEY}}")])]
        |> VariableManifest.of()
        |> VariableManifest.to_file(tenant.id)

      assert [
               %{"name" => "API_KEY", "kind" => "secret"} = secret,
               %{"name" => "BASE_URL", "kind" => "plain", "value" => "https://dev.example"}
             ] = file["variables"]

      refute Map.has_key?(secret, "value")
      refute inspect(file) =~ "s3cr3t"

      assert VariableManifest.suggestions(file) == %{"BASE_URL" => "https://dev.example"}
    end

    test "a value given for a secret is not a suggestion" do
      file = %{"variables" => [%{"name" => "K", "kind" => "secret", "value" => "leaked"}]}
      assert VariableManifest.suggestions(file) == %{}
      assert VariableManifest.suggestions("nonsense") == %{}
    end
  end

  describe "check/3 and writes/2" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      create_variable(tenant.id, "SAME", "one")
      create_variable(tenant.id, "OTHER", "here")
      create_variable(tenant.id, "WAS_SECRET", "x", secret: true)
      create_variable(tenant.id, "KEY", "k", secret: true)

      manifest =
        VariableManifest.of([
          pipeline("a", [
            header(
              "{{SAME}} {{OTHER}} {{WAS_SECRET}} {{NEW_ONE}} {{secret.KEY}} {{secret.NEW_KEY}}"
            )
          ])
        ])

      suggestions = %{"SAME" => "one", "OTHER" => "there", "NEW_ONE" => "suggested"}
      %{items: VariableManifest.check(manifest, tenant.id, suggestions)}
    end

    test "each item's state against the tenant", %{items: items} do
      by_name = Map.new(items, &{&1.name, &1})

      assert by_name["SAME"].status == :present
      assert %{status: :differs, current: "here", suggestion: "there"} = by_name["OTHER"]
      assert by_name["WAS_SECRET"].status == :wrong_kind
      assert %{status: :missing, suggestion: "suggested"} = by_name["NEW_ONE"]
      assert %{status: :present, current: nil} = by_name["KEY"]
      assert by_name["NEW_KEY"].status == :missing

      assert items |> VariableManifest.missing() |> Enum.map(& &1.name) |> Enum.sort() ==
               ["NEW_KEY", "NEW_ONE", "WAS_SECRET"]
    end

    test "an empty field leaves an item; Update must be ticked", %{items: items} do
      params = %{
        "NEW_ONE" => %{"value" => "kept"},
        "NEW_KEY" => %{"value" => ""},
        "OTHER" => %{"value" => "there", "update" => "false"},
        "WAS_SECRET" => %{"value" => "plain now"}
      }

      assert Enum.sort(VariableManifest.writes(items, params)) == [
               {:create, "NEW_ONE", :plain, "kept"},
               {:retype, "WAS_SECRET", :plain, "plain now"}
             ]

      ticked = put_in(params, ["OTHER", "update"], "true")
      assert {:update, "OTHER", "there"} in VariableManifest.writes(items, ticked)
    end
  end
end
