defmodule ReactiveProxy.Settings.TenantFlagsTest do
  @moduledoc """
  Tests for ReactiveProxy.Settings.TenantFlags.

  See specs/023-streaming-proxy/spec.md FR-029c.

  TenantFlags.compute/1 is a pure derivation over a tenant's rule set,
  mock set, and inline-test-assertion set. It returns:

      %{
        body_inspection_required: boolean(),
        has_active_interception: boolean()
      }

  ## Stubbing assumption

  To avoid coupling these tests to the specific Ash-resource shapes for
  routing rules, mocks, and tests, we pass `compute/1` a plain map that
  carries pre-collected `:rules`, `:mocks`, `:tests` lists of stub structs.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Settings.TenantFlags

  # --- Stub builders -------------------------------------------------------
  # These shapes mirror the field names a rule/mock would expose to the
  # static analyzer. The real implementation may walk Ash records; the
  # analyzer logic is the same either way.

  defp body_predicate_rule do
    %{
      type: :rule,
      conditions: [%{"type" => "request_body_contains", "value" => "needle"}],
      request_transformations: [],
      response_transformations: []
    }
  end

  defp header_only_rule do
    %{
      type: :rule,
      conditions: [%{"type" => "method", "value" => "GET"}],
      request_transformations: [
        %{"type" => "headers", "add" => %{"X-Tenant" => "T1"}}
      ],
      response_transformations: []
    }
  end

  defp mock_with_request_body_matcher do
    %{
      type: :mock,
      matchers: [%{"type" => "request_body", "value" => "needle"}]
    }
  end

  defp mock_with_request_body_json_matcher do
    %{
      type: :mock,
      matchers: [%{"type" => "request_body_json", "path" => "$.id", "value" => 42}]
    }
  end

  defp mock_with_request_body_xml_matcher do
    %{
      type: :mock,
      matchers: [%{"type" => "request_body_xml", "xpath" => "//user", "value" => "x"}]
    }
  end

  defp url_only_mock do
    %{
      type: :mock,
      matchers: [%{"type" => "path", "value" => "/api/test"}]
    }
  end

  defp inline_request_body_test do
    %{
      type: :test,
      assertions: [%{"type" => "request_body_contains", "value" => "expected"}],
      inline?: true
    }
  end

  defp empty_collections,
    do: %{rules: [], mocks: [], tests: []}

  # --- Body inspection NOT required (FR-029c false branch) ----------------

  describe "compute/1 — body_inspection_required = false" do
    test "tenant with no body-touching rules/mocks/tests has the flag false" do
      assert %{body_inspection_required: false} = TenantFlags.compute(empty_collections())
    end

    test "tenant with header-only routing rule and url-only mock has the flag false" do
      input = %{
        rules: [header_only_rule()],
        mocks: [url_only_mock()],
        tests: []
      }

      assert %{body_inspection_required: false} = TenantFlags.compute(input)
    end
  end

  # --- Body inspection required (FR-029c true branch) ---------------------

  describe "compute/1 — body_inspection_required = true" do
    test "rule with body predicate sets body_inspection_required" do
      input = %{empty_collections() | rules: [body_predicate_rule()]}

      assert %{body_inspection_required: true} = TenantFlags.compute(input)
    end

    test "mock with request_body matcher sets body_inspection_required" do
      input = %{empty_collections() | mocks: [mock_with_request_body_matcher()]}

      assert %{body_inspection_required: true} = TenantFlags.compute(input)
    end

    test "mock with request_body_json matcher sets body_inspection_required" do
      input = %{empty_collections() | mocks: [mock_with_request_body_json_matcher()]}

      assert %{body_inspection_required: true} = TenantFlags.compute(input)
    end

    test "mock with request_body_xml matcher sets body_inspection_required" do
      input = %{empty_collections() | mocks: [mock_with_request_body_xml_matcher()]}

      assert %{body_inspection_required: true} = TenantFlags.compute(input)
    end

    test "inline test request-body assertion sets body_inspection_required" do
      input = %{empty_collections() | tests: [inline_request_body_test()]}

      assert %{body_inspection_required: true} = TenantFlags.compute(input)
    end

    test "a mock's request assertion sets body_inspection_required" do
      # Mock request assertions hang off assertions["request"], one level
      # deeper than a spy's. Missing that nesting leaves the body unbuffered,
      # so the assertion reads an empty body and passes on anything.
      mock = %{
        type: :mock,
        assertions: %{
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [%{"type" => "request_body", "operator" => "is_empty"}]
          }
        }
      }

      assert %{body_inspection_required: true} =
               TenantFlags.compute(%{empty_collections() | mocks: [mock]})
    end

    test "a body assertion nested inside an assertion group counts" do
      mock = %{
        type: :mock,
        assertions: %{
          "request" => %{
            "combinator" => "and",
            "assertions" => [],
            "groups" => [
              %{
                "combinator" => "or",
                "assertions" => [%{"type" => "request_body", "operator" => "not_empty"}]
              }
            ]
          }
        }
      }

      assert %{body_inspection_required: true} =
               TenantFlags.compute(%{empty_collections() | mocks: [mock]})
    end
  end

  # --- Recomputation -----------------------------------------------------

  describe "compute/1 — recomputation reflects current state" do
    test "compute is pure: same input yields same output" do
      input = %{
        rules: [body_predicate_rule()],
        mocks: [mock_with_request_body_matcher()],
        tests: []
      }

      assert TenantFlags.compute(input) == TenantFlags.compute(input)
    end
  end
end
