defmodule ReactiveProxy.Settings.TenantFlagsTest do
  @moduledoc """
  Tests for ReactiveProxy.Settings.TenantFlags.

  See specs/023-streaming-proxy/spec.md FR-029c and FR-029d.

  TenantFlags.compute/1 is a pure derivation over a tenant's rule set,
  mock set, and inline-test-assertion set. It returns:

      %{
        body_inspection_required: boolean(),
        body_mutation_required: boolean()
      }

  ## TDD note

  This test is written before the module exists; it will fail to compile
  until ReactiveProxy.Settings.TenantFlags is implemented (T030).

  ## Stubbing assumption

  To avoid coupling these tests to the specific Ash-resource shapes for
  routing rules, mocks, and tests, we pass `compute/1` a plain map that
  carries pre-collected `:rules`, `:mocks`, `:tests` lists of stub structs.
  The implementation is expected to accept either a tenant struct/id (in
  which case it loads from the data layer) OR a map of pre-loaded
  collections — the latter shape is what these tests exercise.

      compute(%{rules: [...], mocks: [...], tests: [...]})

  When the implementation lands, if the chosen entry-point shape differs
  (e.g. only accepts a tenant_id), update the stub helpers below to feed
  via the data layer instead.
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

  defp body_replace_rule do
    %{
      type: :rule,
      conditions: [],
      request_transformations: [
        %{"type" => "body.replace", "value" => "REDACTED"}
      ],
      response_transformations: []
    }
  end

  defp body_json_set_rule do
    %{
      type: :rule,
      conditions: [],
      request_transformations: [
        %{"type" => "body.json_set", "path" => "$.foo", "value" => "bar"}
      ],
      response_transformations: []
    }
  end

  defp body_regex_replace_rule do
    %{
      type: :rule,
      conditions: [],
      request_transformations: [
        %{"type" => "body.regex_replace", "pattern" => "x", "replacement" => "y"}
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
    test "tenant with no body-touching rules/mocks/tests has both flags false" do
      assert %{body_inspection_required: false, body_mutation_required: false} =
               TenantFlags.compute(empty_collections())
    end

    test "tenant with header-only routing rule and url-only mock has both flags false" do
      input = %{
        rules: [header_only_rule()],
        mocks: [url_only_mock()],
        tests: []
      }

      assert %{body_inspection_required: false, body_mutation_required: false} =
               TenantFlags.compute(input)
    end
  end

  # --- Body inspection required (FR-029c true branch) ---------------------

  describe "compute/1 — body_inspection_required = true" do
    test "rule with body predicate sets body_inspection_required" do
      input = %{empty_collections() | rules: [body_predicate_rule()]}

      assert %{body_inspection_required: true, body_mutation_required: false} =
               TenantFlags.compute(input)
    end

    test "mock with request_body matcher sets body_inspection_required" do
      input = %{empty_collections() | mocks: [mock_with_request_body_matcher()]}

      assert %{body_inspection_required: true, body_mutation_required: false} =
               TenantFlags.compute(input)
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

      assert %{body_inspection_required: true, body_mutation_required: false} =
               TenantFlags.compute(input)
    end
  end

  # --- Body mutation required (FR-029d) ------------------------------------

  describe "compute/1 — body_mutation_required = true" do
    test "body.replace rule sets body_mutation_required" do
      input = %{empty_collections() | rules: [body_replace_rule()]}

      assert %{body_mutation_required: true} = TenantFlags.compute(input)
    end

    test "body.json_set rule sets body_mutation_required" do
      input = %{empty_collections() | rules: [body_json_set_rule()]}

      assert %{body_mutation_required: true} = TenantFlags.compute(input)
    end

    test "body.regex_replace rule sets body_mutation_required" do
      input = %{empty_collections() | rules: [body_regex_replace_rule()]}

      assert %{body_mutation_required: true} = TenantFlags.compute(input)
    end
  end

  # --- Combined ----------------------------------------------------------

  describe "compute/1 — both flags true" do
    test "tenant with both inspection and mutation features sets both flags" do
      input = %{
        rules: [body_predicate_rule(), body_replace_rule()],
        mocks: [mock_with_request_body_json_matcher()],
        tests: []
      }

      assert %{
               body_inspection_required: true,
               body_mutation_required: true
             } = TenantFlags.compute(input)
    end
  end

  # --- Recomputation -----------------------------------------------------

  describe "compute/1 — recomputation reflects current state" do
    test "adding a body-mutating rule flips body_mutation_required from false to true" do
      before_input = %{empty_collections() | rules: [header_only_rule()]}
      after_input = %{empty_collections() | rules: [header_only_rule(), body_replace_rule()]}

      assert %{body_mutation_required: false} = TenantFlags.compute(before_input)
      assert %{body_mutation_required: true} = TenantFlags.compute(after_input)
    end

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
