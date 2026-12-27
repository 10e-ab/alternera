defmodule Alternera.Intakes.AssistantIntakeTest do
  @moduledoc """
  The assistant and intakes (spec 071): a conversation started or used on
  an intake's page holds that intake, what the conversation's key creates
  is linked to the intake's Result, the page context names the intake, and
  the assistant submits a request and starts building an approved one, and
  every other step is a person's.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.IntakeLinks
  alias Alternera.Assistant.PageContext
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers

  @fields [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true}]

  setup do
    tenant = TestHelpers.create_tenant()
    # A super admin may start a conversation in the test configuration.
    admin = TestHelpers.create_user(%{is_super_admin: true})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, type} = Types.create(tenant.id, admin, %{key: "request", name: "Request"}, @fields)
    {:ok, intake} = Submissions.start(tenant.id, admin, type.id, "Orders to ERP", %{})
    {:ok, tenant: tenant, admin: admin, intake: intake}
  end

  defp with_conversation_key(user, tenant, conversation_id) do
    key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: conversation_id}
    %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}
  end

  defp intake!(ctx), do: elem(Submissions.get(ctx.tenant.id, ctx.admin, ctx.intake.id), 1)

  test "a conversation started on an intake holds it", ctx do
    assert {:ok, conversation} =
             Conversations.start(ctx.admin, ctx.tenant.id, intake_id: ctx.intake.id)

    assert conversation.intake_id == ctx.intake.id
  end

  test "an intake of another tenant is not taken", ctx do
    other = TestHelpers.create_tenant()

    assert {:ok, conversation} =
             Conversations.start(ctx.admin, other.id, intake_id: ctx.intake.id)

    assert conversation.intake_id == nil
  end

  test "a conversation used on an intake's page keeps the first intake", ctx do
    {:ok, conversation} = Conversations.start(ctx.admin, ctx.tenant.id)
    assert conversation.intake_id == nil

    conversation = Conversations.attach_intake(conversation, ctx.admin, ctx.intake.id)
    assert conversation.intake_id == ctx.intake.id

    {:ok, other} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.intake.intake_type_id, "B", %{})

    assert Conversations.attach_intake(conversation, ctx.admin, other.id).intake_id ==
             ctx.intake.id
  end

  test "what the conversation creates is linked to its intake", ctx do
    {:ok, conversation} = Conversations.start(ctx.admin, ctx.tenant.id, intake_id: ctx.intake.id)
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})
    actor = with_conversation_key(ctx.admin, ctx.tenant, conversation.id)

    assert IntakeLinks.link_created(actor, :pipeline, pipeline.id) == :ok

    assert [%{kind: :pipeline, target_id: target_id, target_name: "Orders", via: :assistant}] =
             intake!(ctx).links

    assert target_id == pipeline.id
  end

  test "nothing is linked for a key that is not a conversation's", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})
    assert IntakeLinks.link_created(ctx.admin, :pipeline, pipeline.id) == :none
    assert intake!(ctx).links == []
  end

  test "nothing is linked for a conversation with no intake", ctx do
    {:ok, conversation} = Conversations.start(ctx.admin, ctx.tenant.id)
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})
    actor = with_conversation_key(ctx.admin, ctx.tenant, conversation.id)
    assert IntakeLinks.link_created(actor, :pipeline, pipeline.id) == :none
  end

  test "the assistant submits and starts building once allowed, and takes no other step", ctx do
    actor = with_conversation_key(ctx.admin, ctx.tenant, Ecto.UUID.generate())

    assert {:ok, intake} =
             Submissions.save(intake!(ctx), actor, %{answers: %{"purpose" => "Send orders"}})

    # What `Mcp.IntakeTools` passes on once the user allowed the call.
    allowed = %{person_allowed: intake.id}
    other = %{person_allowed: Ecto.UUID.generate()}

    for context <- [%{}, other, %{person_allowed: true}] do
      assert {:error, error} = Submissions.submit(intake, actor, %{}, nil, nil, context)
      assert inspect(error) =~ "has not allowed this step"
    end

    assert {:ok, submitted} = Submissions.submit(intake, actor, %{}, nil, nil, allowed)

    for to <- [:approved, :declined] do
      assert {:error, error} = Submissions.transition(submitted, actor, to, nil, allowed)
      assert inspect(error) =~ "a person's"
    end

    # Not past the approval either.
    assert {:error, _} = Submissions.transition(submitted, actor, :in_progress, nil, allowed)
    assert {:ok, approved} = Submissions.transition(submitted, ctx.admin, :approved, nil)
    assert {:error, _} = Submissions.transition(approved, actor, :in_progress, nil)

    assert {:ok, started} =
             Submissions.transition(approved, actor, :in_progress, nil, allowed)

    assert started.status == :in_progress
    assert {:error, error} = Submissions.transition(started, actor, :built, nil, allowed)
    assert inspect(error) =~ "a person's"
  end

  test "the page context names the intake and how to read it", ctx do
    context = PageContext.new(tenant_id: ctx.tenant.id, intake_id: ctx.intake.id)
    message = PageContext.api_message(context, "Fill this in")
    assert message =~ "request #{ctx.intake.id}"
    assert message =~ "get_request"
    assert message =~ "Never submit"
  end
end
