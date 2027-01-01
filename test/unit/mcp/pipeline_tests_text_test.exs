defmodule Alternera.Mcp.PipelineTestsTextTest do
  @moduledoc """
  A pipeline's tests as text in the pipeline text tools
  (`Mcp.PipelineTestsText`): `check_pipeline_text` runs them on the
  unsaved text, `save_pipeline_text` with `tests` saves nothing unless
  they all pass and then saves them, a test named like a stored one keeps
  what the text leaves out, `get_pipeline_text` returns them as text that
  reads back, and a test that does not read is refused on its line.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.PipelineTestsText
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest

  @tagged """
  name: orders api
  host_pattern: api.shop.example
  before:
    - id: tag-env
      plugin: rewrite
      configuration:
        rewrites:
          - type: headers
            set:
              X-Env: staging
  implementation:
    - id: upstream
      type: upstream
  """

  @staging_test """
  - name: sends X-Env
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Env, operator: equals, value: staging}
  """

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(ctx, action, args) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp message({:error, error}), do: Exception.message(error)

  defp tests_of(ctx, pipeline_id) do
    PipelineTest
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false, load: :stubs)
    |> Enum.filter(&(&1.pipeline_id == pipeline_id))
  end

  defp pipelines(ctx), do: Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)

  test "a new pipeline is saved with the test that proves it", ctx do
    assert {:ok, %{saved: true, pipeline_id: id, tests: [%{saved: true, name: "sends X-Env"}]}} =
             run(ctx, :save_pipeline_text, %{text: @tagged, tests: @staging_test})

    assert [test] = tests_of(ctx, id)
    assert test.input["url"] == "http://api.shop.example/orders/1"
    assert [%{kind: :upstream}] = test.stubs

    # The saved test passes on the saved pipeline.
    assert {:ok, %{results: [%{outcome: :passed}]}} =
             run(ctx, :run_pipeline_tests, %{scope: %{"pipeline_id" => id}})
  end

  @helper """
  name: part lookup
  host_pattern: "*"
  private: true
  parameters:
    - {name: item_number, type: text, required: true}
  implementation:
    - id: answer
      plugin: return
      configuration:
        value: '{"part":"${input.item_number}"}'
  """

  test "a private pipeline is saved with a call test, which its template is", ctx do
    call_test = """
    - name: returns the part
      call: {parameters: {item_number: '42'}}
      request: {method: GET, url: http://call.example/}
      expectations:
        assertions:
          - {type: call_outcome, operator: equals, value: returned}
          - {type: call_result, operator: equals, value: '{"part":"42"}', normalize_json: true}
    """

    assert {:ok, %{saved: true, pipeline_id: id, tests: [%{saved: true}]}} =
             run(ctx, :save_pipeline_text, %{text: @helper, tests: call_test})

    assert [test] = tests_of(ctx, id)
    assert test.input["kind"] == "call"
    assert test.input["inputs"] == %{"item_number" => "42"}
    assert test.stubs == []

    wrong = String.replace(call_test, ~s("part":"42"}'), ~s("part":"43"}'))

    assert {:ok, %{tests_passed: false}} =
             run(ctx, :check_pipeline_text, %{text: @helper, pipeline_id: id, tests: wrong})

    helper = Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false)
    assert PipelineTestsText.template(helper) =~ "call: {parameters: {item_number: example}}"
  end

  test "a new pipeline's test answers its calls without naming the pipeline", ctx do
    caller = TestHelpers.create_client(ctx.tenant, %{pipelines_may_act_as: true})

    text = """
    name: stock lookup
    host_pattern: api.shop.example
    implementation:
      - id: stock
        plugin: request
        configuration:
          method: GET
          as_client_id: #{caller.id}
          url: https://stock.example/items/1
          targets: []
      - id: answer
        plugin: respond
        configuration:
          body_from: {id: stock, in: steps, output: body}
          content_type: application/json
          status: 200
    """

    # No pipeline_id: the pipeline has no id before its save, and the
    # answer is its own step's. `owner`, as an exported test writes it,
    # means the same.
    tests = """
    - name: answers the stock
      request: {method: GET, url: http://api.shop.example/stock}
      answers:
        - {kind: call, step_id: stock, status_code: 200, response_headers: [{name: content-type, value: application/json}], response_body: '{"count":7}'}
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: 200}
          - {type: response_body, operator: contains, value: '"count":7'}
    """

    assert {:ok, %{tests_passed: true}} =
             run(ctx, :check_pipeline_text, %{
               text: text,
               tests: String.replace(tests, "kind: call,", "kind: call, pipeline_id: owner,")
             })

    assert {:ok, %{saved: true, pipeline_id: id, tests: [%{saved: true}]}} =
             run(ctx, :save_pipeline_text, %{text: text, tests: tests})

    # The saved answer names the saved pipeline, and the test passes on it.
    assert [test] = tests_of(ctx, id)
    assert [%{kind: :call, step_id: "stock", pipeline_id: ^id}] = test.stubs

    assert {:ok, %{results: [%{outcome: :passed}]}} =
             run(ctx, :run_pipeline_tests, %{scope: %{"pipeline_id" => id}})
  end

  test "only answers to one call are made one; every other answer stays" do
    {:ok, tests} =
      PipelineTestsText.read("""
      - name: two of each
        request: {method: GET, url: http://api.shop.example/stock}
        answers:
          - {kind: upstream, status_code: 200, response_body: 'first'}
          - {kind: upstream, status_code: 200, response_body: 'second'}
          - {kind: call, step_id: stock, status_code: 200, response_body: 'old'}
          - {kind: call, step_id: stock, status_code: 200, response_body: 'new'}
      """)

    owner = %{id: Ecto.UUID.generate(), host_pattern: "api.shop.example", tenant_id: nil}
    [{draft, nil}] = PipelineTestsText.drafts(tests, owner, [])

    kinds =
      Enum.map(
        draft["stubs"],
        &{to_string(&1["kind"]), &1["response_text_body"] || &1["response_body"]}
      )

    assert Enum.count(kinds, &match?({"upstream", _}, &1)) == 2
    assert [{"call", "new"}] = Enum.filter(kinds, &match?({"call", _}, &1))
  end

  test "a save whose test fails saves nothing and says what was observed", ctx do
    production = String.replace(@staging_test, "value: staging", "value: production")

    assert {:error, _} =
             result = run(ctx, :save_pipeline_text, %{text: @tagged, tests: production})

    message = message(result)
    assert message =~ "nothing was saved"
    assert message =~ "sends X-Env (yours): failed"
    assert message =~ "has value 'staging' but expected 'production'"
    assert pipelines(ctx) == []
  end

  test "check runs the stored tests on the changed text", ctx do
    {:ok, %{pipeline_id: id}} =
      run(ctx, :save_pipeline_text, %{text: @tagged, tests: @staging_test})

    changed = String.replace(@tagged, "X-Env: staging", "X-Env: production")

    assert {:ok, %{valid: true, tests_passed: false, tests: [result]}} =
             run(ctx, :check_pipeline_text, %{text: changed, pipeline_id: id})

    assert %{name: "sends X-Env", test: "stored", outcome: :failed, failures: [failure]} = result
    assert failure.expected == "staging"
    assert failure.reason =~ "production"
    refute Map.has_key?(failure, :actual)

    # Nothing was stored by the check.
    assert Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false).before ==
             pipelines(ctx) |> hd() |> Map.get(:before)
  end

  describe "a new step's On error, in the check as in the save" do
    # A Set step typed without `on_error`: the save stamps the plugin's own
    # (Set continues, `StepDefaults.stamp_new/2`), so the tests of a check
    # and of the save run it that way. The copy row's source is missing
    # in the test's request, which fails the step.
    @copying """
    name: order headers
    host_pattern: api.shop.example
    before:
      - id: request-headers
        plugin: set
        configuration:
          values:
            - {to: {in: request_headers, name: X-Caller}, value: storefront}
            - {to: {in: request_headers, name: X-Correlation-Id}, from: {in: request_headers, name: X-Request-Id}}
    implementation:
      - id: upstream
        type: upstream
    """

    defp answers(status) do
      """
      - name: no request id
        request: {method: GET, url: http://api.shop.example/orders/1}
        answers: [{kind: upstream, status_code: 200, response_body: '{}'}]
        expectations:
          assertions:
            - {type: status_code, operator: equals, value: #{status}}
      """
    end

    test "a new pipeline's step runs with its plugin's own policy, as it is stored", ctx do
      assert {:ok, %{tests_passed: true, tests: [%{outcome: :passed}]}} =
               run(ctx, :check_pipeline_text, %{text: @copying, tests: answers(200)})

      assert {:ok, %{tests_passed: false}} =
               run(ctx, :check_pipeline_text, %{text: @copying, tests: answers(500)})

      # The save's own run refuses the test the stored pipeline would fail.
      assert {:error, _} =
               refused = run(ctx, :save_pipeline_text, %{text: @copying, tests: answers(500)})

      assert message(refused) =~ "nothing was saved"
      assert pipelines(ctx) == []

      assert {:ok, %{saved: true, pipeline_id: id}} =
               run(ctx, :save_pipeline_text, %{text: @copying, tests: answers(200)})

      stored = Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false)
      assert [%{"on_error" => "continue"}] = stored.before

      assert {:ok, %{results: [%{outcome: :passed}]}} =
               run(ctx, :run_pipeline_tests, %{scope: %{"pipeline_id" => id}})
    end

    test "a step added to a stored pipeline is stamped; a step it holds is left as it is",
         ctx do
      {:ok, %{pipeline_id: id}} = run(ctx, :save_pipeline_text, %{text: @tagged})

      added = String.replace(@copying, "name: order headers", "name: orders api")

      assert {:ok, %{tests_passed: true}} =
               run(ctx, :check_pipeline_text, %{text: added, pipeline_id: id, tests: answers(200)})

      # The same step, stored without a policy (it fails): a text that
      # keeps its id keeps that, in the check as in the save.
      stored = Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false)
      {:ok, fields} = PipelineText.parse(added)
      Ash.update!(stored, %{before: fields["before"]}, authorize?: false)

      assert {:ok, %{tests_passed: true}} =
               run(ctx, :check_pipeline_text, %{text: added, pipeline_id: id, tests: answers(500)})

      assert {:ok, %{saved: true}} =
               run(ctx, :save_pipeline_text, %{text: added, pipeline_id: id, tests: answers(500)})

      stored = Ash.get!(Pipeline, id, tenant: ctx.tenant.id, authorize?: false)
      assert [step] = stored.before
      refute Map.has_key?(step, "on_error")
    end
  end

  test "a test named like a stored one changes only the fields it gives", ctx do
    {:ok, %{pipeline_id: id}} =
      run(ctx, :save_pipeline_text, %{text: @tagged, tests: @staging_test})

    [before] = tests_of(ctx, id)
    changed = String.replace(@tagged, "X-Env: staging", "X-Env: production")

    only_expectations = """
    - name: sends X-Env
      expectations:
        assertions:
          - {type: request_header, header_name: X-Env, operator: equals, value: production}
    """

    assert {:ok, %{saved: true, tests: [%{saved: true}]}} =
             run(ctx, :save_pipeline_text, %{
               text: changed,
               pipeline_id: id,
               tests: only_expectations
             })

    assert [after_save] = tests_of(ctx, id)
    assert after_save.id == before.id
    assert after_save.input == before.input
    assert Jason.encode!(after_save.expectations) =~ "production"
    refute Jason.encode!(after_save.expectations) =~ "staging"
  end

  test "a request the pipeline does not take is said so", ctx do
    other_host =
      String.replace(@staging_test, "api.shop.example", "other.example")

    assert {:ok, %{tests_passed: false, tests: [%{outcome: :stopped_matching, reason: reason}]}} =
             run(ctx, :check_pipeline_text, %{text: @tagged, tests: other_host})

    assert reason =~ "host pattern"
  end

  test "get_pipeline_text returns the tests as text that reads back", ctx do
    {:ok, %{pipeline_id: id}} =
      run(ctx, :save_pipeline_text, %{text: @tagged, tests: @staging_test})

    assert {:ok, %{tests: tests}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
    assert tests =~ "- name: sends X-Env"
    assert {:ok, [%{name: "sends X-Env"}]} = PipelineTestsText.read(tests)

    # Saved back as it was read, the test still passes.
    assert {:ok, %{saved: true}} =
             run(ctx, :save_pipeline_text, %{text: @tagged, pipeline_id: id, tests: tests})

    # A pipeline without tests has none to show.
    {:ok, %{pipeline_id: other}} =
      run(ctx, :save_pipeline_text, %{text: String.replace(@tagged, "orders api", "other")})

    assert {:ok, %{tests: nil}} = run(ctx, :get_pipeline_text, %{pipeline_id: other})
  end

  test "the staleness setting is written by get_pipeline_text, read back, and kept when left out",
       ctx do
    with_setting =
      @staging_test <>
        "  staleness:\n    compare: full\n    headers:\n      upstream: [ETag]\n"

    {:ok, %{pipeline_id: id}} =
      run(ctx, :save_pipeline_text, %{text: @tagged, tests: with_setting})

    assert [%{staleness: %{"compare" => "full", "headers" => %{"upstream" => ["etag"]}}}] =
             tests_of(ctx, id)

    assert {:ok, %{tests: tests}} = run(ctx, :get_pipeline_text, %{pipeline_id: id})
    assert tests =~ "staleness:"
    assert tests =~ "compare: full"

    # Left out, it keeps the stored value.
    assert {:ok, %{saved: true}} =
             run(ctx, :save_pipeline_text, %{text: @tagged, pipeline_id: id, tests: @staging_test})

    assert [%{staleness: %{"compare" => "full"}}] = tests_of(ctx, id)
  end

  test "a reader who may not run tests checks a text as before", ctx do
    {:ok, %{pipeline_id: id}} =
      run(ctx, :save_pipeline_text, %{text: @tagged, tests: @staging_test})

    viewer = %{ctx | actor: TestHelpers.member_with_key(ctx.tenant, :log_viewer)}

    assert {:ok, result} = run(viewer, :check_pipeline_text, %{text: @tagged, pipeline_id: id})
    assert result.valid
    refute Map.has_key?(result, :tests_passed)

    assert {:error, _} =
             run(viewer, :check_pipeline_text, %{
               text: @tagged,
               pipeline_id: id,
               tests: @staging_test
             })
  end

  describe "read/1" do
    test "a single test as a map, and a list under tests:" do
      assert {:ok, [%{name: "one"}]} =
               PipelineTestsText.read("""
               name: one
               expectations:
                 assertions:
                   - {type: status_code, operator: equals, value: 200}
               """)

      assert {:ok, [%{name: "a"}, %{name: "b", line: 7}]} =
               PipelineTestsText.read("""
               tests:
                 - name: a
                   expectations:
                     assertions:
                       - {type: status_code, operator: equals, value: 200}

                 - name: b
                   expectations:
                     assertions:
                       - {type: status_code, operator: equals, value: 200}
               """)
    end

    test "each problem is refused on its line" do
      assert {:error, message} =
               PipelineTestsText.read("""
               - name: one
                 expectations:
                   assertions:
                     - type: request_heder
                       header_name: X-Env
               - name: two
                 expectations:
                   assertions:
                     - type: response_header
                       operator: exists
               - expectations:
                   assertions:
                     - type: status_code
                       value: 200
               """)

      assert message =~ "line 4: Unknown assertion type \"request_heder\""
      assert message =~ "line 9: A response_header assertion names its header in header_name."
      assert message =~ "line 11: A test needs a name"
      assert message =~ "line 13: A status_code assertion needs an operator"
    end

    test "a test with no assertion, two tests of one name, and a masked value are refused" do
      assert {:error, message} =
               PipelineTestsText.read("""
               - name: one
                 expectations: {assertions: []}
               """)

      assert message =~ "line 2: expectations hold no assertion"

      assert {:error, message} =
               PipelineTestsText.read("""
               - name: one
                 expectations: {assertions: [{type: status_code, operator: equals, value: 200}]}
               - name: One
                 expectations: {assertions: [{type: status_code, operator: equals, value: 200}]}
               """)

      assert message =~ "line 3: Two tests are named One."

      assert {:error, message} =
               PipelineTestsText.read("""
               - name: one
                 request:
                   url: http://a.example/?token=#{Alternera.DataMasker.mask_value()}
               """)

      assert message =~ "line 3: A value shown as ********** cannot be saved back"
    end
  end

  describe "masked values as tokens, from an exchange" do
    @secret "Bearer s3cret-token"

    setup ctx do
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "parts api",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      exchange =
        Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
          url: "http://parts.example/parts/1",
          direction: :reverse,
          request_headers: %{"accept" => "application/json", "authorization" => @secret},
          status_code: 200,
          upstream: "called",
          response_headers: %{"content-type" => "application/json"},
          original_response: %{"headers" => %{"content-type" => "application/json"}},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"1","token":"t0p-secret"}),
          response_body_size: 37
        })

      %{
        pipeline: pipeline,
        exchange: exchange,
        tester: TestHelpers.member_with_key(ctx.tenant, :developer),
        token: Alternera.MaskToken.token(ctx.tenant.id, @secret)
      }
    end

    defp as_tester(ctx, action, args), do: run(%{ctx | actor: ctx.tester}, action, args)

    defp keeps_auth(ctx, token) do
      """
      - name: keeps the caller's credentials
        exchange: #{ctx.exchange.id}
        expectations:
          assertions:
            - {type: request_header, header_name: Authorization, operator: equals, value: "#{token}"}
      """
    end

    defp pipeline_text(ctx, before) do
      """
      name: parts api
      host_pattern: parts.example
      #{before}implementation:
        - id: up
          type: upstream
      """
      |> then(&{&1, ctx.pipeline.id})
    end

    test "starting from an exchange gives a new pipeline, a test of it, and tokens for masked values",
         ctx do
      assert {:ok, result} =
               as_tester(ctx, :get_pipeline_text, %{exchange_id: ctx.exchange.id})

      assert result.pipeline_id == nil
      assert result.text =~ "parts.example"
      assert result.tests =~ "exchange: #{ctx.exchange.id}"
      assert result.tests =~ "- name: GET /parts/1"
      assert result.exchange.request.headers["authorization"] == ctx.token
      [answer] = result.exchange.answers
      assert answer.status_code == 200
      assert answer.body =~ ~s("partNo":"1")
      assert answer.body =~ Alternera.MaskToken.token(ctx.tenant.id, "t0p-secret")

      # The Script step's starter for the recorded JSON body: its keys,
      # never its values; a request without a body gives none.
      assert %{mode: "full_body", source: source} = result.script_starters.response
      assert source =~ "json.decode(res.body, { lazy = false })"
      assert source =~ ~s("partNo", input.partNo)
      refute Map.has_key?(result.script_starters, :request)
      assert result.note =~ "{mode: <its mode>, source: <its source>} from script_starters"
      refute result.note =~ "large-bodies"

      shown = inspect(result)
      refute shown =~ "s3cret"
      refute shown =~ "t0p-secret"

      # The tests it returns read back and pass on the text it returns.
      # The tenant's own pipeline for the host forwards the request first,
      # and the run says so.
      assert {:ok, %{tests_passed: false, tests: [%{outcome: :stopped_matching, reason: reason}]}} =
               as_tester(ctx, :check_pipeline_text, %{text: result.text, tests: result.tests})

      assert reason =~ "parts api ran first and forwarded the request"

      # Without it, the tests it returns read back and pass on the text it
      # returns.
      Ash.destroy!(ctx.pipeline, authorize?: false, tenant: ctx.tenant.id)

      assert {:ok, %{tests_passed: true}} =
               as_tester(ctx, :check_pipeline_text, %{text: result.text, tests: result.tests})
    end

    test "a list body gets the Full body starter, and the Stream one when it is large", ctx do
      exchange =
        Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
          url: "http://parts.example/parts",
          direction: :reverse,
          request_headers: %{"accept" => "application/json"},
          status_code: 200,
          upstream: "called",
          response_headers: %{"content-type" => "application/json"},
          original_response: %{"headers" => %{"content-type" => "application/json"}},
          response_storage_type: :inline_text,
          response_text_body: ~s({"parts":[{"partNo":"1","price":3},{"partNo":"2","price":4}]}),
          response_body_size: 60
        })

      assert {:ok, result} = as_tester(ctx, :get_pipeline_text, %{exchange_id: exchange.id})
      assert %{mode: "full_body"} = result.script_starters.response
      refute result.note =~ "large-bodies"

      # 60 bytes is past half of a 64-byte cap: large for this tenant.
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{body_inspect_max_bytes: 64}, authorize?: false)
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      assert {:ok, result} = as_tester(ctx, :get_pipeline_text, %{exchange_id: exchange.id})
      assert %{mode: "stream", source: source} = result.script_starters.response
      assert source =~ ~s(from = "$.parts")
      assert source =~ "function each(item)"
      refute source =~ ~s("1")
      assert result.note =~ "read get_pipeline_guide topic large-bodies first"
    end

    test "a token in an expectation stands for its value, and a failure shows tokens", ctx do
      {text, id} = pipeline_text(ctx, "")

      assert {:ok, %{tests_passed: true}} =
               as_tester(ctx, :check_pipeline_text, %{
                 text: text,
                 pipeline_id: id,
                 tests: keeps_auth(ctx, ctx.token)
               })

      {dropping, id} =
        pipeline_text(ctx, """
        before:
          - id: drop-auth
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  remove: [Authorization]
        """)

      assert {:ok, %{tests_passed: false, tests: [result]}} =
               as_tester(ctx, :check_pipeline_text, %{
                 text: dropping,
                 pipeline_id: id,
                 tests: keeps_auth(ctx, ctx.token)
               })

      assert [failure] = result.failures
      assert failure.expected == ctx.token
      refute inspect(result) =~ "s3cret"
    end

    test "a token the tests and their exchanges do not hold is refused on its line", ctx do
      {text, id} = pipeline_text(ctx, "")
      stranger = Alternera.MaskToken.token(ctx.tenant.id, "a value never shown")

      assert {:error, _} =
               result =
               as_tester(ctx, :check_pipeline_text, %{
                 text: text,
                 pipeline_id: id,
                 tests: keeps_auth(ctx, stranger)
               })

      assert message(result) =~
               "line 5: #{stranger} is not a masked value of this pipeline's tests"
    end

    test "an operator its type does not take is refused, naming those it does" do
      {:error, message} =
        PipelineTestsText.read("""
        - name: drops a field
          expectations:
            assertions:
              - {type: request_url, operator: not_contains, value: internal_id}
        """)

      assert message =~ "line 4: A request_url assertion has no operator not_contains: it takes"
    end

    test "a token is not part of a regex", ctx do
      {:error, message} =
        PipelineTestsText.read("""
        - name: regex
          expectations:
            assertions:
              - {type: request_header, header_name: Authorization, operator: matches_regex, value: "#{ctx.token}"}
        """)

      assert message =~ "line 4: A masked value's token cannot be part of a regex"
    end
  end
end
