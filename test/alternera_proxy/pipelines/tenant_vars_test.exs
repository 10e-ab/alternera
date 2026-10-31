defmodule AlterneraProxy.Pipelines.TenantVarsTest do
  @moduledoc """
  `Pipelines.TenantVars`: the two kinds of reference, their resolution
  against a tenant's variables, the kind rule, and the save-time checks.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Pipelines.UnresolvedVariableError

  doctest TenantVars

  setup do
    tenant = create_tenant()
    create_variable(tenant.id, "BASE", "https://partner.example.com")
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    %{tenant: tenant, scope: TenantVars.scope(tenant.id, nil)}
  end

  describe "scope/2" do
    test "holds the values, secrets decrypted, and the secret names", %{scope: scope} do
      assert scope.values["BASE"] == "https://partner.example.com"
      assert scope.values["TOKEN"] == "s3cr3t-value"
      assert MapSet.member?(scope.secret_keys, "TOKEN")
      refute MapSet.member?(scope.secret_keys, "BASE")
    end

    test "is nil without a tenant" do
      assert TenantVars.scope(nil, nil) == nil
    end

    test "for_step/1 drops the secrets' values and keeps resolution the same", %{scope: scope} do
      step_scope = scope |> TenantVars.with_token("tok") |> TenantVars.for_step()

      refute Map.has_key?(step_scope.values, "TOKEN")
      assert step_scope.values["BASE"] == "https://partner.example.com"
      assert MapSet.member?(step_scope.secret_keys, "TOKEN")

      assert TenantVars.value(:plain, "BASE", step_scope) ==
               {:ok, "https://partner.example.com"}

      assert {:ok, stamped} = TenantVars.value(:secret, "TOKEN", step_scope)
      refute stamped =~ "s3cr3t-value"
      assert {:error, _not_secret} = TenantVars.value(:secret, "BASE", step_scope)
      assert {:error, _is_secret} = TenantVars.value(:plain, "TOKEN", step_scope)
      assert TenantVars.for_step(nil) == nil
    end

    test "every pipeline resolves in the global variables" do
      assert TenantVars.environment(%{id: "p"}) == nil
    end
  end

  describe "a variable change" do
    test "is broadcast so every node drops its cached variables", %{tenant: tenant} do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:changes")
      create_variable(tenant.id, "NEW_ONE", "x")
      tenant_id = tenant.id
      assert_receive {:variables_changed, ^tenant_id}, 1_000
    end

    test "is seen by the next resolution on this node", %{tenant: tenant} do
      assert TenantVars.scope(tenant.id, nil).values["LATER"] == nil
      create_variable(tenant.id, "LATER", "now")
      assert TenantVars.scope(tenant.id, nil).values["LATER"] == "now"
    end
  end

  describe "resolve/4" do
    test "resolves a plain reference and leaves a secret one as written", %{scope: scope} do
      assert TenantVars.resolve("{{BASE}}/x?k={{secret.TOKEN}}", scope) ==
               {:ok, "https://partner.example.com/x?k={{secret.TOKEN}}"}
    end

    test "a text without references comes back through `literal`", %{scope: scope} do
      assert TenantVars.resolve("plain", scope, [], &String.upcase/1) == {:ok, "PLAIN"}
    end

    test "the literal parts only go through `literal`, never a resolved value", %{scope: scope} do
      assert {:ok, "[a]https://partner.example.com[b]"} =
               TenantVars.resolve("a{{BASE}}b", scope, [], &"[#{&1}]")
    end

    test "a plain reference to a secret does not resolve", %{scope: scope} do
      assert {:error, message} = TenantVars.resolve("{{TOKEN}}", scope)
      assert message =~ "{{TOKEN}} is a secret variable"
      refute message =~ "s3cr3t"
    end

    test "a secret reference to a plain variable does not resolve", %{scope: scope} do
      assert {:error, message} = TenantVars.resolve("{{secret.BASE}}", scope)
      assert message =~ "not secret"
    end

    test "an undefined name does not resolve", %{scope: scope} do
      assert TenantVars.resolve("{{NOPE}}", scope) == {:error, "variable {{NOPE}} is not defined"}
    end

    test "allow_secret?: false refuses a secret reference", %{scope: scope} do
      assert {:error, message} =
               TenantVars.resolve("{{secret.TOKEN}}", scope, allow_secret?: false)

      assert message =~ "cannot be used here"
    end

    test "other double braces are not references", %{scope: scope} do
      assert TenantVars.resolve("{{ BASE }} {{base}} {{#if}}", scope) ==
               {:ok, "{{ BASE }} {{base}} {{#if}}"}
    end

    test "resolve!/4 raises UnresolvedVariableError naming the reference", %{scope: scope} do
      assert_raise UnresolvedVariableError, "variable {{NOPE}} is not defined", fn ->
        TenantVars.resolve!("{{NOPE}}", scope)
      end
    end
  end

  describe "secret_value/2 (where the request leaves the proxy)" do
    test "the value of a secret", %{scope: scope} do
      assert TenantVars.secret_value("TOKEN", scope) == {:ok, "s3cr3t-value"}
    end

    test "a plain variable or an undefined name is unknown", %{scope: scope} do
      assert TenantVars.secret_value("BASE", scope) == :unknown
      assert TenantVars.secret_value("NOPE", scope) == :unknown
      assert TenantVars.secret_value("TOKEN", nil) == :unknown
    end

    test "an undecryptable secret is an error that says so", %{tenant: tenant} do
      scope = %{TenantVars.scope(tenant.id, nil) | values: %{}}

      assert TenantVars.secret_value("TOKEN", scope) ==
               {:error, "secret variable {{secret.TOKEN}} cannot be decrypted"}

      # A step still checks the name and keeps the reference.
      assert TenantVars.resolve("{{secret.TOKEN}}", scope) == {:ok, "{{secret.TOKEN}}"}
    end
  end

  describe "settings a plugin cannot read" do
    test "unreadable/1 names the steps whose references could not be read" do
      templates = [{"{{A}}", :secret}, {:unreadable, "rewrite"}, {:unreadable, "rewrite"}]
      assert TenantVars.unreadable(templates) == ["rewrite"]
      assert TenantVars.placement_errors(templates) == []
      assert TenantVars.refs_in(Enum.map(templates, &elem(&1, 0))) == %{plain: ["A"], secret: []}
    end

    test "unknown references are not none" do
      refute TenantVars.none?(:unknown)
      assert TenantVars.none?(%{plain: [], secret: []})
    end
  end

  describe "save-time checks" do
    test "placement_errors/1: a secret only where the setting allows it" do
      assert TenantVars.placement_errors([{"{{secret.TOKEN}}", :secret}]) == []

      assert [message] = TenantVars.placement_errors([{"x {{secret.TOKEN}}", :plain}])
      assert message =~ "cannot be used in this setting"
    end

    test "kind_errors/2: a reference must match its variable's kind", %{scope: scope} do
      assert TenantVars.kind_errors([{"{{BASE}} {{secret.TOKEN}}", :secret}], scope) == []
      assert [plain] = TenantVars.kind_errors([{"{{TOKEN}}", :secret}], scope)
      assert plain =~ "reference it as {{secret.TOKEN}}"
      assert [secret] = TenantVars.kind_errors([{"{{secret.BASE}}", :secret}], scope)
      assert secret =~ "reference it as {{BASE}}"
      # A name the tenant does not define is a warning, not an error.
      assert TenantVars.kind_errors([{"{{NOPE}}", :secret}], scope) == []
    end

    test "warnings/3 names what the tenant does not define", %{tenant: tenant} do
      sections = %{
        on_receive: [
          %{
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "{{BASE}} {{NOPE}}"}}]
            }
          }
        ]
      }

      assert TenantVars.warnings(sections, nil, tenant.id) == [
               "references {{NOPE}}, which this tenant does not define"
             ]
    end

    test "templates_of/2 reads steps in containers and branch conditions as plain" do
      sections = %{
        on_receive: [
          %{
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "header", "name" => "x", "value" => "{{BASE}}"}],
                "steps" => [
                  %{
                    "plugin" => "fail",
                    "settings" => %{"message" => "m {{BASE}}"}
                  }
                ]
              }
            ]
          }
        ]
      }

      templates = TenantVars.templates_of(sections, [%{"value" => "{{OTHER}}"}])

      assert {"{{BASE}}", :plain} in templates
      assert {"m {{BASE}}", :plain} in templates
      assert {"{{OTHER}}", :plain} in templates
    end
  end
end
