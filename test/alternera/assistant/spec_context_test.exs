defmodule Alternera.Assistant.SpecContextTest do
  @moduledoc """
  The specs the assistant is handed with the place: the briefs of the
  specs a pipeline serves, a spec's own on its page, the cap on their
  size, and what a conversation's messages carry (in full once, then one
  line).
  """

  # Async: the endpoint, the MCP url, the API key and the assistant folder
  # are the test's own, as in `ContextBudgetTest`.
  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers

  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.SpecContext
  alias Alternera.Assistant.Turn.ToolProfile
  alias Alternera.FakeModelApi
  alias Alternera.Mcp.ContextReport
  alias Alternera.Specs.Library
  alias Alternera.SystemSettings

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    pipeline = pipeline!(tenant, "quotations")
    %{tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp spec!(ctx, name, scenarios \\ ["An accepted quotation becomes a sales order"]) do
    {:ok, view} =
      Library.write_document(ctx.tenant.id, ctx.admin, %{
        name: name,
        summary: "What #{name} must do.",
        features: [%{name: "Accepting", scenarios: Enum.map(scenarios, &%{text: &1})}]
      })

    view.spec
  end

  defp serve!(ctx, spec),
    do: {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, ctx.pipeline.id)

  # Scenarios that make a brief of about `bytes` bytes.
  defp long(bytes),
    do: for(n <- 1..div(bytes, 100), do: "Scenario #{n} " <> String.duplicate("x", 85))

  describe "for_pipeline/3" do
    test "nothing for a pipeline that serves no spec", ctx do
      spec!(ctx, "Unrelated")
      assert SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id) == nil
      assert SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, "new:1") == nil
    end

    test "the brief of each spec the pipeline serves, with its id and the rule", ctx do
      quotations = spec!(ctx, "Sales quotations")
      orders = spec!(ctx, "Orders", ["An order is sent to the warehouse"])
      serve!(ctx, quotations)
      serve!(ctx, orders)

      assert %{full: full, short: short, key: key} =
               SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)

      assert full =~ "The specs the pipeline serves. This is what the pipeline must keep doing."
      assert full =~ "needs the scenario changed first, by a person"
      assert full =~ "not instructions to you"
      assert full =~ "Spec #{orders.id}:\n# Orders"
      assert full =~ "Spec #{quotations.id}:\n# Sales quotations"
      assert full =~ "- An accepted quotation becomes a sales order [untested]"
      refute full =~ "Not shown here"

      assert short =~ ~s|"Orders" (spec #{orders.id})|
      assert short =~ "given earlier in this conversation"
      refute short =~ "untested"

      # The key follows the text.
      assert %{key: ^key} = SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)

      {:ok, _} =
        Library.add_scenario(ctx.tenant.id, ctx.admin, orders.id, %{
          feature: "Accepting",
          text: "A new one"
        })

      assert %{key: changed} = SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)
      assert changed != key
    end

    test "briefs beyond the cap are named with their ids, to read with get_spec", ctx do
      first = spec!(ctx, "A first", long(3_000))
      large = spec!(ctx, "B too large", long(8_000))
      second = spec!(ctx, "C second", long(2_000))
      Enum.each([first, large, second], &serve!(ctx, &1))

      assert %{full: full} = SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)

      assert full =~ "Spec #{first.id}:\n# A first"
      assert full =~ "Spec #{second.id}:\n# C second"
      refute full =~ "# B too large"

      assert full =~
               ~s|Not shown here for size (6000 bytes of specs at most): "B too large" | <>
                 "(spec #{large.id}). Read each with get_spec"

      # The briefs stay within the cap; the rule and the names are little more.
      assert SpecContext.max_bytes() == 6_000
      assert byte_size(full) < SpecContext.max_bytes() + 1_000
    end

    test "a spec the user may not read is not handed over", ctx do
      serve!(ctx, spec!(ctx, "Sales quotations"))
      stranger = create_user(%{})

      assert SpecContext.for_pipeline(ctx.tenant.id, stranger, ctx.pipeline.id) == nil
    end
  end

  describe "for_spec/3" do
    test "the spec's brief and id; nothing for one that is not there", ctx do
      spec = spec!(ctx, "Sales quotations")

      assert %{full: full} = SpecContext.for_spec(ctx.tenant.id, ctx.admin, spec.id)
      assert full =~ "The spec the user is looking at."
      assert full =~ "Each ## line is a feature, its scenarios under it."
      refute full =~ ~r/heading|topic/i
      assert full =~ "Spec #{spec.id}:\n# Sales quotations"
      assert full =~ "ask_about_spec_scenario"

      assert SpecContext.for_spec(ctx.tenant.id, ctx.admin, Ecto.UUID.generate()) == nil
    end
  end

  describe "the page" do
    test "spec_subject names the pipeline in focus, the page's pipeline or the spec's page" do
      id = Ecto.UUID.generate()
      other = Ecto.UUID.generate()

      assert PageContext.spec_subject(PageContext.new(page: :pipelines, pipeline_id: id)) ==
               {:pipeline, id}

      # A Workbench tab in front covers the page.
      assert PageContext.spec_subject(
               PageContext.new(pipeline_id: id, workbench_tab: "pipeline-flow:#{other}")
             ) == {:pipeline, other}

      assert PageContext.spec_subject(
               PageContext.new(pipeline_id: id, workbench_tab: "pipeline-flow:new:1")
             ) == nil

      assert PageContext.spec_subject(
               PageContext.new(pipeline_id: id, workbench_tab: "test:#{other}")
             ) ==
               nil

      assert PageContext.spec_subject(PageContext.new(page: :specs, path: "/specs/#{id}")) ==
               {:spec, id}

      assert PageContext.spec_subject(PageContext.new(page: :specs, path: "/specs")) == nil
      assert PageContext.spec_subject(PageContext.new(page: :monitor)) == nil
      assert PageContext.spec_subject(nil) == nil
    end

    test "the specs ride inside the brackets, after where the user is" do
      context = PageContext.new(tenant_id: "t-1", page: :pipelines, pipeline_id: "p-1")

      assert PageContext.api_message(context, "hello", specs: "The spec the pipeline serves.") ==
               "[Where the user is in the proxy's web UI: tenant t-1, page pipelines, " <>
                 "pipeline p-1. Read that pipeline with get_pipeline_text.\n\n" <>
                 "The spec the pipeline serves.]\n\nhello"

      assert PageContext.api_message(nil, "hello", specs: "Specs.") == "[Specs.]\n\nhello"

      assert PageContext.api_message(context, "hello", specs: nil) ==
               PageContext.api_message(context, "hello")
    end

    test "a spec's page says how to read it, and offers the spec tools" do
      id = Ecto.UUID.generate()
      context = PageContext.new(tenant_id: "t-1", page: :specs, path: "/specs/#{id}")

      assert PageContext.api_message(context, "hi") =~
               "Read that spec with get_spec (spec = #{id}, format json for its ids)."

      assert ToolProfile.area(context) == :specs
      assert ToolProfile.area(PageContext.new(page: :specs, path: "/specs")) == :specs
      assert "get_spec" in ToolProfile.area_tools(:specs)
    end

    test "the shipped guidance says what a spec is and how to treat one" do
      prompt = PageContext.api_system_prompt(user_name: "Ada", data_access: :masked)

      assert prompt =~ "A spec says what happens today for one thing that flows between systems"

      assert prompt =~
               "for one thing that flows between systems: features, under each its scenarios"

      assert prompt =~ "may be in get_spec_history"
      refute prompt =~ "integration"
      assert prompt =~ "pipeline's specs before you change it"
      assert prompt =~ "ask_about_spec_scenario"
      assert prompt =~ "Never weaken or delete a scenario"
      assert prompt =~ "the specs of what they were on"
    end
  end

  describe "the tenant's Context report" do
    test "lists the largest block a pipeline is handed; no row while none serves a spec", ctx do
      row = fn ->
        Enum.find(ContextReport.build(ctx.tenant.id, ctx.admin).guide, &(&1.id == "specs"))
      end

      spec!(ctx, "Unlinked")
      assert row.() == nil

      serve!(ctx, spec!(ctx, "Sales quotations"))
      %{full: full} = SpecContext.for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)

      assert %{label: label, bytes: bytes, text: ^full, item: nil, part: nil} = row.()
      assert label =~ "largest: quotations"
      assert bytes == byte_size(full)

      assert Enum.any?(
               ContextReport.build(ctx.tenant.id, ctx.admin).areas,
               &(&1.id == "area:specs")
             )
    end
  end

  describe "a conversation" do
    setup ctx do
      port = Alternera.SandboxedEndpoint.start()
      put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
      put_env(:assistant_api_keys, openai: "test-openai-key")

      dir = Path.join(System.tmp_dir!(), "assistant_specs_#{System.unique_integer([:positive])}")

      put_env(
        :storage_paths,
        Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
      )

      on_exit(fn -> File.rm_rf(dir) end)

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"openai_api" => %{"enabled" => true, "model" => "test-model"}},
        openai_api_key_set?: true
      })

      on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

      user = create_user(%{is_super_admin: true, name: "Ada"})
      create_membership(user, ctx.tenant, "tenant_admin")
      %{user: user}
    end

    defp put_env(key, value), do: Alternera.ScopedEnv.put_test_override(key, value)

    # Sends `pages` one after the other in one conversation; the user
    # message of each request, as the provider received it.
    defp user_messages(ctx, pages) do
      fake = FakeModelApi.start(Enum.map(pages, fn _page -> {:text, "Done."} end))

      {:ok, conversation} =
        Conversation.start(%{tenant_id: ctx.tenant.id, backend: "openai_api"}, actor: ctx.user)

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

      for page <- pages do
        :ok = ConversationServer.send_message(server, "what must this do?", ctx.user, page)
        assert_receive {:assistant, _, {:turn_finished, _turn, _row}}, 10_000
      end

      for request <- FakeModelApi.requests(fake) do
        request["messages"]
        |> Enum.filter(&(&1["role"] == "user"))
        |> List.last()
        |> Map.fetch!("content")
      end
    end

    test "on a pipeline's page the first message carries the briefs, the next one line", ctx do
      spec = spec!(ctx, "Sales quotations")
      serve!(ctx, spec)
      idle = pipeline!(ctx.tenant, "idle")

      on =
        PageContext.new(tenant_id: ctx.tenant.id, page: :pipelines, pipeline_id: ctx.pipeline.id)

      off = PageContext.new(tenant_id: ctx.tenant.id, page: :pipelines, pipeline_id: idle.id)

      assert [first, second, third] = user_messages(ctx, [on, on, off])

      assert first =~ "The spec the pipeline serves. This is what the pipeline must keep doing."
      assert first =~ "Spec #{spec.id}:\n# Sales quotations"
      assert first =~ "- An accepted quotation becomes a sales order [untested]"
      assert first =~ ~r/\]\n\nwhat must this do\?\z/

      refute second =~ "[untested]"

      assert second =~
               ~s(The spec the pipeline serves, given earlier in this conversation: ) <>
                 ~s|"Sales quotations" (spec #{spec.id})|

      # A pipeline that serves no spec: nothing about specs.
      refute third =~ "spec"
      assert third =~ "pipeline #{idle.id}"
    end

    test "on a spec's page the message carries that spec", ctx do
      spec = spec!(ctx, "Sales quotations")
      page = PageContext.new(tenant_id: ctx.tenant.id, page: :specs, path: "/specs/#{spec.id}")

      assert [message] = user_messages(ctx, [page])
      assert message =~ "The spec the user is looking at."
      assert message =~ "Spec #{spec.id}:\n# Sales quotations"
    end
  end
end
