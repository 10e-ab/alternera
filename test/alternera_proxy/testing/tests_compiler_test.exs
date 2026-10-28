defmodule AlterneraProxy.Testing.TestsCompilerTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Testing.ConditionEvaluator
  alias AlterneraProxy.Testing.TestsCompiler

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
      alias AlterneraProxy.Testing.TestsRuntime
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

  describe "url condition promotion (fully head-proven)" do
    defp url_mock(operator, pattern, attrs \\ %{}) do
      mock_test(
        Map.merge(
          %{"conditions" => [%{"type" => "url", "operator" => operator, "pattern" => pattern}]},
          attrs
        )
      )
    end

    defp request(overrides) do
      Map.merge(
        %{
          method: "GET",
          path: "/api/users",
          host: "example.com",
          headers: %{"host" => "example.com"},
          query_string: "a=1",
          query_params: %{"a" => "1"},
          scheme: "https",
          port: 443,
          body: nil
        },
        overrides
      )
    end

    test "equals_without_query is proven by the head, not delegated" do
      test = url_mock("equals_without_query", "https://example.com:443/api/users")

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 20, test_type: :mock)

      # The whole point: no interpreted re-evaluation left on the hot path.
      refute result.source =~ "conditions_match?"

      mod = result.module_name

      assert {:match, _, _} =
               mod.match_mock(
                 "GET",
                 "/api/users",
                 "example.com",
                 %{},
                 %{},
                 nil,
                 "https",
                 request(%{})
               )

      # Scheme and port still participate via the normalized URL.
      refute mod.match_mock(
               "GET",
               "/api/users",
               "example.com",
               %{},
               %{},
               nil,
               "http",
               request(%{scheme: "http", port: 80})
             )

      refute mod.match_mock(
               "GET",
               "/api/users",
               "example.com",
               %{},
               %{},
               nil,
               "https",
               request(%{port: 8443})
             )
    end

    test "equals compares the full normalized URL including query" do
      test = url_mock("equals", "https://example.com/api/users?a=1")

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 21, test_type: :mock)

      refute result.source =~ "conditions_match?"
      mod = result.module_name

      assert {:match, _, _} =
               mod.match_mock(
                 "GET",
                 "/api/users",
                 "example.com",
                 %{},
                 %{},
                 nil,
                 "https",
                 request(%{})
               )

      refute mod.match_mock(
               "GET",
               "/api/users",
               "example.com",
               %{},
               %{},
               nil,
               "https",
               request(%{query_string: "a=2", query_params: %{"a" => "2"}})
             )
    end

    test "starts_with is proven by a prefix match on the normalized URL" do
      test = url_mock("starts_with", "https://example.com/api")

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 22, test_type: :mock)

      refute result.source =~ "conditions_match?"
      mod = result.module_name

      assert {:match, _, _} =
               mod.match_mock(
                 "GET",
                 "/api/users",
                 "example.com",
                 %{},
                 %{},
                 nil,
                 "https",
                 request(%{})
               )

      refute mod.match_mock(
               "GET",
               "/other",
               "example.com",
               %{},
               %{},
               nil,
               "https",
               request(%{path: "/other"})
             )
    end

    test "regex and variable patterns stay delegated" do
      regex = url_mock("regex", "^https://example\\.com/.*$")
      var = url_mock("equals", "https://{{HOST}}/api")

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [regex, var],
                 version: 23,
                 test_type: :mock
               )

      assert result.source =~ "conditions_match?"
    end
  end

  describe "clause layout" do
    defp url_mock_named(name, url, attrs \\ %{}) do
      mock_test(
        Map.merge(
          %{
            "name" => name,
            "conditions" => [
              %{"type" => "url", "operator" => "equals_without_query", "pattern" => url}
            ]
          },
          attrs
        )
      )
    end

    test "test data and metadata are inlined, not held in module attributes" do
      assert {:ok, result} =
               TestsCompiler.compile_tests(
                 @tenant_id,
                 [url_mock_named("a", "https://example.com/a")],
                 version: 30,
                 test_type: :mock
               )

      refute result.source =~ "@test_data"
      refute result.source =~ "@tests_metadata"

      # Only the doc attributes remain
      attrs =
        Regex.scan(~r/^\s*@(\w+)/m, result.source) |> Enum.map(fn [_, name] -> name end)

      assert Enum.sort(Enum.uniq(attrs)) == ["doc", "moduledoc"]
    end

    test "disjoint heads emit no fallthrough machinery even with runtime toggling" do
      tests =
        for i <- 1..5 do
          url_mock_named("mock #{i}", "https://example.com/api/resource#{i}", %{
            "inserted_at" => DateTime.from_unix!(1_780_000_000 + i)
          })
        end

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, tests, version: 31, test_type: :mock)

      # Runtime toggling is on (bodies have checks) but nothing can overlap,
      # so every clause returns nil instead of scanning.
      assert result.source =~ "test_enabled?"
      refute result.source =~ "resume("
      refute result.source =~ "defp try_test("
    end

    test "identical heads share one clause with a cond" do
      tests =
        for i <- 1..3 do
          url_mock_named("dupe #{i}", "https://example.com/api/same", %{
            "inserted_at" => DateTime.from_unix!(1_780_000_000 + i)
          })
        end

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, tests, version: 32, test_type: :mock)

      # One clause for the shared head + the catch-all
      assert length(String.split(result.source, "defp do_match(")) - 1 == 2
      assert result.source =~ "cond do"
      refute result.source =~ "resume("
    end

    test "overlapping heads keep the fallthrough walk" do
      specific =
        mock_test(%{
          "name" => "specific",
          "inserted_at" => DateTime.from_unix!(1_780_000_001),
          "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}]
        })

      broad =
        mock_test(%{
          "name" => "broad",
          "inserted_at" => DateTime.from_unix!(1_780_000_002),
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [specific, broad],
                 version: 33,
                 test_type: :mock
               )

      assert result.source =~ "resume("
      assert result.source =~ "defp try_test("
    end
  end

  describe "resume fallthrough" do
    test "a runtime-disabled first test falls through to the next matching test" do
      alias AlterneraProxy.Testing.TestsRuntime

      first =
        mock_test(%{
          "name" => "first",
          "priority" => 1,
          "conditions" => [
            %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://example.com/api"
            }
          ],
          "response_text_body" => "first"
        })

      second =
        mock_test(%{
          "name" => "second",
          "priority" => 2,
          "conditions" => [
            %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://example.com/api"
            }
          ],
          "response_text_body" => "second"
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [first, second],
                 version: 24,
                 test_type: :mock
               )

      req = %{
        method: "GET",
        path: "/api",
        host: "example.com",
        headers: %{},
        query_string: "",
        query_params: %{},
        scheme: "https",
        port: 443,
        body: nil
      }

      args = ["GET", "/api", "example.com", %{}, %{}, nil, "https", req]

      assert {:match, %{name: "first"}, _} = apply(result.module_name, :match_mock, args)

      # Disable the first test at runtime: the head still matches, the body
      # check fails, and the scan must resume with the second test.
      TestsRuntime.set_test_enabled(@tenant_id, first["id"], false)
      on_exit(fn -> :ets.delete(:tests_enabled_state, {@tenant_id, first["id"]}) end)

      assert {:match, %{name: "second"}, _} = apply(result.module_name, :match_mock, args)
    end
  end

  describe "compile_tests/3 runtime_toggling: false (static mode)" do
    test "omits the enabled check and disabled tests; toggles have no effect" do
      alias AlterneraProxy.Testing.TestsRuntime

      enabled =
        mock_test(%{
          "name" => "on",
          "conditions" => [
            %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://example.com/api"
            }
          ]
        })

      disabled = mock_test(%{"name" => "off", "enabled" => false})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [enabled, disabled],
                 version: 25,
                 test_type: :mock,
                 runtime_toggling: false,
                 # Explicit include_disabled: true must not override static mode
                 include_disabled: true
               )

      assert result.metadata.runtime_toggling == false
      assert result.metadata.include_disabled == false
      assert result.metadata.tests_count == 1
      assert [%{"name" => "on"}] = result.module_name.tests_metadata()

      # Pure pattern matching: no runtime enabled check, no delegation, no
      # cold resume path in the generated module at all.
      refute result.source =~ "test_enabled?"
      refute result.source =~ "conditions_match?"
      refute result.source =~ "resume("

      req = %{
        method: "GET",
        path: "/api",
        host: "example.com",
        headers: %{},
        query_string: "",
        query_params: %{},
        scheme: "https",
        port: 443,
        body: nil
      }

      args = ["GET", "/api", "example.com", %{}, %{}, nil, "https", req]

      assert {:match, %{name: "on"}, _} = apply(result.module_name, :match_mock, args)

      # A runtime disable is ignored by a static module (warned about in the UI).
      TestsRuntime.set_test_enabled(@tenant_id, enabled["id"], false)
      on_exit(fn -> :ets.delete(:tests_enabled_state, {@tenant_id, enabled["id"]}) end)

      assert {:match, %{name: "on"}, _} = apply(result.module_name, :match_mock, args)
    end

    test "runtime toggling is on by default and recorded in metadata" do
      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [mock_test(%{})],
                 version: 26,
                 test_type: :mock
               )

      assert result.metadata.runtime_toggling == true
      assert result.source =~ "test_enabled?"
    end
  end

  describe "duplicate condition detection" do
    defp url_conditions(seq) do
      [
        %{"type" => "url", "operator" => "equals", "pattern" => "https://example.com/api/x"},
        %{"type" => "header", "field" => "alternera-proxy-test-seq", "value" => seq}
      ]
    end

    test "identical condition sets are grouped in interpreted order" do
      older =
        mock_test(%{
          "name" => "older",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~U[2026-01-01 00:00:00.000000Z]
        })

      newer =
        mock_test(%{
          "name" => "newer",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~U[2026-02-01 00:00:00.000000Z]
        })

      unrelated = mock_test(%{"name" => "unrelated", "conditions" => url_conditions("6")})

      assert [[%{name: "older"}, %{name: "newer"}]] =
               TestsCompiler.duplicate_condition_groups([newer, unrelated, older])
    end

    test "normalization equates aliased and default forms" do
      # single method vs list, header field casing, string vs integer port,
      # missing operator vs explicit default operator
      a =
        mock_test(%{
          "name" => "a",
          "conditions" => [
            %{"type" => "method", "value" => "get"},
            %{"type" => "header", "field" => "X-Token", "operator" => "equals", "value" => "s"},
            %{"type" => "port", "value" => 443},
            %{"type" => "path", "pattern" => "/x"}
          ]
        })

      b =
        mock_test(%{
          "name" => "b",
          "conditions" => [
            %{"type" => "method", "value" => ["GET"]},
            %{"type" => "header", "name" => "x-token", "value" => "s"},
            %{"type" => "port", "value" => "443"},
            %{"type" => "path", "operator" => "equals", "value" => "/x"}
          ]
        })

      assert [[_, _]] = TestsCompiler.duplicate_condition_groups([a, b])
    end

    test "different conditions and empty-condition tests are not grouped" do
      a = mock_test(%{"conditions" => url_conditions("1")})
      b = mock_test(%{"conditions" => url_conditions("2")})
      no_conditions_1 = mock_test(%{"conditions" => %{}})
      no_conditions_2 = mock_test(%{"conditions" => []})

      assert TestsCompiler.duplicate_condition_groups([a, b, no_conditions_1, no_conditions_2]) ==
               []
    end

    test "disabled conditions are ignored when fingerprinting" do
      plain = mock_test(%{"conditions" => url_conditions("5")})

      with_disabled_extra =
        mock_test(%{
          "conditions" =>
            url_conditions("5") ++
              [%{"type" => "client_ip", "value" => "1.2.3.4", "enabled" => false}]
        })

      assert [[_, _]] = TestsCompiler.duplicate_condition_groups([plain, with_disabled_extra])
    end

    test "compile result metadata carries duplicate warnings" do
      winner =
        mock_test(%{
          "name" => "winner",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~U[2026-01-01 00:00:00.000000Z]
        })

      shadowed =
        mock_test(%{
          "name" => "shadowed",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~U[2026-02-01 00:00:00.000000Z]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [shadowed, winner],
                 version: 20,
                 test_type: :mock
               )

      assert [warning] = result.metadata.duplicate_warnings
      assert warning.test_id == shadowed["id"]
      assert warning.test_name == "shadowed"
      assert warning.shadowed_by_id == winner["id"]
      assert warning.shadowed_by_name == "winner"
    end

    test "compile result has no warnings for distinct tests" do
      a = mock_test(%{"conditions" => url_conditions("1")})
      b = mock_test(%{"conditions" => url_conditions("2")})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [a, b], version: 21, test_type: :mock)

      assert result.metadata.duplicate_warnings == []
    end

    test "a disabled earlier test does not shadow an enabled later one" do
      disabled_winner =
        mock_test(%{
          "name" => "disabled first",
          "priority" => 1,
          "enabled" => false,
          "conditions" => url_conditions("5")
        })

      enabled_later =
        mock_test(%{
          "name" => "enabled second",
          "priority" => 2,
          "conditions" => url_conditions("5")
        })

      # The disabled test is skipped at match time, so the enabled one really
      # serves — no false "unreachable" warning.
      assert TestsCompiler.duplicate_condition_groups([disabled_winner, enabled_later]) == []
    end

    test "disabled duplicates are not reported as shadowed" do
      enabled = mock_test(%{"name" => "enabled", "conditions" => url_conditions("5")})

      disabled =
        mock_test(%{
          "name" => "disabled",
          "enabled" => false,
          "conditions" => url_conditions("5")
        })

      assert TestsCompiler.duplicate_condition_groups([enabled, disabled]) == []
    end

    test "only the enabled members of a mixed group are grouped" do
      disabled_first =
        mock_test(%{
          "name" => "disabled first",
          "priority" => 1,
          "enabled" => false,
          "conditions" => url_conditions("5")
        })

      enabled_winner =
        mock_test(%{"name" => "winner", "priority" => 2, "conditions" => url_conditions("5")})

      enabled_shadowed =
        mock_test(%{"name" => "shadowed", "priority" => 3, "conditions" => url_conditions("5")})

      assert [[%{name: "winner"}, %{name: "shadowed"}]] =
               TestsCompiler.duplicate_condition_groups([
                 enabled_shadowed,
                 disabled_first,
                 enabled_winner
               ])
    end

    test "DateTime and NaiveDateTime timestamps order on a common scale" do
      naive_newer =
        mock_test(%{
          "name" => "naive newer",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~N[2026-03-01 00:00:00.000000]
        })

      utc_older =
        mock_test(%{
          "name" => "utc older",
          "conditions" => url_conditions("5"),
          "inserted_at" => ~U[2026-01-01 00:00:00.000000Z]
        })

      # The DateTime test is older and must win the tie-break even though the
      # other test's timestamp is a NaiveDateTime.
      assert [[%{name: "utc older"}, %{name: "naive newer"}]] =
               TestsCompiler.duplicate_condition_groups([naive_newer, utc_older])
    end

    test "works with struct-like atom-key tests (compile modal input)" do
      make = fn name ->
        %{
          id: Ecto.UUID.generate(),
          name: name,
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "0" => %{"type" => "url", "operator" => "equals", "pattern" => "https://e.com/x"}
          }
        }
      end

      assert [[_, _]] = TestsCompiler.duplicate_condition_groups([make.("a"), make.("b")])
    end
  end

  describe "editor-shaped host and path conditions" do
    # `build_condition_for_type/3` in the editor writes host and path as
    # `"matches"` + `"pattern"`. Neither is head-bakeable, so both go through
    # ConditionEvaluator at runtime — compiled and interpreted must agree.
    test "a wildcard host and path match in compiled mode as they do interpreted" do
      conditions = [
        %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"},
        %{"type" => "path", "operator" => "matches", "pattern" => "/api/v1/*"}
      ]

      test = mock_test(%{"conditions" => conditions})

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 1, test_type: :mock)

      mod = result.module_name

      assert {:match, _data, %{match_type: :compiled}} =
               mod.match_mock("GET", "/api/v1/users", "api.example.com", %{}, %{}, nil, "https")

      refute mod.match_mock("GET", "/api/v1/users", "api.other.test", %{}, %{}, nil, "https")
      refute mod.match_mock("GET", "/v2/users", "api.example.com", %{}, %{}, nil, "https")

      request = %{method: "GET", path: "/api/v1/users", host: "api.example.com", headers: %{}}
      assert ConditionEvaluator.conditions_match?(conditions, request)

      refute ConditionEvaluator.conditions_match?(
               conditions,
               %{request | host: "api.other.test"}
             )
    end

    test "two editor-shaped host conditions with different hosts are not duplicates" do
      # The fingerprint used to read only "value", so every editor host
      # condition looked like {:host, "matches", ""} and unrelated tests were
      # grouped as identical.
      a =
        mock_test(%{
          "conditions" => [
            %{"type" => "host", "operator" => "matches", "pattern" => "a.example.com"}
          ]
        })

      b =
        mock_test(%{
          "conditions" => [
            %{"type" => "host", "operator" => "matches", "pattern" => "b.example.com"}
          ]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [a, b], version: 1, test_type: :mock)

      mod = result.module_name

      assert {:match, data, _} =
               mod.match_mock("GET", "/", "b.example.com", %{}, %{}, nil, "https")

      assert data.id == b["id"]
      refute mod.match_mock("GET", "/", "c.example.com", %{}, %{}, nil, "https")
    end
  end

  # contracts/matching.md §3 + §6: after switching to `Matching.heads/3` the
  # tests compiler bakes at least what it baked before — method exact, path
  # equals, host exact, header equals, query equals, and url promotion — so a
  # test made only of those leaves nothing for the interpreted evaluator.
  describe "heads/3 bakes today's facts" do
    alias AlterneraProxy.Testing.TestsRuntime

    defp baked_request(overrides \\ %{}) do
      Map.merge(
        %{
          method: "GET",
          path: "/api/users",
          host: "example.com",
          headers: %{"host" => "example.com", "X-Token" => "secret"},
          query_string: "a=1",
          query_params: %{"a" => "1"},
          scheme: "https",
          port: 443,
          body: nil
        },
        overrides
      )
    end

    defp compiled_id(mod, request) do
      case TestsRuntime.match_against_module(mod, :mock, @tenant_id, request) do
        {:ok, data, _info} -> data.id
        {:error, :no_match} -> nil
        {:error, :no_host_tests} -> nil
        {:fallback, :interpreted} -> flunk("compiled module raised and fell back to interpreted")
      end
    end

    test "method, path, host, header and query are proven by the head" do
      test =
        mock_test(%{
          "conditions" => [
            %{"type" => "method", "value" => "get"},
            %{"type" => "host", "operator" => "equals", "value" => "example.com"},
            %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
            %{
              "type" => "header",
              "field" => "X-Token",
              "operator" => "equals",
              "value" => "secret"
            },
            %{"type" => "query", "field" => "a", "operator" => "equals", "value" => "1"}
          ]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 90, test_type: :mock)

      refute result.source =~ "conditions_match?"

      mod = result.module_name
      assert compiled_id(mod, baked_request()) == test["id"]

      # Each baked fact still rejects on its own.
      for miss <- [
            %{method: "POST"},
            %{host: "other.org", headers: %{"host" => "other.org", "X-Token" => "secret"}},
            %{path: "/api/other"},
            %{headers: %{"host" => "example.com", "X-Token" => "wrong"}},
            %{query_string: "a=2", query_params: %{"a" => "2"}}
          ] do
        assert compiled_id(mod, baked_request(miss)) == nil,
               "expected no match for #{inspect(miss)}"
      end
    end

    test "url equals_without_query is still promoted" do
      test =
        mock_test(%{
          "conditions" => [
            %{
              "type" => "url",
              "operator" => "equals_without_query",
              "pattern" => "https://example.com/api/users"
            }
          ]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 91, test_type: :mock)

      refute result.source =~ "conditions_match?"
      assert compiled_id(result.module_name, baked_request()) == test["id"]
      assert compiled_id(result.module_name, baked_request(%{path: "/other"})) == nil
    end

    # §3: the head now bakes what the shared rules allow — a path without its
    # leading slash, a host in any case and the `headers` spelling — so those
    # leave the body too.
    test "the shared rules bake slash-free paths, upper-case hosts and headers" do
      test =
        mock_test(%{
          "conditions" => [
            %{"type" => "host", "operator" => "equals", "value" => "EXAMPLE.com"},
            %{"type" => "path", "operator" => "starts_with", "pattern" => "api"},
            %{
              "type" => "headers",
              "pattern" => "x-token",
              "operator" => "equals",
              "value" => "secret"
            }
          ]
        })

      assert {:ok, result} =
               TestsCompiler.compile_tests(@tenant_id, [test], version: 92, test_type: :mock)

      refute result.source =~ "conditions_match?"
      assert compiled_id(result.module_name, baked_request()) == test["id"]
      assert compiled_id(result.module_name, baked_request(%{path: "/other"})) == nil
    end
  end

  describe "Pipelines.Compiler with long strings" do
    test "pipeline with long condition values compiles" do
      pipeline = %{
        "id" => Ecto.UUID.generate(),
        "name" => "long pipeline",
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

      assert {:ok, result} =
               Pipelines.Compiler.compile_pipelines(@tenant_id, [pipeline], version: 1)

      refute result.source =~ "<> ..."
    end
  end
end
