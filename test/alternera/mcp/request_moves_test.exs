defmodule Alternera.Mcp.RequestMovesTest do
  @moduledoc """
  A request taken from start to done over MCP alone, as a client does
  (plan 072): a type whose key is 16 characters long, the review the move
  to approved waits for, an owner's yes recorded or gone without, a client
  linked to the result, the hand-over left in the request's conversation,
  and the brief of a done request.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.IntakeTools
  alias Alternera.Mcp.WorkTools
  alias Alternera.TestHelpers

  @fields [
    %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
    %{"key" => "peak", "label" => "Peak", "type" => "short_text"}
  ]

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.member_with_key(tenant, :tenant_admin)

    # 16 characters, which Ecto.UUID.cast/1 alone takes for a raw id.
    {:ok, %{key: "new-api-consumer"}} =
      run(
        IntakeTools,
        :save_intake_type,
        %{name: "New API consumer", key: "new-api-consumer", fields: @fields},
        tenant,
        admin
      )

    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)

    {:ok, %{id: id}} =
      run(
        IntakeTools,
        :start_intake,
        %{type: "new-api-consumer", title: "Orders to the ERP", answers: %{"purpose" => "Sync"}},
        tenant,
        admin
      )

    {:ok, _} =
      run(
        IntakeTools,
        :update_intake,
        %{
          intake: id,
          systems: [%{"id" => erp.id, "role" => "receives"}],
          flows: [%{"starts_when" => "An order is paid", "name" => "Order to ERP"}]
        },
        tenant,
        admin
      )

    {:ok, _} = run(IntakeTools, :submit_intake, %{intake: id}, tenant, admin)
    {:ok, tenant: tenant, admin: admin, erp: erp, sam: sam, id: id}
  end

  defp run(tools, action, args, tenant, actor) do
    tools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp intake(ctx, action, args, actor \\ nil),
    do: run(IntakeTools, action, args, ctx.tenant, actor || ctx.admin)

  defp work(ctx, action, args, actor \\ nil),
    do: run(WorkTools, action, args, ctx.tenant, actor || ctx.admin)

  defp as_assistant(actor) do
    key = Map.put(actor.__metadata__.api_key, :conversation_id, Ecto.UUID.generate())
    Map.put(actor, :__metadata__, Map.put(actor.__metadata__, :api_key, key))
  end

  defp review!(ctx) do
    {:ok, _} =
      work(ctx, :plan_request, %{
        request: ctx.id,
        checked: ~w(request systems technical files),
        estimate: %{"agent" => 120}
      })
  end

  defp approve(ctx, args \\ %{}),
    do: intake(ctx, :change_intake_status, Map.merge(%{intake: ctx.id, to: :approved}, args))

  defp message(error), do: Exception.message(error)

  test "a type is found by a 16-character key, and its id still works", ctx do
    assert {:ok, %{type: %{key: "new-api-consumer"}}} =
             intake(ctx, :get_intake, %{intake: ctx.id})

    assert {:ok, types} = intake(ctx, :list_intake_types, %{})
    %{id: type_id} = Enum.find(types.intake_types, &(&1.key == "new-api-consumer"))

    assert {:ok, %{status: :draft}} =
             intake(ctx, :start_intake, %{type: type_id, title: "By id"})
  end

  test "a shipped type is found by its key before anyone has listed the types" do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.member_with_key(tenant, :tenant_admin)

    assert {:ok, %{status: :draft}} =
             run(
               IntakeTools,
               :start_intake,
               %{type: "new-integration", title: "Orders"},
               tenant,
               admin
             )
  end

  test "approval waits for the owner's yes, which a person records, and the review", ctx do
    assert {:error, error} = approve(ctx)
    assert message(error) =~ "Sam Cole has not said yes for ERP"

    assert {:error, error} =
             work(
               ctx,
               :plan_request,
               %{request: ctx.id, yeses: [%{"system" => "erp"}]},
               as_assistant(ctx.admin)
             )

    assert message(error) =~ "the assistant may not record an owner's yes"

    {:ok, other} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "bank", name: "Bank"})

    assert {:error, error} =
             work(ctx, :plan_request, %{request: ctx.id, yeses: [%{"system" => other.id}]})

    assert message(error) =~ "no one who decides about"

    assert {:ok, %{yeses: yeses}} =
             work(ctx, :plan_request, %{
               request: ctx.id,
               yeses: [%{"system" => "erp", "note" => "On the phone"}]
             })

    assert %{"note" => "On the phone", "by" => _, "at" => _} = yeses[ctx.erp.id]

    assert {:error, error} = approve(ctx)
    assert message(error) =~ "Before it is approved: 0 of 4 sections checked"
    assert message(error) =~ "Estimate set"
    refute message(error) =~ "Flows written down"

    review!(ctx)
    assert {:ok, %{status: :approved}} = approve(ctx)
  end

  test "without_yes approves, keeps the reason and tells each owner; a person's move", ctx do
    review!(ctx)

    assert {:error, error} =
             intake(
               ctx,
               :change_intake_status,
               %{intake: ctx.id, to: :approved, without_yes: "Sam is away"},
               as_assistant(ctx.admin)
             )

    assert message(error) =~ "never submits it or changes its status"

    assert {:error, error} =
             intake(ctx, :change_intake_status, %{
               intake: ctx.id,
               to: :in_progress,
               without_yes: "Sam is away"
             })

    assert message(error) =~ "without_yes goes with a move to approved"

    # A blank reason is no reason: the yes is still missing.
    assert {:error, error} = approve(ctx, %{without_yes: "  "})
    assert message(error) =~ "Sam Cole has not said yes for ERP"

    assert {:ok, %{status: :approved}} = approve(ctx, %{without_yes: "Sam is away"})

    assert {:ok, [told]} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})
    assert told.body =~ "without your yes: Sam is away"
  end

  test "a refused waiver keeps no reason, so a plain approval still waits for the yes", ctx do
    assert {:error, error} = approve(ctx, %{without_yes: "Sam is away"})
    assert message(error) =~ "Before it is approved"
    assert {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.id)
    assert request.yes_waived == nil
    assert {:ok, []} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})

    review!(ctx)
    assert {:error, error} = approve(ctx)
    assert message(error) =~ "Sam Cole has not said yes for ERP"
  end

  test "a hand-over the flow refuses posts nothing", ctx do
    assert {:error, _} =
             intake(ctx, :change_intake_status, %{intake: ctx.id, to: :done, hand_over: "It runs"})

    assert {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.id})
    refute Enum.any?(messages, &(&1.body == "It runs"))
  end

  test "a client is linked, the hand-over is kept, and the done brief asks nothing", ctx do
    review!(ctx)
    {:ok, _} = approve(ctx, %{without_yes: "Sam is away"})
    {:ok, _} = intake(ctx, :change_intake_status, %{intake: ctx.id, to: :in_progress})

    TestHelpers.create_client(ctx.tenant, %{display_name: "Orders client"})

    assert {:ok, %{name: "Orders client"}} =
             intake(ctx, :link_intake, %{intake: ctx.id, kind: :client, target: "Orders client"})

    assert {:error, error} =
             intake(ctx, :change_intake_status, %{
               intake: ctx.id,
               to: :in_progress,
               hand_over: "Done"
             })

    assert message(error) =~ "hand_over goes with a move to done"

    assert {:ok, %{status: :done}} =
             intake(ctx, :change_intake_status, %{
               intake: ctx.id,
               to: :done,
               hand_over: "It runs: orders reach the ERP within a minute."
             })

    assert {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.id})
    assert Enum.any?(messages, &(&1.body == "It runs: orders reach the ERP within a minute."))

    assert {:ok, %{markdown: markdown}} =
             intake(ctx, :get_intake, %{intake: ctx.id, format: "brief"})

    assert markdown =~ "Client: Orders client"
    refute markdown =~ "## Unanswered"
    assert markdown =~ "- **Order to ERP**. Starts when: An order is paid."
  end
end
