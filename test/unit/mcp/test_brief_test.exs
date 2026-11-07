defmodule AlterneraProxy.Mcp.TestBriefTest do
  @moduledoc """
  The mock and spy brief (`Mcp.TestGuide.brief/0`, what `get_test_guide`
  returns) is what a small model copies from, so its examples must do what
  it says: the condition rows, the mock and its script are saved through
  `create_test` and matched and served here, and the spy's assertions are
  evaluated against an answer that passes and one that fails.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.TestGuide
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.Testing.TestMatcher

  defp blocks(language) do
    ~r/```#{language}\n(.*?)```/s
    |> Regex.scan(TestGuide.brief(), capture: :all_but_first)
    |> Enum.map(fn [text] -> text end)
  end

  defp json_examples, do: blocks("json") |> Enum.map(&Jason.decode!/1)

  defp create_test(tenant, args) do
    TestingTools
    |> Ash.ActionInput.for_action(:create_test, args,
      actor: AlterneraProxy.SystemActor.new(),
      tenant: tenant.id
    )
    |> Ash.run_action()
  end

  defp request(tenant, method, path, headers \\ %{}) do
    %{
      method: method,
      url: "http://api.shop.example" <> path,
      headers: headers,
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

  defp match(tenant, request) do
    case TestMatcher.find_matching_test(request, tenant.id) do
      {:ok, test, _} -> test
      {:error, _} -> nil
    end
  end

  test "get_test_guide returns the brief, and create_test points to it" do
    assert {:ok, text} =
             TestingTools
             |> Ash.ActionInput.for_action(:get_test_guide, %{})
             |> Ash.run_action(authorize?: false)

    assert text == TestGuide.brief()
    assert length(json_examples()) == 3
    assert [_lua] = blocks("lua")

    tool = AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.find(&(&1.name == :create_test))
    assert AshAi.Tools.description(tool) =~ "get_test_guide"
  end

  test "the condition rows take GET /orders/… with the header, and nothing else" do
    tenant = TestHelpers.create_tenant()
    [conditions, _mock, _spy] = json_examples()

    assert {:ok, created} =
             create_test(tenant, %{type: "mock", status_code: 204, conditions: conditions})

    refute Map.has_key?(created, :warning)
    TestMatcher.invalidate_for_tenant(tenant.id)

    staging = %{"x-env" => "staging"}
    assert %{id: id} = match(tenant, request(tenant, "GET", "/orders/7", staging))
    assert id == created.id
    refute match(tenant, request(tenant, "GET", "/orders/7"))
    refute match(tenant, request(tenant, "POST", "/orders/7", staging))
    refute match(tenant, request(tenant, "GET", "/customers/7", staging))
  end

  test "the mock answers GET /orders/42 with its JSON, and the script any order" do
    tenant = TestHelpers.create_tenant()
    [_conditions, mock, _spy] = json_examples()
    args = Map.new(mock, fn {key, value} -> {String.to_existing_atom(key), value} end)

    assert {:ok, _} = create_test(tenant, args)
    TestMatcher.invalidate_for_tenant(tenant.id)

    test = match(tenant, request(tenant, "GET", "/orders/42"))
    refute match(tenant, request(tenant, "POST", "/orders/42"))

    get = request(tenant, "GET", "/orders/42")
    assert {:ok, response} = TestExecutor.execute_mock(test, get, tenant.id)
    assert response.status_code == 200
    assert Jason.decode!(response.body) == %{"id" => 42, "status" => "open"}

    # The script, on the same mock, answers with the id in the path.
    [script] = blocks("lua")
    scripted = %{test | response_script: script}
    seven = request(tenant, "GET", "/orders/7")
    assert {:ok, response} = TestExecutor.execute_mock(scripted, seven, tenant.id)
    assert response.status_code == 200
    assert Jason.decode!(response.body) == %{"id" => 7, "status" => "open"}
  end

  test "the spy's assertions pass on an open order in JSON and fail on an error" do
    tenant = TestHelpers.create_tenant()
    [_conditions, _mock, assertions] = json_examples()
    spy = %{id: Ecto.UUID.generate(), name: "brief", assertions: assertions, environment_id: nil}
    get = request(tenant, "GET", "/orders/42")

    evaluate = fn status, type, body ->
      response = %{status: status, headers: %{"content-type" => type}, body: body}

      spy
      |> TestExecutor.evaluate_assertions_post_response(get, response, 20_000, tenant.id)
      |> elem(0)
    end

    assert evaluate.(200, "application/json", ~s({"id": 42, "status": "open"})) == :success
    assert evaluate.(500, "application/json", ~s({"status": "open"})) == :failure
    assert evaluate.(200, "text/plain", ~s({"status": "open"})) == :failure
    assert evaluate.(200, "application/json", ~s({"status": "closed"})) == :failure
  end
end
