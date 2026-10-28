defmodule AlterneraProxy.Testing.CompiledMockSpyCombinationTest do
  @moduledoc """
  `TestsRuntime.execute_match/3` asks the compiled mock module, then the
  compiled spy module, and folds the two answers into one. `TestMatcher`
  caches a `{:error, :no_host_tests}` answer as "this host has no tests",
  so every later request for the host is a no-match without asking either
  module again.

  The fold used to pass a spy's `:no_host_tests` straight through after the
  mock module had answered `:no_match` — the mock module HAS tests for the
  host, this request just missed them. The host was cached as empty and its
  mocks stopped matching until a test write invalidated the tenant.

  Every mock × spy combination is driven here through real compiled, stored
  and activated modules, one row of the table in `execute_match/3`'s doc
  per test.
  """

  # async: false — compiles, stores and activates mock and spy modules in the shared
  # TestsRuntime process and reads the node-wide :test_no_match_cache.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{
    Test,
    TestExecutor,
    TestMatcher,
    TestsCompiler,
    TestsRuntime,
    TestsStorage
  }

  @host "api.example.com"

  @mock_version 1
  @spy_version 2

  setup do
    tenant = create_tenant(%{name: "MockSpyCombo #{System.unique_integer([:positive])}"})
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)
    {:ok, tenant: tenant}
  end

  # The matcher rebuilds the URL from these parts, so scheme/port/query_string
  # have to be present for url conditions to match.
  defp request(path, host \\ @host) do
    %{
      method: "GET",
      path: path,
      host: host,
      headers: %{},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  # A url condition pins the test to one host, which is what lets the
  # compiled module answer "no tests for this host" instead of "no match".
  defp test_for(type, url_prefix) do
    base = %{
      "id" => Ecto.UUID.generate(),
      "name" => "#{type} #{url_prefix}",
      "type" => to_string(type),
      "enabled" => true,
      "priority" => 100,
      "conditions" => [
        %{"type" => "url", "operator" => "starts_with", "pattern" => url_prefix}
      ]
    }

    case type do
      :mock -> Map.merge(base, %{"status_code" => 200, "response_text_body" => "ok"})
      :spy -> Map.put(base, "assertions", %{})
    end
  end

  # Compiles, stores and activates one module, the state a tenant is in after
  # "Compile" and "Activate".
  defp compile_and_activate!(tenant_id, type, tests, version) do
    {:ok, result} =
      TestsCompiler.compile_tests(tenant_id, tests, version: version, test_type: type)

    :ok =
      TestsStorage.store_bytecode(
        tenant_id,
        version,
        result.module_name,
        result.bytecode,
        nil,
        result.metadata
      )

    {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, type, version)
    :ok
  end

  # Sets one side up so that, for a request to https://api.example.com/a, it
  # answers the named outcome. Returns the side's version override (`0`
  # forces that side to fall back to interpreted) and the test id it would
  # match, if any.
  defp arrange(tenant_id, type, outcome, version) do
    case outcome do
      :ok ->
        test = test_for(type, "https://#{@host}/a")
        compile_and_activate!(tenant_id, type, [test], version)
        {nil, test["id"]}

      :no_match ->
        compile_and_activate!(tenant_id, type, [test_for(type, "https://#{@host}/zzz")], version)
        {nil, nil}

      :no_host_tests ->
        elsewhere = "https://#{type}-elsewhere.example.com/"
        compile_and_activate!(tenant_id, type, [test_for(type, elsewhere)], version)
        {nil, nil}

      :fallback ->
        # A module exists and would match, but this side is told to run
        # interpreted, which is what a raising module answers too.
        test = test_for(type, "https://#{@host}/a")
        compile_and_activate!(tenant_id, type, [test], version)
        {0, nil}

      :no_module ->
        {nil, nil}
    end
  end

  # Each side's own answer, asserted first so a row proves the combination
  # it names rather than whatever the fixtures happened to produce.
  defp side_answer(tenant_id, :mock, override),
    do: TestsRuntime.execute_mock_match(tenant_id, request("/a"), override)

  defp side_answer(tenant_id, :spy, override),
    do: TestsRuntime.execute_spy_match(tenant_id, request("/a"), override)

  defp assert_side(answer, :ok), do: assert({:ok, _, _} = answer)
  defp assert_side(answer, :no_match), do: assert(answer == {:error, :no_match})
  defp assert_side(answer, :no_host_tests), do: assert(answer == {:error, :no_host_tests})
  defp assert_side(answer, :fallback), do: assert(answer == {:fallback, :interpreted})
  defp assert_side(answer, :no_module), do: assert(answer == {:fallback, :interpreted})

  # mock outcome, spy outcome, expected combined answer. Mirrors the table in
  # `TestsRuntime.execute_match/3`'s doc. These fixtures store no interpreted
  # test rows, so a mock-side fallback with a matching spy finds no
  # interpreted mock to serve instead of the spy and serves it; the
  # "mock-side fallback" describe below covers that lookup.
  @rows [
    {:ok, :ok, :mock},
    {:ok, :no_match, :mock},
    {:ok, :no_host_tests, :mock},
    {:ok, :fallback, :mock},
    {:ok, :no_module, :mock},
    {:no_match, :ok, :spy},
    {:no_match, :no_match, :no_match},
    {:no_match, :no_host_tests, :no_match},
    {:no_match, :fallback, :fallback},
    {:no_match, :no_module, :fallback},
    {:no_host_tests, :ok, :spy},
    {:no_host_tests, :no_match, :no_match},
    {:no_host_tests, :no_host_tests, :no_host_tests},
    {:no_host_tests, :fallback, :fallback},
    {:no_host_tests, :no_module, :fallback},
    {:fallback, :ok, :spy},
    {:fallback, :no_match, :fallback},
    {:fallback, :no_host_tests, :fallback},
    {:fallback, :fallback, :fallback},
    {:fallback, :no_module, :fallback},
    {:no_module, :ok, :spy},
    {:no_module, :no_match, :fallback},
    {:no_module, :no_host_tests, :fallback},
    {:no_module, :fallback, :fallback},
    {:no_module, :no_module, :fallback}
  ]

  defp cached_hosts(tenant_id) do
    case :ets.info(:test_no_match_cache) do
      :undefined ->
        []

      _ ->
        :ets.select(:test_no_match_cache, [
          {{{:"$1", :"$2", :_}, :_}, [{:==, :"$1", tenant_id}], [:"$2"]}
        ])
    end
  end

  describe "execute_match/3 combinations" do
    for {mock_outcome, spy_outcome, expected} <- @rows do
      @mock_outcome mock_outcome
      @spy_outcome spy_outcome
      @expected expected

      test "mock #{mock_outcome} × spy #{spy_outcome} => #{expected}", %{tenant: tenant} do
        {mock_override, mock_id} = arrange(tenant.id, :mock, @mock_outcome, @mock_version)
        {spy_override, spy_id} = arrange(tenant.id, :spy, @spy_outcome, @spy_version)

        assert_side(side_answer(tenant.id, :mock, mock_override), @mock_outcome)
        assert_side(side_answer(tenant.id, :spy, spy_override), @spy_outcome)

        overrides =
          if mock_override || spy_override,
            do: %{mock: mock_override, spy: spy_override},
            else: nil

        result = TestsRuntime.execute_match(tenant.id, request("/a"), overrides)

        case @expected do
          :mock ->
            assert {:ok, %{id: ^mock_id}, %{test_type: :mock}} = result

          :spy ->
            assert {:ok, %{id: ^spy_id}, %{test_type: :spy}} = result

          :no_match ->
            assert result == {:error, :no_match}

          :no_host_tests ->
            assert result == {:error, :no_host_tests}

          :fallback ->
            assert result == {:fallback, :interpreted}
        end
      end
    end
  end

  describe "mock-side fallback with a matching compiled spy" do
    # An enabled interpreted mock row, the kind the interpreted scan reads.
    defp create_interpreted_mock!(tenant_id, url_prefix, priority) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant_id,
          name: "interpreted mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: priority,
          status_code: 200,
          conditions: %{
            "0" => %{"type" => "url", "operator" => "starts_with", "pattern" => url_prefix}
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant_id)
    end

    defp compiled_spy!(tenant_id, priority) do
      spy = Map.put(test_for(:spy, "https://#{@host}/a"), "priority", priority)
      compile_and_activate!(tenant_id, :spy, [spy], @spy_version)
      spy["id"]
    end

    # The two ways the mock side falls back: no active mock module, and a
    # proxy user pinned to mock version 0 while a mock module is active.
    defp mock_side_fallback(tenant_id, :no_module), do: {tenant_id, nil}

    defp mock_side_fallback(tenant_id, :pinned_to_zero) do
      compile_and_activate!(
        tenant_id,
        :mock,
        [test_for(:mock, "https://#{@host}/zzz")],
        @mock_version
      )

      {tenant_id, %{mock: 0, spy: nil}}
    end

    for how <- [:no_module, :pinned_to_zero] do
      @how how

      test "#{how}: an interpreted mock is served instead of the spy", %{tenant: tenant} do
        {tenant_id, overrides} = mock_side_fallback(tenant.id, @how)
        _spy_id = compiled_spy!(tenant_id, 100)
        mock = create_interpreted_mock!(tenant_id, "https://#{@host}/a", 10)
        mock_id = mock.id

        assert {:ok, %{id: ^mock_id}, %{test_type: :mock, match_type: :conditions}} =
                 TestsRuntime.execute_match(tenant_id, request("/a"), overrides)
      end

      test "#{how}: the interpreted mock is served over a spy of higher priority",
           %{tenant: tenant} do
        {tenant_id, overrides} = mock_side_fallback(tenant.id, @how)
        _spy_id = compiled_spy!(tenant_id, 10)
        mock = create_interpreted_mock!(tenant_id, "https://#{@host}/a", 100)
        mock_id = mock.id

        assert {:ok, %{id: ^mock_id}, %{test_type: :mock}} =
                 TestsRuntime.execute_match(tenant_id, request("/a"), overrides)
      end

      test "#{how}: the spy is served when no interpreted mock matches", %{tenant: tenant} do
        {tenant_id, overrides} = mock_side_fallback(tenant.id, @how)
        spy_id = compiled_spy!(tenant_id, 100)
        _mock = create_interpreted_mock!(tenant_id, "https://#{@host}/zzz", 10)

        assert {:ok, %{id: ^spy_id}, %{test_type: :spy}} =
                 TestsRuntime.execute_match(tenant_id, request("/a"), overrides)
      end
    end

    test "through TestMatcher the mock is served and nothing is cached",
         %{tenant: tenant} do
      _spy_id = compiled_spy!(tenant.id, 100)
      mock = create_interpreted_mock!(tenant.id, "https://#{@host}/a", 10)
      mock_id = mock.id

      assert {:ok, %{id: ^mock_id}, %{test_type: :mock}} =
               TestMatcher.find_matching_test(request("/a"), tenant.id)

      assert cached_hosts(tenant.id) == []
    end
  end

  describe "no-match cache through TestMatcher" do
    test "a missed mock path does not cache the host as empty when the spies are elsewhere",
         %{tenant: tenant} do
      mock = test_for(:mock, "https://#{@host}/a")
      compile_and_activate!(tenant.id, :mock, [mock], @mock_version)

      compile_and_activate!(
        tenant.id,
        :spy,
        [test_for(:spy, "https://other.example.com/")],
        @spy_version
      )

      assert {:error, :no_match} = TestMatcher.find_matching_test(request("/b"), tenant.id)

      refute @host in cached_hosts(tenant.id),
             "#{@host} was cached as having no tests, though its mock module has one"

      mock_id = mock["id"]

      assert {:ok, %{id: ^mock_id}, _} = TestMatcher.find_matching_test(request("/a"), tenant.id)
    end

    test "a host neither module knows answers :no_host_tests", %{tenant: tenant} do
      compile_and_activate!(
        tenant.id,
        :mock,
        [test_for(:mock, "https://#{@host}/a")],
        @mock_version
      )

      compile_and_activate!(
        tenant.id,
        :spy,
        [test_for(:spy, "https://other.example.com/")],
        @spy_version
      )

      assert {{:error, :no_match}, :no_host_tests} =
               TestMatcher.find_matching_test_with_mode(
                 request("/a", "nobody.example.com"),
                 tenant.id
               )

      # Cached only when the tenant's enabled tests' host index has
      # pattern-tier or any-host entries; this tenant's has none.
      assert cached_hosts(tenant.id) == []
    end
  end

  # A mock answers whenever one matches; the spy that watches its answer is
  # looked up on its own, among the spies alone.
  describe "the spy watching a mock's answer" do
    test "compiled: a spy of higher priority than the mock watches, the mock answers",
         %{tenant: tenant} do
      mock = test_for(:mock, "https://#{@host}/a")
      spy = Map.put(test_for(:spy, "https://#{@host}/a"), "priority", 10)
      compile_and_activate!(tenant.id, :mock, [mock], @mock_version)
      compile_and_activate!(tenant.id, :spy, [spy], @spy_version)
      mock_id = mock["id"]
      spy_id = spy["id"]

      assert {:ok, %{id: ^mock_id}, %{test_type: :mock}} =
               TestMatcher.find_matching_test(request("/a"), tenant.id)

      assert {:ok, %{id: ^spy_id}, %{test_type: :spy}} =
               TestMatcher.find_matching_spy(request("/a"), tenant.id)
    end

    test "interpreted: a spy of higher priority than the mock watches, the mock answers",
         %{tenant: tenant} do
      mock = create_interpreted_mock!(tenant.id, "https://#{@host}/a", 100)
      spy = create_interpreted_spy!(tenant.id, "https://#{@host}/a", 10)
      {mock_id, spy_id} = {mock.id, spy.id}

      assert {:ok, %{id: ^mock_id}, _} = TestMatcher.find_matching_test(request("/a"), tenant.id)
      assert {:ok, %{id: ^spy_id}, _} = TestMatcher.find_matching_spy(request("/a"), tenant.id)

      assert {:spy_and_continue, %{test_id: ^spy_id, evaluation_mode: _}} =
               TestExecutor.watching_spy(request("/a"), tenant.id)
    end

    test "a host with mocks and no spies is a miss, and is not cached as empty",
         %{tenant: tenant} do
      compile_and_activate!(
        tenant.id,
        :mock,
        [test_for(:mock, "https://#{@host}/a")],
        @mock_version
      )

      compile_and_activate!(
        tenant.id,
        :spy,
        [test_for(:spy, "https://other.example.com/")],
        @spy_version
      )

      assert {:error, :no_match} = TestMatcher.find_matching_spy(request("/a"), tenant.id)
      assert TestExecutor.watching_spy(request("/a"), tenant.id) == nil
      assert cached_hosts(tenant.id) == []
      assert {:ok, _mock, _} = TestMatcher.find_matching_test(request("/a"), tenant.id)
    end

    defp create_interpreted_spy!(tenant_id, url_prefix, priority) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant_id,
          name: "interpreted spy #{System.unique_integer([:positive])}",
          type: :spy,
          enabled: true,
          priority: priority,
          status_code: 200,
          assertions: %{},
          conditions: %{
            "0" => %{"type" => "url", "operator" => "starts_with", "pattern" => url_prefix}
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant_id)
    end
  end
end
