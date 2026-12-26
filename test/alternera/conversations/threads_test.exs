defmodule Alternera.Conversations.ThreadsTest do
  @moduledoc """
  Messages and documents (plan 072 phase 4): one subject each, what a
  request, a system and a person show, suggestions applied as an answer's
  source and dropped when the answer changes by hand, pages drafted by the
  assistant, the brief that follows its request, and who may delete.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Orders", source_text: "Please move the orders."},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    %{tenant: tenant, admin: admin, erp: erp, request: request}
  end

  defp assistant(user, conversation_id \\ Ecto.UUID.generate()) do
    Map.put(user, :__metadata__, %{
      api_key: %{conversation_id: conversation_id, role: :tenant_admin}
    })
  end

  test "a message is on one subject, and a request's shows on the systems it names", ctx do
    {:ok, _} = Threads.record_source(ctx.request, ctx.admin)

    {:ok, _} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        body: "Down on Sundays."
      })

    assert {:error, _} =
             Ash.create(
               Alternera.Conversations.Message,
               %{body: "Nowhere"},
               action: :add,
               actor: ctx.admin,
               tenant: ctx.tenant.id
             )

    {:ok, [source]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert source.kind == :pasted
    assert source.on == nil

    {:ok, on_system} = Threads.messages(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id})
    assert Enum.map(on_system, & &1.body) == ["Please move the orders.", "Down on Sundays."]
    assert [%{on: %{title: "Orders"}}, %{on: nil}] = on_system

    assert %{messages: 2, documents: 0} =
             Threads.counts(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id})
  end

  test "what a person said shows on their page", ctx do
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})

    {:ok, _} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :mail,
        body: "Fine by us.",
        author_name: "Sam Cole",
        author_person_id: sam.id,
        subject: "Re: Orders"
      })

    {:ok, [said]} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, sam.id})
    assert said.body == "Fine by us."
    assert said.on.title == "Orders"
  end

  test "a person's name of 16 characters is not taken for an id", ctx do
    name = "Alexandra Bergen"
    assert byte_size(name) == 16
    {:ok, person} = People.create(ctx.tenant.id, ctx.admin, %{name: name})

    assert {:ok, message, _copy} =
             Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
               how: :mail,
               name: name,
               body: "Go ahead."
             })

    assert message.author_person_id == person.id
  end

  test "an applied suggestion sets the answer and keeps the message as its source", ctx do
    {:ok, message} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :mail,
        body: "Retry later."
      })

    assert {:error, _} =
             Threads.suggest(message, assistant(ctx.admin), [
               %{"answer" => "no_such", "value" => "x"}
             ])

    # A day it starts on that is not a date is refused, not taken as today.
    assert {:error, error} =
             Threads.suggest(message, assistant(ctx.admin), [
               %{"answer" => "error_handling", "value" => "x", "starts_on" => "next Monday"}
             ])

    assert error =~ "starts_on must be a date"

    # A day with spaces round it is stored as the date it reads as, so
    # applying it reads it the same way.
    {:ok, spaced} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{body: "Later"})

    {:ok, spaced} =
      Threads.suggest(spaced, assistant(ctx.admin), [
        %{"answer" => "error_handling", "value" => "x", "starts_on" => " 2099-12-25 "},
        %{"answer" => "error_handling", "value" => "y", "starts_on" => " "}
      ])

    assert ["2099-12-25", nil] = Enum.map(spaced.suggestions, & &1["starts_on"])

    {:ok, message} =
      Threads.suggest(message, assistant(ctx.admin), [
        %{
          "answer" => "error_handling",
          "value" => "Keep the order and try again later.",
          "reason" => "Sam's mail"
        }
      ])

    [suggestion] = message.suggestions
    assert suggestion["state"] == "open"

    {:ok, message} = Threads.apply_suggestion(message, ctx.admin, suggestion["id"])
    assert [%{"state" => "applied"}] = message.suggestions

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.answers["error_handling"] == "Keep the order and try again later."
    assert request.answer_sources == %{"error_handling" => message.id}

    assert {:error, _} = Threads.apply_suggestion(message, ctx.admin, suggestion["id"])

    {:ok, request} =
      Submissions.save(request, ctx.admin, %{
        answers: Map.put(request.answers, "error_handling", "Stop.")
      })

    assert request.answer_sources == %{}
  end

  test "a reply answers a message of its own thread, one level deep", ctx do
    add = fn subject, attrs ->
      Threads.add_message(ctx.tenant.id, ctx.admin, subject, Map.put(attrs, :kind, :note))
    end

    {:ok, asked} = add.({:intake, ctx.request.id}, %{body: "Which queue?"})
    {:ok, answer} = add.({:intake, ctx.request.id}, %{body: "Orders.", reply_to_id: asked.id})
    assert answer.reply_to_id == asked.id

    # Not on another subject, not to a reply, not to a message that is not there.
    assert {:error, _} = add.({:system, ctx.erp.id}, %{body: "Here?", reply_to_id: asked.id})

    assert {:error, _} =
             add.({:intake, ctx.request.id}, %{body: "Deeper", reply_to_id: answer.id})

    assert {:error, _} =
             add.({:intake, ctx.request.id}, %{body: "Gone", reply_to_id: Ecto.UUID.generate()})
  end

  test "a dismissed suggestion changes nothing on the request", ctx do
    {:ok, message} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{body: "Maybe."})

    {:ok, message} =
      Threads.suggest(message, assistant(ctx.admin), [
        %{"answer" => "priority", "value" => "High"}
      ])

    [suggestion] = message.suggestions
    {:ok, message} = Threads.dismiss_suggestion(message, ctx.admin, suggestion["id"])
    assert [%{"state" => "dismissed"}] = message.suggestions
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    refute Map.has_key?(request.answers, "priority")
  end

  test "the assistant's message and page are marked as its own", ctx do
    {:ok, said} =
      Threads.add_message(ctx.tenant.id, assistant(ctx.admin), {:intake, ctx.request.id}, %{
        body: "I drafted it."
      })

    assert %{kind: :assistant, author_name: "Assistant"} = said

    {:ok, page} =
      Threads.write_page(ctx.tenant.id, assistant(ctx.admin), {:intake, ctx.request.id}, %{
        name: "Decision",
        body: "Keep the order."
      })

    assert page.drafted
    assert Threads.origin(page) == "Drafted by the assistant"

    {:ok, page} = Threads.edit_page(page, ctx.admin, %{body: "Keep it and retry."})
    refute page.drafted
    assert Threads.origin(page) == "Drafted by the assistant, then changed here"
  end

  test "files keep their bytes apart, and the brief follows its request", ctx do
    {:ok, file} =
      Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        name: "api.txt",
        media_type: "text/plain",
        data: "hello"
      })

    assert file.size == 5
    {:ok, read} = Threads.get_document(ctx.tenant.id, ctx.admin, file.id)
    assert %Ash.NotLoaded{} = read.data
    {:ok, %{data: "hello"}} = Threads.get_document_data(ctx.tenant.id, ctx.admin, file.id)

    assert {:error, _} =
             Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
               name: "empty",
               data: ""
             })

    {:ok, brief} = Threads.add_brief(ctx.tenant.id, ctx.admin, ctx.request)
    {:ok, text} = Threads.text(brief, ctx.admin)
    assert text =~ "# Orders"

    {:ok, _} = Submissions.save(ctx.request, ctx.admin, %{title: "Orders to the ERP"})
    {:ok, text} = Threads.text(brief, ctx.admin)
    assert text =~ "# Orders to the ERP"

    {:ok, docs} = Threads.documents(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id})
    assert Enum.map(docs, & &1.name) |> Enum.sort() == ["Brief: Orders", "api.txt"]
  end

  test "a member deletes their own message; only a tenant admin deletes another's", ctx do
    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")

    {:ok, admins} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{body: "Admin's."})

    {:ok, own} =
      Threads.add_message(ctx.tenant.id, viewer, {:intake, ctx.request.id}, %{body: "Mine."})

    assert {:error, _} = Threads.delete_message(admins, viewer)
    assert :ok = Threads.delete_message(own, viewer)
    assert :ok = Threads.delete_message(admins, ctx.admin)
  end
end
