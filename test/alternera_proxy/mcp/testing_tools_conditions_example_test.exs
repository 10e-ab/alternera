defmodule AlterneraProxy.Mcp.TestingToolsConditionsExampleTest do
  @moduledoc """
  The example in `create_test`'s `conditions` description is what a model
  copies: a mock made from it matches the request it names and no other.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.TestMatcher
  alias Ash.Resource.Info

  defp example do
    [argument] =
      TestingTools
      |> Info.action(:create_test)
      |> Map.fetch!(:arguments)
      |> Enum.filter(&(&1.name == :conditions))

    [json] = Regex.run(~r/(\{"0".*\}\})\./, argument.description, capture: :all_but_first)
    Jason.decode!(json)
  end

  defp request(tenant, method, path) do
    %{
      method: method,
      url: "http://api.shop.example" <> path,
      headers: %{},
      host: "api.shop.example",
      path: path,
      query_string: nil,
      query_params: %{},
      scheme: "http",
      port: 80,
      client_ip: "127.0.0.1",
      tenant_id: tenant.id,
      body: ""
    }
  end

  test "a mock made from the example matches GET /health and nothing else" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, created} =
             TestingTools
             |> Ash.ActionInput.for_action(
               :create_test,
               %{
                 type: "mock",
                 status_code: 200,
                 host_pattern: "api.shop.example",
                 conditions: example()
               },
               actor: AlterneraProxy.SystemActor.new(),
               tenant: tenant.id
             )
             |> Ash.run_action()

    TestMatcher.invalidate_for_tenant(tenant.id)

    assert {:ok, %{id: id}, _} =
             TestMatcher.find_matching_test(request(tenant, "GET", "/health"), tenant.id)

    assert id == created.id

    assert {:error, _} =
             TestMatcher.find_matching_test(request(tenant, "POST", "/health"), tenant.id)

    assert {:error, _} =
             TestMatcher.find_matching_test(request(tenant, "GET", "/other"), tenant.id)
  end

  test "a mock created without conditions says, in its result, what it will match" do
    tenant = TestHelpers.create_tenant()

    create = fn args ->
      TestingTools
      |> Ash.ActionInput.for_action(
        :create_test,
        Map.merge(%{type: "mock", status_code: 200}, args),
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant.id
      )
      |> Ash.run_action()
    end

    assert {:ok, %{warning: warning}} = create.(%{host_pattern: "api.shop.example"})
    assert warning =~ "no conditions"
    assert {:ok, result} = create.(%{conditions: example()})
    refute Map.has_key?(result, :warning)
  end

  test "a condition row without a known type is refused, naming the row" do
    tenant = TestHelpers.create_tenant()

    assert {:error, error} =
             TestingTools
             |> Ash.ActionInput.for_action(
               :create_test,
               %{
                 type: "mock",
                 status_code: 200,
                 conditions: %{
                   "0" => %{"type" => "method", "value" => "GET"},
                   "1" => %{"path" => "/health", "operator" => "equals"}
                 }
               },
               actor: AlterneraProxy.SystemActor.new(),
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert inspect(error) =~ ~s(Condition \\"1\\")
    assert inspect(error) =~ "has no known"
  end

  test "a spy needs no status code: it takes 200, as the editor's New test does" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, created} =
             TestingTools
             |> Ash.ActionInput.for_action(
               :create_test,
               %{type: "spy", host_pattern: "api.shop.example", conditions: example()},
               actor: AlterneraProxy.SystemActor.new(),
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert created.type == "spy" or created.type == :spy
    assert created.status_code == 200
  end

  test "a row without what its type compares is refused, naming the row" do
    tenant = TestHelpers.create_tenant()

    create = fn conditions ->
      TestingTools
      |> Ash.ActionInput.for_action(
        :create_test,
        %{type: "spy", host_pattern: "api.shop.example", conditions: conditions},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant.id
      )
      |> Ash.run_action()
    end

    message = fn {:error, error} -> Exception.message(error) end

    assert message.(
             create.(%{"0" => %{"type" => "path", "operator" => "equals", "path" => "/x"}})
           ) =~
             "has no pattern"

    assert message.(create.(%{"0" => %{"type" => "method", "operator" => "equals"}})) =~
             "has no value"

    assert message.(create.(%{"0" => %{"type" => "header", "operator" => "exists"}})) =~
             "names no header"

    assert {:ok, _} =
             create.(%{"0" => %{"type" => "path", "operator" => "equals", "value" => "/x"}})
  end
end
