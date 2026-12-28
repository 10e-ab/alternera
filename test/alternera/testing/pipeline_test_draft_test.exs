defmodule Alternera.Testing.PipelineTestDraftTest do
  @moduledoc """
  The pipeline test editor's drafts: a new test's draft for a pipeline,
  run unsaved, its result taken as expectations and saved; a stored test
  read, edited and saved over itself, its stubs replaced and its input
  digest following its input; what a save refuses.
  """
  use Alternera.DataCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTestNotifier
  alias Alternera.Testing.PipelineTests

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")

    client =
      TestHelpers.create_client(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    token = %{
      "id" => "token",
      "plugin" => "request",
      "settings" => %{
        "url" => "https://auth.example/token",
        "method" => "POST",
        "target" => %{"in" => "vars", "name" => "token"},
        "as_client_id" => client.id
      }
    }

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        before: [token],
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp run(draft, pipeline, tenant, original \\ nil) do
    {:ok, test} = PipelineTestDraft.to_test(draft, pipeline.id, original)
    PipelineTests.run(test, tenant.id)
  end

  defp take_result(draft, result),
    do: Map.put(draft, "expectations", Compare.snapshot(result.observed))

  test "a new draft asks the pipeline's host and answers its upstream and its Request steps",
       %{pipeline: pipeline} do
    draft = PipelineTestDraft.new(pipeline)

    assert draft["input"]["url"] == "http://parts.example/"

    assert [
             %{"kind" => "upstream"},
             %{"kind" => "call", "step_id" => "token", "method" => "POST"}
           ] =
             draft["stubs"]

    refute PipelineTestDraft.expectations?(draft)
  end

  test "a new draft runs unsaved, takes its result and saves", ctx do
    draft = PipelineTestDraft.new(ctx.pipeline)

    assert {:error, message} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, nil, ctx.admin, ctx.tenant.id)

    assert message =~ "take its result as expectations"

    result = run(draft, ctx.pipeline, ctx.tenant)
    assert result.observed.response.status == 200
    draft = draft |> take_result(result) |> Map.put("name", "parts")

    assert {:ok, test} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, nil, ctx.admin, ctx.tenant.id)

    assert test.name == "parts"
    assert length(test.stubs) == 2
    assert test.input_digest == PipelineTestFromExchange.digest(test.input)
    assert %{outcome: :passed} = PipelineTests.run(test, ctx.tenant.id)
  end

  test "a stored test edited and saved replaces its stubs and follows its input", ctx do
    {:ok, saved} = save_new(ctx)
    draft = PipelineTestDraft.from_test(saved)

    draft =
      draft
      |> put_in(["input", "url"], "http://parts.example/parts/2")
      |> Map.put("labels", [["team", "orders"], ["", ""]])
      |> Map.update!("stubs", fn [upstream | calls] ->
        [%{upstream | "status_code" => "201", "response_text_body" => ~s({"n":2})} | calls]
      end)

    result = run(draft, ctx.pipeline, ctx.tenant, saved)
    assert result.observed.response.status == 201
    draft = take_result(draft, result)

    assert {:ok, updated} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    assert updated.labels == %{"team" => "orders"}
    assert updated.input["url"] == "http://parts.example/parts/2"
    assert updated.input_digest == PipelineTestFromExchange.digest(updated.input)
    assert updated.input_digest != saved.input_digest
    assert [%{status_code: 201}] = Enum.filter(updated.stubs, &(&1.kind == :upstream))
    assert %{outcome: :passed} = PipelineTests.run(updated, ctx.tenant.id)
  end

  test "a cut body's mark survives a textarea's line endings" do
    cut = PipelineTestDraft.cut("{\r\n  \"n\": 1,\r\n", 90_000)
    assert PipelineTestDraft.still_cut?(cut, "{\n  \"n\": 1,\n")
    assert PipelineTestDraft.still_cut?(cut, "{\r\n  \"n\": 1,\r\n")
    refute PipelineTestDraft.still_cut?(cut, "{\n  \"n\": 2,\n")
  end

  test "a cut body keeps its mark while untouched and loses it when replaced", ctx do
    {:ok, saved} = save_new(ctx)
    [upstream | _calls] = Enum.sort_by(saved.stubs, &(&1.kind != :upstream))

    {:ok, upstream} =
      upstream
      |> Ash.Changeset.for_update(
        :edit,
        %{
          response_text_body: ~s({"n":),
          response_body_size: 90_000,
          response_is_truncated: true,
          request_is_truncated: true
        },
        authorize?: false
      )
      |> Ash.update(authorize?: false)

    {:ok, saved} =
      saved
      |> Ash.Changeset.for_update(
        :update,
        %{
          input: Map.put(saved.input, "body", "abc"),
          input_body_is_truncated: true,
          input_body_size: 70_000
        },
        authorize?: false
      )
      |> Ash.update(authorize?: false)

    saved = Ash.load!(saved, :stubs, authorize?: false, reuse_values?: false)
    draft = PipelineTestDraft.from_test(saved)
    assert draft["input_body_cut"]["size"] == 70_000
    assert %{"size" => 90_000} = Enum.find(draft["stubs"], & &1["response_cut"])["response_cut"]

    # Untouched: still the part, still marked.
    {:ok, same} = PipelineTestDraft.to_test(draft, ctx.pipeline.id, saved)
    assert same.input_body_is_truncated and same.input_body_size == 70_000
    assert Enum.find(same.stubs, &(&1.id == upstream.id)).response_is_truncated

    # Replaced: whole.
    edited =
      draft
      |> put_in(["input", "body"], "abcdef")
      |> Map.update!("stubs", fn stubs ->
        Enum.map(stubs, fn
          %{"id" => id} = stub when id == upstream.id ->
            Map.put(stub, "response_text_body", ~s({"n":1}))

          stub ->
            stub
        end)
      end)

    {:ok, whole} = PipelineTestDraft.to_test(edited, ctx.pipeline.id, saved)
    refute whole.input_body_is_truncated
    assert whole.input_body_size == nil
    whole_upstream = Enum.find(whole.stubs, &(&1.id == upstream.id))
    refute whole_upstream.response_is_truncated
    assert whole_upstream.response_body_size == 7
    # The editor does not change a stub's request, so its mark stays.
    assert whole_upstream.request_is_truncated

    # Saved, too.
    edited = Map.put(edited, "expectations", saved.expectations)

    # Written in one transaction, and announced to the open pages after it.
    topic = PipelineTestNotifier.topic(ctx.tenant.id)
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, topic)

    assert {:ok, updated} =
             PipelineTestDraft.save(edited, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    id = saved.id
    assert_receive {:pipeline_test_changed, _tenant, ^id, %{meta: %{via: :user}}}

    updated_upstream = Enum.find(updated.stubs, &(&1.id == upstream.id))
    refute updated_upstream.response_is_truncated
    assert updated_upstream.request_is_truncated
    refute updated.input_body_is_truncated
  end

  test "a save over a test that changed since it was read is refused", ctx do
    {:ok, saved} = save_new(ctx)

    {:ok, _other} =
      PipelineTest.update(saved, %{name: "renamed"}, actor: ctx.admin, tenant: ctx.tenant.id)

    draft = saved |> PipelineTestDraft.from_test() |> Map.put("name", "mine")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, _message} =
               PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)
    end)

    assert {:ok, %{name: "renamed"}} =
             Ash.get(PipelineTest, saved.id, tenant: ctx.tenant.id, authorize?: false)
  end

  test "a save keeps the stubs it keeps, so what refers to them stays", ctx do
    {:ok, saved} = save_new(ctx)
    [upstream, call] = Enum.sort_by(saved.stubs, &(&1.kind != :upstream))

    draft =
      saved
      |> PipelineTestDraft.from_test()
      |> Map.put("name", "renamed")
      |> Map.update!("stubs", fn [up | calls] -> [%{up | "status_code" => "202"} | calls] end)

    {:ok, draft} = rerun_and_take(draft, ctx, saved)

    assert {:ok, updated} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    assert %{id: up_id, status_code: 202} = Enum.find(updated.stubs, &(&1.kind == :upstream))
    assert up_id == upstream.id

    assert [%{id: call_id, updated_at: call_updated}] =
             Enum.filter(updated.stubs, &(&1.kind == :call))

    assert call_id == call.id
    assert call_updated == call.updated_at

    dropped = Map.update!(PipelineTestDraft.from_test(updated), "stubs", &Enum.take(&1, 1))

    assert {:ok, %{stubs: [%{id: ^up_id}]}} =
             PipelineTestDraft.save(dropped, ctx.pipeline.id, updated, ctx.admin, ctx.tenant.id)
  end

  test "a save writes only what was edited, so an answer updated meanwhile stays", ctx do
    {:ok, saved} = save_new(ctx)
    upstream = Enum.find(saved.stubs, &(&1.kind == :upstream))

    {:ok, _updated} =
      upstream
      |> Ash.Changeset.for_update(:update_answer, %{response_text_body: ~s({"fresh":1})},
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

    draft = saved |> PipelineTestDraft.from_test() |> Map.put("name", "renamed")

    assert {:ok, renamed} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    assert %{response_text_body: ~s({"fresh":1})} =
             Enum.find(renamed.stubs, &(&1.kind == :upstream))
  end

  test "an empty seed value is refused, not taken as null", ctx do
    draft =
      ctx.pipeline
      |> PipelineTestDraft.new()
      |> Map.put("store_seed", [%{"store" => "s", "key" => "k", "value" => ""}])

    assert {:error, _message} = PipelineTestDraft.to_test(draft, ctx.pipeline.id)

    draft = Map.put(draft, "store_seed", [%{"store" => "s", "key" => "k", "value" => "null"}])

    assert {:ok, %{store_seed: [%{"value" => nil}]}} =
             PipelineTestDraft.to_test(draft, ctx.pipeline.id)
  end

  test "a seed value that is not JSON is refused", ctx do
    draft =
      ctx.pipeline
      |> PipelineTestDraft.new()
      |> Map.put("store_seed", [%{"store" => "s", "key" => "k", "value" => "{nope"}])

    assert {:error, message} = PipelineTestDraft.to_test(draft, ctx.pipeline.id)
    assert message =~ "not JSON"
  end

  test "a test saved from an exchange reads back as the draft it was", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "plain#{System.unique_integer([:positive])}",
        host_pattern: "plain.example",
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    ctx = %{ctx | pipeline: pipeline}

    exchange =
      create_http_exchange(ctx.tenant, %{
        url: "http://plain.example/parts/1",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [ctx.pipeline.id],
        request_headers: %{"accept" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: "ok",
        response_body_size: 2
      })

    {:ok, saved} =
      PipelineTests.save_from_exchange(exchange.id, ctx.pipeline.id, ctx.admin, ctx.tenant.id)

    draft = PipelineTestDraft.from_test(saved)
    assert draft["input"]["headers"] == [["accept", "application/json"]]
    assert PipelineTestDraft.expectations?(draft)

    assert {:ok, same} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    assert same.expectations == saved.expectations
    assert same.input == saved.input
  end

  test "ignored headers are stored as the rules the matcher reads, and read back", ctx do
    draft =
      ctx.pipeline
      |> PipelineTestDraft.new()
      |> Map.merge(%{"ignored_headers" => ["Date", " "], "ignored_paths" => ["$.requestId"]})

    {:ok, test} = PipelineTestDraft.to_test(draft, ctx.pipeline.id, nil)

    assert [%{"name" => "Date"}] = test.ignored_diff_patterns["headers"]["ignored"]

    assert test.ignored_diff_patterns["body"]["ignored_field_patterns"] == [
             %{"path" => "$.requestId"}
           ]

    read = PipelineTestDraft.from_test(%{test | stubs: []})
    assert read["ignored_headers"] == ["Date"]
    assert read["ignored_paths"] == ["$.requestId"]
  end

  defp rerun_and_take(draft, ctx, original) do
    {:ok, take_result(draft, run(draft, ctx.pipeline, ctx.tenant, original))}
  end

  defp save_new(ctx) do
    draft = PipelineTestDraft.new(ctx.pipeline)
    result = run(draft, ctx.pipeline, ctx.tenant)

    PipelineTestDraft.save(
      take_result(draft, result),
      ctx.pipeline.id,
      nil,
      ctx.admin,
      ctx.tenant.id
    )
  end

  test "a save keeps the ignore rules the editor does not show, and a kept entry's reason", ctx do
    {:ok, saved} = save_new(ctx)

    {:ok, saved} =
      PipelineTest.update(
        saved,
        %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "date", "reason" => "changes every run"}],
              "ignored_patterns" => ["x-trace-*"]
            },
            "status_code" => %{"ignore" => true}
          }
        },
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    {:ok, saved} = Ash.load(saved, :stubs, tenant: ctx.tenant.id, authorize?: false)
    draft = saved |> PipelineTestDraft.from_test() |> Map.put("ignored_paths", ["$.id"])

    assert {:ok, updated} =
             PipelineTestDraft.save(draft, ctx.pipeline.id, saved, ctx.admin, ctx.tenant.id)

    assert %{
             "headers" => %{
               "ignored" => [%{"name" => "date", "reason" => "changes every run"}],
               "ignored_patterns" => ["x-trace-*"]
             },
             "status_code" => %{"ignore" => true},
             "body" => %{"ignored_field_patterns" => [%{"path" => "$.id"}]}
           } = updated.ignored_diff_patterns
  end

  describe "a one-sided header ignore rule" do
    defp with_one_sided_rule do
      struct(PipelineTest, %{
        name: "t",
        enabled: true,
        labels: %{},
        input: %{"method" => "GET", "url" => "http://parts.example/", "headers" => %{}},
        stubs: [],
        store_seed: [],
        expectations: %{
          "combinator" => "and",
          "assertions" => [%{"id" => "s", "type" => "status_code", "value" => 200}],
          "groups" => []
        },
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "type" => "response_header", "reason" => "every run"}
            ]
          }
        }
      })
    end

    test "the draft names its side, and saving keeps it" do
      test = with_one_sided_rule()
      draft = PipelineTestDraft.from_test(test)

      assert draft["ignored_header_sides"] == %{"x-request-id" => "response_header"}
      assert {:ok, saved} = PipelineTestDraft.to_test(draft, Ecto.UUID.generate(), test)
      assert [%{"type" => "response_header"}] = saved.ignored_diff_patterns["headers"]["ignored"]
    end

    test "Both sides (the side dropped from the draft) widens it" do
      test = with_one_sided_rule()
      draft = test |> PipelineTestDraft.from_test() |> Map.put("ignored_header_sides", %{})

      assert {:ok, saved} = PipelineTestDraft.to_test(draft, Ecto.UUID.generate(), test)
      assert [rule] = saved.ignored_diff_patterns["headers"]["ignored"]
      refute Map.has_key?(rule, "type")
      assert rule["reason"] == "every run"
    end
  end
end
