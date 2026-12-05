defmodule Alternera.Pipelines.EnvironmentVariablesTest do
  @moduledoc """
  A pipeline resolves its tenant variables in the environment its request
  runs in (`TenantVars.environment/1`, from the `auth_info` the door set,
  `Proxy.RequestEnvironment.put/2`): an environment's value over the
  global one, secrets too where the request is written upstream
  (`PipelineHook.secret_owner/2`), a Request step's call in the same
  environment whoever it is made as, and the save check against every
  environment.

  async: false — the forward side is stubbed through the application env.
  """
  use Alternera.DataCase, async: false

  import Alternera.TenantVarFixtures

  alias Alternera.Licensing
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Variable

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      {:ok, %{status: 200, headers: [], body: "{}", exchange_id: "call-1"}}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    licence(true)
    tenant = TestHelpers.create_tenant()
    qa = environment(tenant, "QA")

    create_variable(tenant.id, "VERSION", "v-global")
    create_variable(tenant.id, "TOKEN", "global-token", secret: true)
    env_variable(tenant, qa, "VERSION", "v-qa")
    env_variable(tenant, qa, "TOKEN", "qa-token", secret: true)

    %{tenant: tenant, qa: qa}
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{
        environments: enabled?,
        variables: true
      })
    )
  end

  defp environment(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp env_variable(tenant, environment, key, value, opts \\ []) do
    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{
        key: key,
        value: value,
        is_global: false,
        environment_id: environment.id,
        is_secret: Keyword.get(opts, :secret, false)
      },
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp pipeline(tenant) do
    sections = %{
      on_receive: [
        %{
          "plugin" => "request",
          "id" => "call",
          "settings" => %{
            "method" => "GET",
            "url" => "https://api.example.com/{{VERSION}}/orders",
            "target" => %{"in" => "vars", "name" => "result"},
            "proxy_user_id" => @user
          }
        }
      ]
    }

    identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}
    Map.merge(%{id: "p", name: "r", tenant_id: tenant.id}, Runner.prepare(sections, identity))
  end

  defp request(tenant, auth_info) do
    %{
      id: "exchange-1",
      method: "GET",
      url: "http://h/x",
      path: "/x",
      headers: %{},
      tenant_id: tenant.id,
      auth_info: auth_info
    }
  end

  describe "a pipeline's variables" do
    test "resolve in the request's environment, its value over the global one", ctx do
      Runner.run_request(pipeline(ctx.tenant), request(ctx.tenant, %{environment_id: ctx.qa.id}))

      assert_receive {:called, call}
      assert call.url == "https://api.example.com/v-qa/orders"
      assert call.environment_id == ctx.qa.id
    end

    test "a request in no environment resolves the global ones", ctx do
      Runner.run_request(pipeline(ctx.tenant), request(ctx.tenant, %{}))

      assert_receive {:called, call}
      assert call.url == "https://api.example.com/v-global/orders"
      assert call.environment_id == nil
    end

    test "without the licence the environment's values are not read", ctx do
      licence(false)

      Runner.run_request(pipeline(ctx.tenant), request(ctx.tenant, %{environment_id: ctx.qa.id}))

      assert_receive {:called, call}
      assert call.url == "https://api.example.com/v-global/orders"
    end
  end

  describe "secrets written upstream" do
    test "resolve in the request's environment", ctx do
      token = WireSecrets.new_token()
      body = "key={{secret.TOKEN.#{token}}}"

      qa = PipelineHook.secret_owner(ctx.tenant.id, %{environment_id: ctx.qa.id})
      assert qa == {ctx.tenant.id, ctx.qa.id}
      assert {:ok, "key=qa-token"} = WireSecrets.resolve_body(body, qa, token)

      global = PipelineHook.secret_owner(ctx.tenant.id, %{})
      assert global == ctx.tenant.id
      assert {:ok, "key=global-token"} = WireSecrets.resolve_body(body, global, token)
    end
  end

  describe "the environment on auth_info" do
    test "a Request step's call keeps the environment of the request that made it", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})

      inherited = %{proxy_user_id: user.id, environment_id: nil, inherited_environment: true}
      assert RequestEnvironment.put(inherited, nil) == inherited

      assert RequestEnvironment.put(%{proxy_user_id: user.id}, nil).environment_id == ctx.qa.id
    end

    test "a token fetch runs in the environment whose token it fetches", ctx do
      fetching = %{token_fetch: %{profile_id: "p", environment_id: ctx.qa.id}}
      assert RequestEnvironment.put(fetching, nil).environment_id == ctx.qa.id

      assert RequestEnvironment.forget(RequestEnvironment.put(fetching, nil)).environment_id ==
               ctx.qa.id
    end

    test "is forgotten before a keep-alive connection's next request", ctx do
      assert RequestEnvironment.forget(%{environment_id: ctx.qa.id, method: :basic}) ==
               %{method: :basic}

      assert RequestEnvironment.forget(%{environment_id: ctx.qa.id}) == nil
      assert RequestEnvironment.forget(nil) == nil

      inherited = %{environment_id: ctx.qa.id, inherited_environment: true}
      assert RequestEnvironment.forget(inherited) == inherited
    end

    test "is set on every request, nil included, so the recording can tell", ctx do
      assert RequestEnvironment.fetch(RequestEnvironment.put(%{}, nil)) == {:ok, nil}
      assert RequestEnvironment.fetch(%{}) == :error
      assert RequestEnvironment.put(nil, nil) == nil
      assert TenantVars.environment(%{auth_info: %{environment_id: ctx.qa.id}}) == ctx.qa.id
      assert TenantVars.environment(%{auth_info: nil}) == nil
    end
  end

  describe "the save check" do
    test "a reference is checked against every environment's kinds", ctx do
      env_variable(ctx.tenant, ctx.qa, "QA_ONLY", "x", secret: true)

      # Secret in QA: a plain reference is refused, a secret one passes.
      assert [error] =
               TenantVars.kind_errors_everywhere([{"{{QA_ONLY}}", :secret}], ctx.tenant.id)

      assert error =~ "is a secret variable"

      assert [] ==
               TenantVars.kind_errors_everywhere([{"{{secret.QA_ONLY}}", :secret}], ctx.tenant.id)
    end

    test "a variable defined in one environment only is not 'not defined'", ctx do
      env_variable(ctx.tenant, ctx.qa, "QA_PLAIN", "x")

      assert "QA_PLAIN" in TenantVars.names(ctx.tenant.id).plain

      conditions = [%{"field" => "path", "operator" => "equals", "value" => "/{{QA_PLAIN}}"}]
      warnings = TenantVars.warnings(%{}, conditions, ctx.tenant.id)

      refute Enum.any?(warnings, &(&1 =~ "does not define"))
      assert [warning] = Enum.filter(warnings, &(&1 =~ "QA_PLAIN"))
      assert warning =~ "only QA define"
    end

    test "a name defined globally gets no warning, one defined nowhere is undefined", ctx do
      conditions = [
        %{"field" => "path", "operator" => "equals", "value" => "/{{VERSION}}/{{NOWHERE}}"}
      ]

      assert [warning] = TenantVars.warnings(%{}, conditions, ctx.tenant.id)
      assert warning =~ "{{NOWHERE}}, which this tenant does not define"
    end
  end

  describe "the names editors suggest" do
    test "leave out a name that is plain in one environment and secret in another", ctx do
      create_variable(ctx.tenant.id, "MIXED", "plain")
      env_variable(ctx.tenant, ctx.qa, "MIXED", "secret", secret: true)

      names = TenantVars.names(ctx.tenant.id)

      refute "MIXED" in names.plain
      refute "MIXED" in names.secret
      assert "VERSION" in names.plain
      assert "TOKEN" in names.secret
    end
  end
end
