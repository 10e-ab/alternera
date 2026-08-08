defmodule ReactiveProxy.Testing.TestsCompilerTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.RulesCompiler
  alias ReactiveProxy.Testing.TestsCompiler

  @tenant_id "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

  # Longer than inspect/2's default printable_limit (4096). Bodies and values of
  # this size used to be truncated to `"..." <> ...` in the generated source,
  # which is invalid Elixir and failed the whole tenant compile.
  @long_string String.duplicate("x", 5_000)

  defp mock_test(attrs) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "test mock",
        "type" => "mock",
        "enabled" => true,
        "priority" => 100,
        # A test without conditions never matches (interpreted parity), so
        # fixtures that assert a match need at least one condition.
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/"}],
        "status_code" => 200,
        "response_headers" => %{},
        "response_text_body" => "ok"
      },
      attrs
    )
  end

  describe "compile_tests/3 with long strings" do
    test "mock with response body longer than inspect's printable_limit compiles" do
      test = mock_test(%{"response_text_body" => @long_string})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 1, test_type: :mock)

      refute result.source =~ "<> ..."

      assert {:match, data, %{match_type: :compiled}} =
               result.module_name.match_mock("GET", "/", "example.com", %{}, %{}, nil, "https")

      assert data.response_text_body == @long_string
    end

    test "spy with long assertion values compiles" do
      test = %{
        "id" => Ecto.UUID.generate(),
        "name" => "test spy",
        "type" => "spy",
        "enabled" => true,
        "priority" => 100,
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/"}],
        "assertions" => %{"body" => %{"expected" => @long_string}}
      }

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 2, test_type: :spy)

      assert {:match, data, %{match_type: :compiled}} =
               result.module_name.match_spy("GET", "/", "example.com", %{}, %{}, nil, "https")

      assert data.assertions["body"]["expected"] == @long_string
    end

    test "long values in path, header, query, and body conditions compile" do
      test =
        mock_test(%{
          "conditions" => [
            %{"type" => "path", "operator" => "starts_with", "pattern" => "/" <> @long_string},
            %{
              "type" => "header",
              "field" => "x-token",
              "operator" => "equals",
              "value" => @long_string
            },
            %{
              "type" => "query",
              "field" => "q",
              "operator" => "contains",
              "value" => @long_string
            },
            %{"type" => "request_body", "operator" => "contains", "value" => @long_string}
          ]
        })

      assert {:ok, _result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 3, test_type: :mock)
    end

    test "multiple mocks sharing host/path/method with long bodies compile via cond" do
      tests =
        for i <- 1..2 do
          mock_test(%{
            "name" => "mock #{i}",
            "priority" => i,
            "conditions" => [
              %{
                "type" => "header",
                "field" => "x-variant",
                "operator" => "contains",
                "value" => "#{i}"
              }
            ],
            "response_text_body" => @long_string <> "#{i}"
          })
        end

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, tests, version: 4, test_type: :mock)

      refute result.source =~ "<> ..."
    end

    test "compile failure reports the underlying compiler diagnostics" do
      # A regex condition with an interpolation-hostile name is fine; instead
      # force a failure by handing the generator a condition whose inspected
      # value cannot round-trip: a function reference is not a literal.
      test = mock_test(%{"response_headers" => %{"x-bad" => self()}})

      assert {:error, message} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 5, test_type: :mock)

      assert message =~ "Compilation error"
      # The captured diagnostics must be included, not just "errors have been logged"
      assert message =~ "#PID" or message =~ "syntax error" or message =~ "undefined"
    end
  end

  describe "compile_tests/3 options" do
    test "stores a trimmed version name in metadata, empty name becomes nil" do
      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [mock_test(%{})],
                 version: 10,
                 test_type: :mock,
                 name: "  release candidate  "
               )

      assert result.metadata.name == "release candidate"

      assert {:ok, unnamed} =
               TestsCompiler.compile_tests(@tenant_id, [mock_test(%{})],
                 version: 11,
                 test_type: :mock,
                 name: "   "
               )

      assert unnamed.metadata.name == nil
    end

    test "include_disabled: false leaves disabled tests out of the module" do
      tests = [
        mock_test(%{"name" => "on", "response_text_body" => "on"}),
        mock_test(%{"name" => "off", "enabled" => false, "response_text_body" => "off"})
      ]

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, tests,
                 version: 12,
                 test_type: :mock,
                 include_disabled: false
               )

      assert result.metadata.tests_count == 1
      assert [%{"name" => "on"}] = result.module_name.tests_metadata()
    end

    test "disabled tests are included by default and honor the runtime enabled state" do
      test = mock_test(%{"name" => "off", "enabled" => false})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 13, test_type: :mock)

      assert result.metadata.tests_count == 1

      # Compile-time disabled: the test is skipped at match time (it must not
      # match — and must not block other tests either).
      assert result.module_name.match_mock("GET", "/", "example.com", %{}, %{}, nil, "https") ==
               nil

      # Re-enabling via the runtime ETS state takes effect without recompiling.
      alias ReactiveProxy.Testing.TestsRuntime
      TestsRuntime.set_test_enabled(@tenant_id, test["id"], true)
      on_exit(fn -> :ets.delete(:tests_enabled_state, {@tenant_id, test["id"]}) end)

      assert {:match, %{enabled: false}, _} =
               result.module_name.match_mock("GET", "/", "example.com", %{}, %{}, nil, "https")
    end

    test "test_ids compiles only the selected tests" do
      keep = mock_test(%{"name" => "keep", "response_text_body" => "keep"})
      drop = mock_test(%{"name" => "drop", "response_text_body" => "drop"})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [keep, drop],
                 version: 14,
                 test_type: :mock,
                 test_ids: [keep["id"]]
               )

      assert result.metadata.tests_count == 1
      assert [%{"name" => "keep"}] = result.module_name.tests_metadata()
    end

    test "test_ids matching no tests of the type is an error" do
      assert {:error, message} =
               TestsCompiler.compile_tests(@tenant_id, [mock_test(%{})],
                 version: 15,
                 test_type: :mock,
                 test_ids: [Ecto.UUID.generate()]
               )

      assert message =~ "matched no mock tests"
    end
  end

  describe "RulesCompiler with long strings" do
    test "rule with long condition values compiles" do
      rule = %{
        "id" => Ecto.UUID.generate(),
        "name" => "long rule",
        "enabled" => true,
        "priority" => 100,
        "host_pattern" => "example.com",
        "conditions" => [
          %{
            "type" => "header",
            "field" => "x-token",
            "operator" => "equals",
            "value" => @long_string
          }
        ],
        "request_transformations" => [],
        "response_transformations" => []
      }

      assert {:ok, result} = RulesCompiler.compile_rules(@tenant_id, [rule], version: 1)
      refute result.source =~ "<> ..."
    end
  end
end
