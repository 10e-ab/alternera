defmodule Alternera.Plugins.RequestTenantVariablesTest do
  @moduledoc """
  A Request step's URL path and query and header values take tenant
  variables, secrets included: the call carries the references, as does
  the step's summary (the URLs it called, a dry run's "would call") and
  the kept record of a played call. In an exchange with a secret token the
  call carries them stamped with it, and the token with them; the summary
  and the fingerprint do not. The door the call reaches resolves them where
  it writes the request upstream (`Pipelines.WireSecrets`).

  async: false — the forward side is stubbed through the application env.
  """
  use Alternera.DataCase, async: false

  require Ash.Query

  import Alternera.TenantVarFixtures

  alias Alternera.Licensing
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Variable
  alias Alternera.Testing.VariableSubstitutor

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})

      {:ok,
       %{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: ~s({"ok":true}),
         exchange_id: "call-exchange-1"
       }}
    end
  end

  defmodule FailingCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {:ok, %{status: 401, headers: [], body: ~s({"error":"denied"}), exchange_id: "call-401"}}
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

    tenant = Alternera.TestHelpers.create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "VERSION", "v2")
    %{tenant: tenant}
  end

  defp pipeline(tenant, identity \\ %{}) do
    sections = %{
      on_receive: [
        %{
          "plugin" => "request",
          "id" => "call",
          "settings" => %{
            "method" => "GET",
            "url" => "https://api.example.com/{{VERSION}}/orders?key={{secret.TOKEN}}&page=1",
            "headers" => [%{"name" => "X-Api-Key", "value" => "k={{secret.TOKEN}}"}],
            "target" => %{"in" => "vars", "name" => "result"},
            "proxy_user_id" => @user
          }
        }
      ]
    }

    identity = Map.merge(%{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}, identity)
    Map.merge(%{id: "p", name: "r", tenant_id: tenant.id}, Runner.prepare(sections, identity))
  end

  defp request(tenant),
    do: %{
      id: "exchange-1",
      method: "GET",
      url: "http://h/x",
      path: "/x",
      headers: %{},
      tenant_id: tenant.id
    }

  test "the call and the summary carry references, never a value", %{tenant: tenant} do
    %Runner.Result{status: :cont, outcomes: [outcome]} =
      Runner.run_request(pipeline(tenant), request(tenant))

    assert_receive {:called, call}

    # A reference in the path or the query is percent-encoded like any
    # value there; the door resolves that form too.
    assert call.url ==
             "https://api.example.com/v2/orders?key=%7B%7Bsecret.TOKEN%7D%7D&page=1"

    assert {"X-Api-Key", "k={{secret.TOKEN}}"} in call.headers
    refute Map.has_key?(call, :sensitive)
    refute inspect(call, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"

    [called] = outcome.summary.calls
    assert called.url == "https://api.example.com/v2/orders?key={{secret.TOKEN}}&page=1"
    refute inspect(outcome, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
  end

  test "in an exchange with a token the call is stamped; the summary and fingerprint are not",
       %{tenant: tenant} do
    token = WireSecrets.new_token()
    request = Map.put(request(tenant), :secret_token, token)

    %Runner.Result{status: :cont, outcomes: [outcome]} =
      Runner.run_request(pipeline(tenant), request)

    assert_receive {:called, call}
    assert call.secret_token == token

    assert call.url ==
             "https://api.example.com/v2/orders?key=%7B%7Bsecret.TOKEN.#{token}%7D%7D&page=1"

    assert {"X-Api-Key", "k={{secret.TOKEN.#{token}}}"} in call.headers

    [called] = outcome.summary.calls
    assert called.url == "https://api.example.com/v2/orders?key={{secret.TOKEN}}&page=1"

    # The fingerprint is the same whatever the exchange's token.
    %Runner.Result{outcomes: [dry]} =
      Runner.run_request(pipeline(tenant, %{dry_run?: true}), request(tenant))

    assert outcome.summary.fingerprint == dry.summary.fingerprint
  end

  test "a dry run says what it would call with references", %{tenant: tenant} do
    %Runner.Result{outcomes: [outcome]} =
      Runner.run_request(pipeline(tenant, %{dry_run?: true}), request(tenant))

    assert outcome.summary.would_call =~ "key={{secret.TOKEN}}"
    refute outcome.summary.would_call =~ "s3cr3t"
  end

  test "a played call's kept record shows references", %{tenant: tenant} do
    %Runner.Result{outcomes: [outcome]} =
      Runner.run_request(
        pipeline(tenant, %{dry_run?: true, run_step_id: "call"}),
        request(tenant)
      )

    played = outcome.summary.played
    entry = SavedStepOutputs.entry(played, %{tenant_id: tenant.id})

    serialized = Jason.encode!(entry)
    refute serialized =~ "s3cr3t"
    assert entry["record"]["request"]["url"] =~ "{{secret.TOKEN}}"
    assert ["X-Api-Key", "k={{secret.TOKEN}}"] in entry["record"]["request"]["headers"]
  end

  test "a failed call's error names the call with the reference, never the value",
       %{tenant: tenant} do
    Application.put_env(:alternera, :forward_call, FailingCall)
    token = WireSecrets.new_token()

    %Runner.Result{status: :error, error: error} =
      Runner.run_request(pipeline(tenant), Map.put(request(tenant), :secret_token, token))

    assert error.request == %{
             "method" => "GET",
             "url" => "https://api.example.com:443/v2/orders",
             "query" => %{"key" => "{{secret.TOKEN}}", "page" => "1"}
           }

    refute inspect(error) =~ token

    refute inspect(error, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t"
  end

  describe "a plain variable in the origin" do
    setup %{tenant: tenant} do
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
      )

      on_exit(fn -> Licensing.delete_test_override(:features) end)

      create_variable(tenant.id, "API_HOST", "api.example.com")

      qa =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "QA"}, tenant: tenant.id)
        |> Ash.create!(authorize?: false)

      Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: "API_HOST", value: "qa.example.com:8443", environment_id: qa.id},
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

      %{qa: qa}
    end

    defp host_pipeline(tenant) do
      sections = %{
        on_receive: [
          %{
            "plugin" => "request",
            "id" => "call",
            "settings" => %{
              "method" => "GET",
              "url" => "https://{{API_HOST}}/{{VERSION}}/orders",
              "target" => %{"in" => "vars", "name" => "result"},
              "proxy_user_id" => @user
            }
          }
        ]
      }

      identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}
      Map.merge(%{id: "p", name: "r", tenant_id: tenant.id}, Runner.prepare(sections, identity))
    end

    test "names the host of the request's environment", %{tenant: tenant, qa: qa} do
      Runner.run_request(host_pipeline(tenant), request(tenant))
      assert_receive {:called, %{url: "https://api.example.com/v2/orders"}}

      Runner.run_request(
        host_pipeline(tenant),
        Map.put(request(tenant), :auth_info, %{environment_id: qa.id})
      )

      assert_receive {:called, %{url: "https://qa.example.com:8443/v2/orders"}}
    end

    test "a value that is not a host and port fails the step", %{tenant: tenant, qa: qa} do
      for value <- ["evil.example.com/steal?x=", "u:p@api.example.com", "a b"] do
        Variable
        |> Ash.Query.filter(environment_id == ^qa.id)
        |> Ash.read_one!(tenant: tenant.id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{value: value}, tenant: tenant.id)
        |> Ash.update!(tenant: tenant.id, authorize?: false)

        VariableSubstitutor.invalidate_cache(tenant.id)

        assert %Runner.Result{status: :error, error: error} =
                 Runner.run_request(
                   host_pipeline(tenant),
                   Map.put(request(tenant), :auth_info, %{environment_id: qa.id})
                 )

        assert error.type == "invalid_request"
        assert error.message =~ "not a scheme, host and port"
        refute_received {:called, _call}
      end
    end
  end

  # The call's body is the value at its source as it is: it carries the
  # caller's references only when that source does (`SecretParts.of_call/4`).
  test "the call names its body among its parts only when its source holds a reference",
       %{tenant: tenant} do
    sections = %{
      on_receive: [
        %{
          "plugin" => "request",
          "id" => "call",
          "settings" => %{
            "method" => "POST",
            "url" => "https://api.example.com/orders",
            "source" => %{"in" => "vars", "name" => "payload"},
            "target" => %{"in" => "vars", "name" => "result"},
            "proxy_user_id" => @user
          }
        }
      ]
    }

    identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}

    pipeline =
      Map.merge(%{id: "p", name: "r", tenant_id: tenant.id}, Runner.prepare(sections, identity))

    request = Map.put(request(tenant), :secret_token, WireSecrets.new_token())

    # A reference in the caller's headers only: the body read from a
    # variable holds none.
    Runner.run_request(pipeline, Map.put(request, :secrets, [:request_headers]))
    assert_receive {:called, call}
    assert call.secrets == []

    # A reference in the variables: the body read from one may hold it.
    Runner.run_request(pipeline, Map.put(request, :secrets, [:variables]))
    assert_receive {:called, call}
    assert call.secrets == [:variables, :request_body]
  end
end
