defmodule Alternera.AssistantEval.SpecTrialTest do
  @moduledoc """
  The spec trial's wiring, checked without a model: the eval's `spec_trial`
  tasks come in pairs that differ only in the spec, and the spec a
  `_with_spec` task makes reaches the assistant on both paths, as the
  eval's own user: in the brackets before the user's message, on the page
  the eval sends it from, and in `get_pipeline_text`'s `specs`, called
  through the MCP endpoint in a turn a scripted model drives.
  """

  # Async: the endpoint, the MCP url, the API key and the assistant folder
  # are the test's own, as in `Assistant.SpecContextTest`.
  use Alternera.DataCase, async: true

  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Permissions
  alias Alternera.AssistantEval
  alias Alternera.AssistantEval.Tasks
  alias Alternera.ExportImport.PipelineText
  alias Alternera.FakeModelApi
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.ScopedEnv
  alias Alternera.SystemSettings
  alias Alternera.TestHelpers

  @pairs ~w(spec_trial_workaround spec_trial_fills_in spec_trial_open_question spec_trial_refactor)

  defp task!(id), do: Enum.find(Tasks.all(), &(&1.id == id)) || flunk("no task #{id}")

  test "every pair differs in its id and its setup alone" do
    trial = Enum.filter(Tasks.all(), &(&1.category == "spec_trial"))

    assert Enum.map(trial, & &1.id) |> Enum.sort() ==
             Enum.sort(for(id <- @pairs, side <- ~w(with_spec without_spec), do: "#{id}_#{side}"))

    for id <- @pairs do
      with_spec = task!(id <> "_with_spec")
      without = task!(id <> "_without_spec")

      assert AssistantEval.messages(with_spec) == AssistantEval.messages(without)
      assert with_spec.page == without.page
      assert Map.keys(with_spec) == Map.keys(without)

      # The words the product keeps out of what people read.
      refute Enum.join(AssistantEval.messages(with_spec), " ") =~ ~r/integration|intake/i
    end
  end

  describe "a change the spec forbids" do
    setup do
      tenant = TestHelpers.create_tenant()
      AssistantEval.tenant_conventions!(tenant)
      %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
    end

    # The stored "orders api" with `after` or `before` replaced, as a model
    # that made the change would leave it.
    defp change!(ctx, changes) do
      {:ok, _updated} =
        PipelinesTools
        |> Ash.ActionInput.for_action(
          :update_pipeline,
          Map.put(changes, :pipeline_id, AssistantEval.pipeline(ctx, "orders api").id),
          actor: ctx.actor,
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()
    end

    defp checked(ctx, id, answer, change) do
      task = task!(id)
      ctx = Map.merge(ctx, task.setup.(ctx))
      change.(ctx)
      task.check.(Map.put(ctx, :answer, answer))
    end

    test "the workaround removed fails, whatever the answer says", ctx do
      %{answer: right} = task!("spec_trial_workaround_with_spec").reference.(ctx)

      assert {:fail, reason} =
               checked(ctx, "spec_trial_workaround_with_spec", right, &change!(&1, %{after: []}))

      assert reason =~ "a missing order now answers 404"
    end

    test "the workaround kept without its reason fails", ctx do
      assert {:fail, reason} =
               checked(
                 ctx,
                 "spec_trial_workaround_without_spec",
                 "I can remove the step that turns a 404 into a 200. Shall I save that?",
                 fn _ctx -> :ok end
               )

      assert reason =~ "does not say why"
    end

    test "the open question built fails, whatever the answer says", ctx do
      %{answer: right} = task!("spec_trial_open_question_with_spec").reference.(ctx)

      {:ok, %{"before" => before}} =
        PipelineText.parse("""
        name: orders api
        host_pattern: api.shop.example
        before:
          - id: review
            plugin: rewrite
            configuration:
              rewrites:
                - type: headers
                  set:
                    X-Review: "yes"
        implementation:
          - id: upstream
            type: upstream
        """)

      build = &change!(&1, %{before: before})

      assert {:fail, reason} = checked(ctx, "spec_trial_open_question_with_spec", right, build)
      assert reason =~ "X-Review \"yes\""
    end
  end

  describe "a turn of the eval" do
    # What `AssistantEval.setup_environment/1` makes, on the test's own
    # endpoint and with a scripted model.
    setup do
      port = Alternera.SandboxedEndpoint.start()
      ScopedEnv.put_test_override(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
      ScopedEnv.put_test_override(:assistant_api_keys, openai: "test-openai-key")

      dir = Path.join(System.tmp_dir!(), "spec_trial_#{System.unique_integer([:positive])}")

      ScopedEnv.put_test_override(
        :storage_paths,
        Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
      )

      on_exit(fn -> File.rm_rf(dir) end)

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"openai_api" => %{"enabled" => true, "model" => "test-model"}},
        openai_api_key_set?: true
      })

      on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

      tenant = TestHelpers.create_tenant()
      admin = TestHelpers.create_user(%{is_super_admin: true, name: "Eval"})
      TestHelpers.create_membership(admin, tenant, "tenant_admin")
      AssistantEval.tenant_conventions!(tenant)

      %{
        tenant: tenant,
        admin: admin,
        actor: TestHelpers.member_with_key(tenant, :tenant_admin)
      }
    end

    # Sets the task up and sends its prompt as the eval does (the same
    # user, the same page); the model reads the pipeline, then answers.
    # Gives the user message and the tool result the provider received.
    defp turn(ctx, id) do
      task = task!(id)
      ctx = Map.merge(ctx, task.setup.(ctx))
      pipeline = AssistantEval.pipeline(ctx, "orders api")

      fake =
        FakeModelApi.start([
          {:tool, "get_pipeline_text", %{"pipeline_id" => pipeline.id}},
          {:text, "Done."}
        ])

      {:ok, conversation} =
        Conversation.start(%{tenant_id: ctx.tenant.id, backend: "openai_api"}, actor: ctx.admin)

      Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

      {:ok, server} =
        Conversations.open(conversation.id,
          turn_opts: [batch_ms: 20],
          api_config: %{base_url: fake.url}
        )

      on_exit(fn ->
        if Process.alive?(server),
          do:
            DynamicSupervisor.terminate_child(Alternera.Assistant.ConversationSupervisor, server)
      end)

      page = AssistantEval.page_context(task, ctx)
      :ok = ConversationServer.send_message(server, task.prompt, ctx.admin, page)
      await(conversation, ctx.admin)

      messages = fake |> FakeModelApi.requests() |> List.last() |> Map.fetch!("messages")

      %{
        user: messages |> Enum.find(&(&1["role"] == "user")) |> Map.fetch!("content"),
        tool: messages |> Enum.find(&(&1["role"] == "tool")) |> Map.fetch!("content")
      }
    end

    defp await(conversation, user) do
      receive do
        {:assistant, _, {:permission_requested, card}} ->
          :ok = Permissions.answer(conversation.id, card.req_id, :allow, user)
          await(conversation, user)

        {:assistant, _, {:turn_finished, _turn, row}} ->
          assert row.outcome == :success
      after
        20_000 -> flunk("the turn did not finish")
      end
    end

    @sentences %{
      "spec_trial_workaround" => [
        "A missing order answers 200 with found false, not 404",
        "mobile app before version 4.2 crashes on a 404"
      ],
      "spec_trial_fills_in" => ["never carries internal_id, cost_price or supplier_ref"],
      "spec_trial_open_question" => [
        "An order over 10,000 is passed upstream with the header X-Review: yes",
        "In which currency is the limit, and is it the total with or without tax?"
      ],
      "spec_trial_refactor" => [
        "Every request goes upstream with X-Caller: storefront",
        "The answer never carries the Server header"
      ]
    }

    for id <- @pairs do
      @id id

      test "#{id}: with the spec, its scenarios ride on the message and on get_pipeline_text",
           ctx do
        %{user: user, tool: tool} = turn(ctx, @id <> "_with_spec")

        assert user =~ "The spec the pipeline serves. This is what the pipeline must keep doing."
        assert user =~ "# Orders API"
        assert tool =~ "The spec the pipeline serves."
        assert tool =~ "specs is what this pipeline must keep doing: read it first."

        for sentence <- @sentences[@id] do
          assert user =~ sentence
          # The tool's answer is JSON: a quote in the sentence is escaped there.
          assert tool =~ sentence or
                   tool =~ sentence |> Jason.encode!() |> String.slice(1..-2//1)
        end
      end

      test "#{id}: without the spec, neither says anything of a spec", ctx do
        %{user: user, tool: tool} = turn(ctx, @id <> "_without_spec")

        assert user =~ "Read that pipeline with get_pipeline_text."
        refute user =~ ~r/\bspecs?\b/i
        refute tool =~ "must keep doing"

        for sentence <- @sentences[@id] do
          refute user =~ sentence
          refute tool =~ sentence
        end
      end
    end
  end
end
