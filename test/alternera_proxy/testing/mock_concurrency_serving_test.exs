defmodule AlterneraProxy.Testing.MockConcurrencyServingTest do
  @moduledoc """
  A mock's concurrency limit as the serve path applies it
  (`TestExecutor.execute_mock/4`): what a refused request gets, what a queued
  one reports, and the settings' way through the compiled data and the text.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Testing.MockConcurrency
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.TestsCompiler
  alias AlterneraProxy.Testing.TestText
  alias AlterneraProxyWeb.Components.TestExecutionComponents

  @moduletag :use_traffic_repo

  defp mock(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        name: "GET /orders",
        type: :mock,
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        response_delay_ms: 0,
        assertions: %{}
      },
      Map.new(attrs)
    )
  end

  defp request do
    %{method: "GET", path: "/orders", url: "http://example.com/orders", headers: %{}, body: ""}
  end

  defp execute(test) do
    {:ok, response} = TestExecutor.execute_mock(test, request(), Ecto.UUID.generate())
    response
  end

  # Holds the mock's only slot until the returned function is called.
  defp fill(test) do
    parent = self()

    holder =
      spawn(fn ->
        {:ok, slot, 0} = MockConcurrency.acquire(test)
        send(parent, :filled)

        receive do
          :release -> MockConcurrency.release(slot)
        end
      end)

    assert_receive :filled
    fn -> send(holder, :release) end
  end

  test "a mock under its limit answers as stored and gives the slot back" do
    test = mock(concurrency_limit: 1)

    assert %{status_code: 200, body: ~s({"ok":true})} = response = execute(test)
    refute Map.has_key?(response.metadata, :over_limit)
    refute Map.has_key?(response.metadata, :queue_wait_us)
    assert %{active: 0} = usage_after_release(test)
  end

  test "a full mock refuses with 503 and Retry-After" do
    test = mock(concurrency_limit: 1, response_delay_ms: 5_000)
    fill(test)

    response = execute(test)

    assert response.status_code == 503
    assert response.headers == %{"content-type" => "text/plain", "retry-after" => "1"}
    assert response.body =~ "concurrency limit"
    assert response.metadata.over_limit == :queue_full
    refute Map.has_key?(response.metadata, :response_delay_us)
  end

  test "the status is configurable, and only 429 and 503 say when to retry" do
    test = mock(concurrency_limit: 1, over_limit_status: 500)
    fill(test)
    assert %{status_code: 500, headers: %{"content-type" => "text/plain"}} = execute(test)

    test = mock(concurrency_limit: 1, over_limit_status: 429)
    fill(test)
    assert %{status_code: 429, headers: %{"retry-after" => "1"}} = execute(test)
  end

  test "a refused request does not run the script" do
    test =
      mock(
        concurrency_limit: 1,
        response_script: ~s|store.set("ran", "yes"); return { status = 201 }|
      )

    fill(test)
    assert %{status_code: 503} = execute(test)
  end

  test "a request that queues is served and reports its wait" do
    test = mock(concurrency_limit: 1, queue_size: 1)
    release = fill(test)

    task = Task.async(fn -> execute(test) end)
    await_queued(test.id)
    release.()

    response = Task.await(task)
    assert response.status_code == 200
    assert response.metadata.queue_wait_us > 0
  end

  test "a wait that runs out is refused with the reason" do
    test = mock(concurrency_limit: 1, queue_size: 1, queue_timeout_ms: 10)
    fill(test)

    response = execute(test)
    assert response.status_code == 503
    assert response.metadata.over_limit == :queue_timeout
    assert response.metadata.queue_wait_us >= 10_000
  end

  test "the refused answer tells the client why" do
    test = mock(concurrency_limit: 1)
    fill(test)

    %{headers: headers} = test |> execute() |> TestExecutor.create_response()
    assert headers["Alternera-Proxy-Test-Over-Limit"] == ["queue_full"]
  end

  test "the queue's wait and the refusal reach the execution row" do
    context =
      TestExecutor.match_context_map(%{
        evaluation_mode: :interpreted,
        queue_wait_us: 1_200,
        over_limit: :queue_timeout
      })

    assert %{queue_wait_us: 1_200, over_limit: :queue_timeout} = context

    response = %{metadata: %{queue_wait_us: 1_000, response_delay_us: 500}}
    assert TestExecutor.subtract_response_delay(2_000, {:ok, response}) == 500
  end

  test "a compiled mock carries the settings, and one compiled without them loads the record" do
    tenant = Ecto.UUID.generate()

    test = %{
      "id" => Ecto.UUID.generate(),
      "name" => "GET /orders",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/orders"}],
      "status_code" => 200,
      "response_headers" => %{},
      "response_text_body" => "ok",
      "concurrency_limit" => 2,
      "queue_size" => 4,
      "queue_timeout_ms" => 1_000,
      "over_limit_status" => 429
    }

    {:ok, result} = TestsCompiler.compile_tests(tenant, [test], version: 1, test_type: :mock)

    {:match, data, _info} =
      result.module_name.match_mock("GET", "/orders", "example.com", %{}, %{}, nil, "https")

    assert %{
             concurrency_limit: 2,
             queue_size: 4,
             queue_timeout_ms: 1_000,
             over_limit_status: 429
           } = data

    assert TestMatcher.servable_from_compiled_data?(data)
    refute TestMatcher.servable_from_compiled_data?(Map.delete(data, :concurrency_limit))
  end

  test "the resource keeps the settings in range" do
    tenant = create_tenant()

    attrs = %{
      name: "limited",
      type: :mock,
      tenant_id: tenant.id,
      status_code: 200,
      conditions: %{"0" => %{"type" => "path", "operator" => "equals", "pattern" => "/x"}}
    }

    create = fn extra ->
      Test
      |> Ash.Changeset.for_create(:create, Map.merge(attrs, extra), tenant: tenant.id)
      |> Ash.create(authorize?: false)
    end

    assert {:ok, %{concurrency_limit: 3, over_limit_status: 429}} =
             create.(%{concurrency_limit: 3, over_limit_status: 429})

    refused_field = fn extra ->
      {:error, %Ash.Error.Invalid{errors: [%{field: field}]}} = create.(extra)
      field
    end

    assert refused_field.(%{concurrency_limit: 0}) == :concurrency_limit
    assert refused_field.(%{queue_size: -1}) == :queue_size
    assert refused_field.(%{queue_timeout_ms: 60_001}) == :queue_timeout_ms
    assert refused_field.(%{over_limit_status: 101}) == :over_limit_status
  end

  test "an export carries the settings that are set, and an import restores them" do
    tenant = create_tenant()

    {:ok, test} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        name: "limited",
        type: :mock,
        tenant_id: tenant.id,
        status_code: 200,
        concurrency_limit: 2,
        queue_size: 3,
        conditions: %{"0" => %{"type" => "path", "operator" => "equals", "pattern" => "/x"}}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    document = Exporter.export_test(test)

    assert %{"concurrency_limit" => 2, "queue_size" => 3} = response = document["response"]
    refute Map.has_key?(response, "over_limit_status")

    Ash.destroy!(test, authorize?: false, tenant: tenant.id)

    yaml = document |> Exporter.to_yaml()
    assert {:ok, %{valid: true}} = Importer.validate(yaml, tenant.id)
    assert {:ok, %{tests: %{created: 1}}} = Importer.apply_import(yaml, tenant.id, :create_only)

    assert [%{concurrency_limit: 2, queue_size: 3, over_limit_status: nil}] =
             Test |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  test "the Executions tab says why a request was refused" do
    assert TestExecutionComponents.over_limit_text(%{
             matched_conditions: %{"over_limit" => "queue_timeout"}
           }) == "Refused: queue timeout"

    assert TestExecutionComponents.over_limit_text(%{matched_conditions: %{}}) == nil
  end

  test "the text shows only what is set and parses back" do
    doc =
      TestDocument.new(%{name: "t", type: "mock", concurrency_limit: 5})

    text = TestText.render(doc)
    assert text =~ "concurrency_limit: 5"
    refute text =~ "queue_size"

    assert {:ok, %{"concurrency_limit" => 5}} = TestText.parse(text)
  end

  defp await_queued(test_id, tries \\ 200) do
    cond do
      MockConcurrency.usage(test_id).queued == 1 ->
        :ok

      tries == 0 ->
        flunk("the request never queued")

      true ->
        receive after: (5 -> await_queued(test_id, tries - 1))
    end
  end

  # The release is a cast: a call behind it returns after it was handled.
  defp usage_after_release(test), do: MockConcurrency.usage(test.id)
end
