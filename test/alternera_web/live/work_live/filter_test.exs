defmodule AlterneraWeb.WorkLive.FilterTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.WorkLive.Filter

  @me %{id: "me"}
  @today ~D[2026-12-21]
  @ctx %{user: @me, can_admin: false, stale: MapSet.new(), today: @today}

  defp request(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        title: "A request",
        answers: %{},
        status: :draft,
        version: 1,
        built_version: nil,
        requester_id: "me",
        assignee_id: nil,
        intake_type_id: "type-a",
        intake_type: %{id: "type-a", name: "New integration"},
        systems: [],
        system_ids: []
      },
      attrs
    )
  end

  defp task(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        title: "A task",
        state: :not_started,
        due_on: nil,
        for_assistant: false,
        assignee_user_id: "me",
        created_by_id: "me",
        system_id: nil,
        system: nil,
        intake: nil
      },
      attrs
    )
  end

  test "from_params keeps known keys and values, mine by default" do
    assert Filter.from_params(%{"whose" => "nobody", "wanted" => "soon", "x" => "1"}) ==
             Filter.empty()

    assert %{"whose" => "waiting", "q" => "erp"} =
             Filter.from_params(%{"whose" => "waiting", "q" => "erp"})
  end

  test "from_params drops what the tab does not offer" do
    params = %{"whose" => "waiting", "state" => "open", "type" => "t", "q" => "erp"}
    assert Filter.from_params(params) == Map.merge(Filter.empty(), params)
    assert Filter.from_params(params, "tasks") == %{Filter.empty() | "q" => "erp"}

    assert %{"state" => "done"} = Filter.from_params(%{"state" => "done"}, "tasks")
    assert %{"state" => ""} = Filter.from_params(%{"state" => "done"}, "requests")
  end

  test "to_query leaves out the defaults and names the Tasks tab" do
    assert Filter.to_query(Filter.empty(), "requests") == %{}

    assert Filter.to_query(Filter.from_params(%{"whose" => "everyone", "q" => "a"}), "tasks") ==
             %{"whose" => "everyone", "q" => "a", "list" => "tasks"}

    assert Filter.count(Filter.from_params(%{"whose" => "everyone", "state" => "open"})) == 2
  end

  test "request_filters become the database filters of the list" do
    ctx = %{@ctx | stale: MapSet.new(["s1"]), can_admin: true}

    assert Filter.request_filters(Filter.empty(), ctx) == %{
             whose: {:mine, "me", true},
             search: "",
             status: "",
             intake_type_id: "",
             system_id: "",
             wanted: nil
           }

    params = %{
      "whose" => "waiting",
      "q" => "erp",
      "state" => "open",
      "type" => "t",
      "system" => "s",
      "wanted" => "week"
    }

    assert Filter.request_filters(Filter.from_params(params), ctx) == %{
             whose: {:waiting, "me", true, ["s1"]},
             search: "erp",
             status: "open",
             intake_type_id: "t",
             system_id: "s",
             wanted: {"week", @today}
           }

    assert Filter.request_filters(Filter.from_params(params), ctx, true) == %{
             whose: {:waiting, "me", true, ["s1"]}
           }

    everyone = Filter.from_params(%{"whose" => "everyone"})
    assert Filter.request_filters(everyone, ctx, true) == %{whose: nil}
  end

  test "waiting groups a request by who it waits for" do
    assert Filter.waiting(request(%{}), @ctx) == :you
    assert Filter.waiting(request(%{requester_id: "them"}), @ctx) == :others
    assert Filter.waiting(request(%{status: :in_progress}), @ctx) == :building
    assert Filter.waiting(request(%{status: :built, built_version: 1}), @ctx) == :closed
    stale = request(%{status: :built, built_version: 1})
    assert Filter.waiting(stale, %{@ctx | stale: MapSet.new([stale.id])}) == :you
  end

  test "request options list every status, the types and the systems" do
    types = [%{id: "b", name: "b type"}, %{id: "a", name: "A type"}]
    options = Filter.request_options(types, [%{id: "erp", name: "ERP"}])

    assert [{"Open", "open"}, {"Draft", "draft"} | _] = options.states
    assert options.types == [{"A type", "a"}, {"b type", "b"}]
    assert options.systems == [{"ERP", "erp"}]
  end

  test "tasks: whose, search, state, system and due; type does not apply" do
    erp = %{id: "erp", name: "ERP"}

    mine =
      task(%{title: "Map the fields", system_id: "erp", system: erp, due_on: ~D[2026-12-20]})

    theirs = task(%{title: "Get a key", assignee_user_id: "them", state: :done})
    assistant = task(%{for_assistant: true, assignee_user_id: nil, due_on: ~D[2026-12-23]})
    all = [mine, theirs, assistant]
    keep = &Filter.keep_tasks(all, Filter.from_params(&1, "tasks"), @me, @today)

    assert keep.(%{}) == [mine, assistant]
    assert keep.(%{"whose" => "waiting"}) == [mine, assistant]
    assert keep.(%{"whose" => "everyone", "q" => "erp"}) == [mine]
    assert keep.(%{"whose" => "everyone", "state" => "done"}) == [theirs]
    assert keep.(%{"whose" => "everyone", "system" => "erp"}) == [mine]
    assert keep.(%{"whose" => "everyone", "wanted" => "overdue"}) == [mine]
    assert keep.(%{"whose" => "everyone", "wanted" => "week"}) == [assistant]
    assert keep.(%{"whose" => "everyone", "type" => "type-a"}) == all

    options = Filter.task_options([erp])
    assert Enum.map(options.states, &elem(&1, 1)) == ~w(not_started working waiting done)
    assert options.systems == [{"ERP", "erp"}]
  end
end
