defmodule Alternera.Mcp.RequestMovesTest do
  @moduledoc """
  A request taken from start to built over MCP alone, as a client's script
  does (plan 072): its type found by a 16-character key, an owner's yes
  recorded or gone without, a client linked to the result, and the brief
  of a built request.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures, only: [proven!: 2]

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.IntakeTools
  alias Alternera.Mcp.WorkTools
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.member_with_key(tenant, :tenant_admin)
    ctx = %{tenant: tenant, admin: admin}

    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)

    # Nobody has listed the tenant's types, and the key is 16 characters,
    # which `Ecto.UUID.cast/1` alone takes for a raw id.
    {:ok, %{id: id}} =
      run(ctx, IntakeTools, :create_request, %{type: "new-api-consumer", title: "Orders"})

    {:ok, intake} = Submissions.get(tenant.id, admin, id)

    {:ok, intake} =
      Submissions.save(intake, admin, %{
        systems: [%{"id" => erp.id, "role" => "receives"}],
        flows: [%{"name" => "Order to ERP", "starts_when" => "An order is paid."}]
      })

    # Submitted, as version 1, with its answers empty: they are not what is
    # tested here.
    {:ok, _} =
      intake
      |> Ecto.Changeset.change(status: :submitted, version: 1, decision_version: 1)
      |> Alternera.Repo.update()

    {:ok, Map.merge(ctx, %{erp: erp, sam: sam, id: id})}
  end

  defp run(ctx, tools, action, args, actor \\ nil) do
    tools
    |> Ash.ActionInput.for_action(action, args, actor: actor || ctx.admin, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp move(ctx, args, actor \\ nil),
    do: run(ctx, IntakeTools, :change_request_status, Map.put(args, :request, ctx.id), actor)

  defp plan(ctx, args, actor \\ nil),
    do: run(ctx, WorkTools, :plan_request, Map.put(args, :request, ctx.id), actor)

  defp request(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.id)
    request
  end

  defp told(ctx) do
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})
    Enum.map(messages, & &1.body)
  end

  defp as_assistant(actor) do
    key = Map.put(actor.__metadata__.api_key, :conversation_id, Ecto.UUID.generate())
    Map.put(actor, :__metadata__, Map.put(actor.__metadata__, :api_key, key))
  end

  test "a person records an owner's yes, and the request is approved", ctx do
    assert {:error, error} = move(ctx, %{to: :approved})
    assert Exception.message(error) =~ "Sam Cole has not said yes for ERP"

    yeses = [%{"system" => "erp", "note" => "On the phone"}]

    assert {:error, error} = plan(ctx, %{yeses: yeses}, as_assistant(ctx.admin))
    assert Exception.message(error) =~ "the assistant may not record an owner's yes"

    {:ok, _} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "bank", name: "Bank"})

    # A refused yes saves nothing of the call.
    assert {:error, error} = plan(ctx, %{decisions: "Agreed.", yeses: [%{"system" => "bank"}]})
    assert Exception.message(error) =~ "nobody is asked for a yes"
    assert request(ctx).decisions == nil

    for system <- [nil, "", 7] do
      assert {:error, error} = plan(ctx, %{yeses: [%{"system" => system}]})
      assert Exception.message(error) =~ "each yes names its system"
    end

    # Nor do two for one system, by key and by id.
    twice = yeses ++ [%{"system" => ctx.erp.id, "note" => "By mail"}]
    assert {:error, error} = plan(ctx, %{yeses: twice})
    assert Exception.message(error) =~ "ERP is named twice in yeses"
    assert request(ctx).yeses in [nil, %{}]

    assert {:ok, %{yeses: kept}} = plan(ctx, %{yeses: yeses})
    assert %{"note" => "On the phone", "by" => _, "at" => _} = kept[ctx.erp.id]
    assert {:ok, %{status: :approved}} = move(ctx, %{to: :approved})
  end

  test "without_yes approves with the reason and tells the owner", ctx do
    args = %{to: :approved, without_yes: "Sam is away"}

    assert {:error, error} = move(ctx, args, as_assistant(ctx.admin))
    assert Exception.message(error) =~ "the assistant may not approve"

    assert {:error, error} = move(ctx, %{args | to: :declined})
    assert Exception.message(error) =~ "goes with a move to approved"
    assert {request(ctx).yes_waived, told(ctx)} == {nil, []}

    assert {:ok, %{status: :approved}} = move(ctx, args)
    assert request(ctx).yes_waived["reason"] == "Sam is away"
    assert [body] = told(ctx)
    assert body =~ "without your yes: Sam is away"
  end

  test "built is refused until a person has agreed on what proves its scenarios", ctx do
    {:ok, _} = move(ctx, %{to: :approved, without_yes: "Sam is away"})
    row = %{"kind" => "added", "feature" => "Orders", "text" => "Paid orders", "note" => "Seen"}

    # Nothing the tool is given says that a person agreed.
    row = Map.merge(row, %{"standing" => "proven", "agreement" => %{"by" => ctx.admin.id}})
    {:ok, _} = plan(ctx, %{scenarios: [row]})

    details = fn ->
      {:ok, %{scenario_tests: [row]}} =
        run(ctx, IntakeTools, :get_request, %{request: ctx.id})

      row
    end

    assert %{standing: :note_waiting, agreed_by: nil} = details.()

    for actor <- [ctx.admin, as_assistant(ctx.admin)] do
      assert {:error, _} = move(ctx, %{to: :built}, actor)
      assert request(ctx).status == :approved
    end

    assert {:error, error} = move(ctx, %{to: :built})
    assert Exception.message(error) =~ ~s(the scenario "Paid orders" is not proven yet)

    # The same person, signed in instead of by their key.
    person = %{ctx.admin | __metadata__: Map.delete(ctx.admin.__metadata__, :api_key)}
    proven!(request(ctx), person)
    assert %{standing: :proven_by_note, agreed_by: name} = details.()
    assert name == Submissions.user_name(person)
    assert {:ok, %{status: :built}} = move(ctx, %{to: :built})
  end

  test "a refused without_yes keeps no reason and tells nobody", ctx do
    {:ok, erp} = Systems.update(ctx.erp, ctx.admin, %{requires_yes: true})

    assert {:error, error} = move(ctx, %{to: :approved, without_yes: "In a hurry"})
    assert Exception.message(error) =~ "ERP needs Sam Cole's yes"
    assert {request(ctx).yes_waived, told(ctx)} == {nil, []}

    # Nor does a later plain approval go on that reason.
    {:ok, _} = Systems.update(erp, ctx.admin, %{requires_yes: false})
    assert {:error, error} = move(ctx, %{to: :approved})
    assert Exception.message(error) =~ "Sam Cole has not said yes for ERP"
  end

  test "a reason saved before the move fails is taken back", ctx do
    test = self()
    handler = "request-moves-#{ctx.id}"

    # Each write of the reason, so the test knows that it was saved first.
    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measured, %{query: query}, _config ->
        if self() == test and query =~ ~r/^UPDATE "intakes".*"yes_waived"/s,
          do: send(test, :reason_written)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # The reason has no limit; the note of the move, which holds it, has.
    reason = String.duplicate("a", 4000)
    assert {:error, _} = move(ctx, %{to: :approved, without_yes: reason})

    assert_received :reason_written
    assert_received :reason_written
    assert %{status: :submitted, yes_waived: nil} = request(ctx)
    assert told(ctx) == []
  end

  test "a client is linked, and a built request's brief asks nothing", ctx do
    TestHelpers.create_client(ctx.tenant, %{display_name: "Orders client"})

    assert {:ok, %{name: "Orders client"}} =
             run(ctx, IntakeTools, :link_request, %{
               request: ctx.id,
               kind: :client,
               target: "Orders client"
             })

    brief = fn ->
      {:ok, %{markdown: text}} =
        run(ctx, IntakeTools, :get_request, %{request: ctx.id, format: "brief"})

      text
    end

    assert brief.() =~ "## Unanswered"
    assert brief.() =~ "Starts when: An order is paid."
    refute brief.() =~ "paid.."

    {:ok, _} = move(ctx, %{to: :approved, without_yes: "Sam is away"})
    {:ok, _} = move(ctx, %{to: :built, note: "It runs."})
    refute brief.() =~ "## Unanswered"
    assert brief.() =~ "Client: Orders client"
  end
end
