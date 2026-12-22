defmodule Alternera.Mcp.ConversationToolsTest do
  @moduledoc """
  The conversation MCP tools (plan 072 phase 4): reading and adding
  messages on a request, system or person named as on the pages,
  suggestions that wait for a person, pages written and read, a text
  file's content, an assistant conversation's key writing as the
  assistant, and what someone else said: matched to People, recorded by
  the key's user, a copy mailed on request, and a person's list split.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.ConversationTools
  alias Alternera.TestHelpers
  alias Alternera.Work.Tasks

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    {:ok, erp} =
      Systems.create(tenant.id, Alternera.SystemActor.new(), %{key: "erp", name: "ERP"})

    {:ok, types} = Types.list(tenant.id, actor)
    type = Enum.find(types, &(&1.default_key == "new_integration"))
    {:ok, request} = Submissions.start(tenant.id, actor, type.id, "Orders", %{})

    {:ok, request} =
      Submissions.save(request, actor, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    {:ok, tenant: tenant, actor: actor, erp: erp, request: request}
  end

  defp run(action, args, ctx, actor \\ nil) do
    ConversationTools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp as_assistant(actor) do
    key = Map.put(actor.__metadata__.api_key, :conversation_id, Ecto.UUID.generate())
    Map.put(actor, :__metadata__, Map.put(actor.__metadata__, :api_key, key))
  end

  test "messages are added and listed by request, system key and person", ctx do
    assert {:ok, %{kind: :mail, author: "Sam Cole"}} =
             run(
               :add_message,
               %{
                 on: "request",
                 id: ctx.request.id,
                 kind: :mail,
                 author: "Sam Cole",
                 body: "Fine."
               },
               ctx
             )

    assert {:ok, %{kind: :note}} =
             run(:add_message, %{on: "system", id: "erp", body: "Down on Sundays."}, ctx)

    assert {:ok, %{count: 2, messages: [first, _]}} =
             run(:list_messages, %{on: "system", id: "erp"}, ctx)

    assert first.on_request == "Orders"

    # A comment on a task names the task and the comment it answers.
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.actor, %{
        title: "Get a key",
        system_id: ctx.erp.id
      })

    {:ok, asked} = Tasks.comment(task, ctx.actor, "Ready?")
    {:ok, _answer} = Tasks.comment(task, ctx.actor, "Yes.", asked.id)

    assert {:ok, %{messages: messages}} = run(:list_messages, %{on: "system", id: "erp"}, ctx)
    answer = Enum.find(messages, &(&1.body == "Yes."))
    assert answer.task == %{id: task.id, title: "Get a key"}
    assert answer.reply_to == asked.id

    assert {:error, error} = run(:list_messages, %{on: "system", id: "nope"}, ctx)
    assert Exception.message(error) =~ "System not found"
  end

  test "what Sam said on a call is recorded in their name, with a copy on request", ctx do
    {:ok, sam} =
      People.create(ctx.tenant.id, Alternera.SystemActor.new(), %{
        name: "Sam Cole",
        email: "sam#{System.unique_integer([:positive])}@example.com",
        # A copy follows Sam's choice for conversations (the morning
        # summary by default); this test is about the copy sent at once.
        mail_conversation: :at_once
      })

    call = %{
      on: "request",
      id: ctx.request.id,
      kind: :call,
      author: "sam cole",
      said_at: ~U[2026-12-16 14:30:00Z],
      copy: true,
      body: "Not between 01:00 and 03:00."
    }

    # A log viewer's key records it but mails no copy; an admin's mails one.
    assert {:ok, %{copy: :not_sent, copy_reason: :may_not_copy, copy_sent_to: nil}} =
             run(:add_message, call, ctx)

    refute_received {:email, %{subject: "What you said" <> _}}

    admin = TestHelpers.member_with_key(ctx.tenant, :tenant_admin)

    assert {:ok, %{kind: :call, author: "Sam Cole", copy: :sent} = said} =
             run(:add_message, call, ctx, admin)

    assert said.recorded_by
    assert said.copy_sent_to == sam.email
    assert said.said_at == ~U[2026-12-16 14:30:00.000000Z]
    assert_receive {:email, %{subject: "What you said on a call on 16 Dec"}}

    assert {:ok, %{copy: :none, copy_sent_to: nil}} =
             run(
               :add_message,
               %{
                 on: "person",
                 id: "Sam Cole",
                 kind: :meeting,
                 author: "Sam Cole",
                 body: "Summer."
               },
               ctx
             )

    assert {:ok, %{copy: :none}} =
             run(:add_message, %{on: "person", id: "Sam Cole", body: "Prefers a call."}, ctx)

    assert {:ok, %{count: 3}} =
             run(:list_messages, %{on: "person", id: "Sam Cole", which: "said"}, ctx)

    assert {:ok, %{count: 2, messages: messages}} =
             run(:list_messages, %{on: "person", id: "Sam Cole", which: "about"}, ctx)

    assert Enum.map(messages, & &1.body) == ["Summer.", "Prefers a call."]
    assert {:ok, %{count: 4}} = run(:list_messages, %{on: "person", id: "Sam Cole"}, ctx)
  end

  test "the assistant's own word is never mailed as someone's", ctx do
    {:ok, _sam} =
      People.create(ctx.tenant.id, Alternera.SystemActor.new(), %{
        name: "Sam Cole",
        email: "sam#{System.unique_integer([:positive])}@example.com"
      })

    assert {:ok, %{kind: :assistant, copy: :none}} =
             run(
               :add_message,
               %{
                 on: "request",
                 id: ctx.request.id,
                 kind: :call,
                 author: "Sam Cole",
                 copy: true,
                 body: "Made up."
               },
               ctx,
               as_assistant(ctx.actor)
             )

    # The setup's own mail (the key user's confirmation) is not a copy.
    refute_received {:email, %{subject: "What you said" <> _}}
  end

  test "the assistant writes as itself and its suggestions wait for a person", ctx do
    assistant = as_assistant(ctx.actor)

    assert {:ok, %{id: id, kind: :assistant, author: "Assistant"}} =
             run(
               :add_message,
               %{on: "request", id: ctx.request.id, body: "I read the mail."},
               ctx,
               assistant
             )

    assert {:ok, %{suggestions: [%{"state" => "open", "answer" => "error_handling"}]}} =
             run(
               :suggest_answers,
               %{message: id, suggestions: [%{"answer" => "error_handling", "value" => "Retry"}]},
               ctx,
               assistant
             )

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.actor, ctx.request.id)
    refute Map.has_key?(request.answers, "error_handling")
  end

  test "pages are written, changed and read; a text file's content is read", ctx do
    assistant = as_assistant(ctx.actor)

    assert {:ok, %{id: page, drafted: true, origin: "Drafted by the assistant"}} =
             run(
               :write_page,
               %{on: "system", id: "erp", name: "Runbook", body: "Restart it."},
               ctx,
               assistant
             )

    assert {:ok, %{name: "Runbook v2"}} =
             run(:write_page, %{page: page, name: "Runbook v2"}, ctx, assistant)

    assert {:ok, %{text: "Restart it."}} = run(:read_document, %{document: page}, ctx)

    {:ok, file} =
      Threads.upload(ctx.tenant.id, ctx.actor, {:system, ctx.erp.id}, %{
        name: "a.json",
        media_type: "application/json",
        data: "{}"
      })

    assert {:ok, %{text: "{}"}} = run(:read_document, %{document: file.id}, ctx)
    assert {:ok, %{count: 2}} = run(:list_documents, %{on: "system", id: "erp"}, ctx)
  end
end
