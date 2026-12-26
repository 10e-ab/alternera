defmodule AlterneraWeb.RequestLive.BuilderTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.RequestLive.Builder

  describe "parse_estimate/1" do
    test "reads working days, weeks and months, and hours and minutes" do
      assert Builder.parse_estimate("1 week") == {:ok, 2400}
      assert Builder.parse_estimate("2 Months") == {:ok, 19_200}
      assert Builder.parse_estimate("3 working days") == {:ok, 1440}
      assert Builder.parse_estimate("1,5 d") == {:ok, 720}
      assert Builder.parse_estimate("4 h") == {:ok, 240}
      assert Builder.parse_estimate("1 h 30") == {:ok, 90}
      assert Builder.parse_estimate("45 min") == {:ok, 45}
    end

    test "refuses what it cannot read, nothing and nought" do
      assert Builder.parse_estimate("soon") == :error
      assert Builder.parse_estimate("") == :error
      assert Builder.parse_estimate("0 days") == :error
      assert Builder.parse_estimate("2 fortnights") == :error
    end
  end

  describe "asked_sections/2" do
    @fields [
      %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"},
      %{"key" => "auth", "label" => "Authentication", "type" => "short_text"}
    ]

    defp request(attrs \\ %{}) do
      Map.merge(
        %{
          answers: %{},
          systems: [],
          flows: [],
          data_rows: [],
          scenario_changes: [],
          section_checks: %{},
          estimate: nil,
          spec_id: nil,
          intake_type_version: %{fields: @fields}
        },
        attrs
      )
    end

    defp keys(request, context \\ %{}),
      do: request |> Builder.asked_sections(context) |> Enum.map(&elem(&1, 0))

    test "the request itself is always asked about, and alone when nothing else is said" do
      assert keys(request()) == ["request"]
    end

    test "each other section is asked about once the request says something there" do
      assert keys(request(%{flows: [%{"name" => "Orders"}]})) == ["request", "systems"]
      assert keys(request(%{scenario_changes: [%{"kind" => "added"}]})) == ["request", "features"]
      assert keys(request(%{answers: %{"auth" => "A key"}})) == ["request", "technical"]
      # An answer on another tab is not a technical one.
      assert keys(request(%{answers: %{"purpose" => "Orders"}})) == ["request"]
      assert keys(request(), %{counts: %{messages: 3, documents: 1}}) == ["request", "files"]
    end

    test "a request that names a spec is asked about Landscape only when it differs from it" do
      spec = %{id: "s", name: "Sales"}
      same = %{systems: [], flows: [], data_rows: [], kept: []}
      held = request(%{spec_id: "s", systems: [%{"id" => "a"}]})

      assert keys(held, %{spec_marks: %{spec: spec, changes: same}}) == ["request"]

      changed = %{same | flows: [%{id: "f", name: "Orders", change: :added}]}
      assert keys(held, %{spec_marks: %{spec: spec, changes: changed}}) == ["request", "systems"]

      # What it changes could not be read: asked about, not passed over.
      assert keys(held, %{spec_marks: %{spec: spec, changes: nil}}) == ["request", "systems"]
    end

    test "nothing is asked about when the requester builds it themselves" do
      filled = %{flows: [%{"name" => "Orders"}], answers: %{"auth" => "A key"}}

      own = request(Map.merge(filled, %{requester_id: "u1", assignee_id: "u1"}))
      assert Builder.same_person?(own, %{})
      assert keys(own) == []
      assert Builder.check_cards(own, []) == []
      assert Builder.left_out_note(own, [], %{}) == nil
      # Neither the sections' lines nor one for the estimate, which is optional.
      assert [{"flows", true, _}] = Builder.checklist(own, [], [])
      assert Builder.ready?(own, [], [])

      # No builder yet and nobody moved it on: a requester who builds is
      # taken to build it, whoever reads the page.
      unassigned =
        request(Map.merge(filled, %{requester_id: "u1", assignee_id: nil, status: :submitted}))

      builds = %{requester_builds: true}
      asks = %{requester_builds: false}

      # The reader's own answer when they asked for it, else the
      # requester's role among the members.
      members = [%{id: "u1", role: :developer}, %{id: "u3", role: :log_viewer}]
      assert Builder.requester_builds?(unassigned, %{id: "u1"}, true, [])
      refute Builder.requester_builds?(unassigned, %{id: "u1"}, false, members)
      assert Builder.requester_builds?(unassigned, %{id: "u2"}, true, members)
      refute Builder.requester_builds?(%{requester_id: "u3"}, %{id: "u2"}, true, members)

      assert keys(unassigned, builds) == []
      refute Builder.same_person?(unassigned, asks)
      refute Builder.same_person?(unassigned, %{})

      # Once someone moved it on, it goes by who did: the requester alone,
      # or somebody else.
      moved = fn actor ->
        Map.put(unassigned, :events, [
          %{kind: :status, to_status: :submitted, actor_id: "u1"},
          %{kind: :status, to_status: :in_progress, actor_id: actor}
        ])
      end

      assert Builder.same_person?(moved.("u1"), asks)
      refute Builder.same_person?(moved.("u2"), builds)

      # A draft is nobody's to build yet.
      refute Builder.same_person?(Map.put(unassigned, :status, :draft), builds)

      # Built by someone else.
      other = request(Map.merge(filled, %{requester_id: "u1", assignee_id: "u2"}))

      assert keys(other, %{requester_builds: true}) == [
               "request",
               "systems",
               "technical"
             ]
    end

    test "the counts and the line under the cards go by the sections asked about" do
      request =
        request(%{
          flows: [%{"name" => "Orders"}],
          section_checks: %{
            "request" => %{"state" => "checked"},
            "technical" => %{"state" => "checked"},
            "files" => %{"state" => "asked"}
          }
        })

      asked = Builder.asked_sections(request, %{})
      assert Builder.checked_count(request, asked) == 1

      assert [{"sections", false, "1 of 2 sections checked"}, {"questions", false, _} | _] =
               Builder.checklist(request, [], asked)

      assert Builder.check_target("sections", request, asked) == {"check", "check-systems"}
      assert Builder.check_target("questions", request, asked) == {"check", "check-files"}
      assert Builder.check_target("flows", request, asked) == {"systems", "request-flows"}
      # An estimate is optional: no line for it unless the requester asked
      # for one, and then it holds once it is accepted as it stands.
      refute Enum.any?(Builder.checklist(request, [], asked), &(elem(&1, 0) == "estimate"))

      wanted = Map.merge(request, %{estimate_wanted: true, estimate_accepted: nil})
      line = fn request -> List.keyfind(Builder.checklist(request, [], asked), "estimate", 0) end

      assert {"estimate", false, "Estimate accepted by the requester"} = line.(wanted)
      assert Builder.check_target("estimate", wanted, asked) == {"plan", "estimate-until"}

      given = %{wanted | estimate: %{"until" => "5 days"}}
      assert {"estimate", false, _} = line.(given)
      assert Builder.check_target("estimate", given, asked) == nil

      accepted = %{given | estimate_accepted: %{"estimate" => %{"until" => "5 days"}}}
      assert {"estimate", true, _} = line.(accepted)
      assert {"estimate", false, _} = line.(%{accepted | estimate: %{"until" => "8 days"}})

      # Asked for by whoever builds it: nothing to accept.
      refute List.keyfind(Builder.checklist(wanted, [], []), "estimate", 0)

      # Documents has a question waiting, so it keeps its card.
      assert Enum.map(Builder.check_cards(request, asked), &elem(&1, 0)) ==
               ["request", "systems", "files"]

      assert Builder.left_out_note(request, asked, %{}) ==
               "Not asked about: Technical details, which this request leaves empty; Features, which it does not change."

      assert Builder.left_out_note(request(), [{"request", "The request"}], %{
               spec_marks: %{spec: %{id: "s", name: "Sales"}, changes: nil}
             }) ==
               "Not asked about: Technical details and Documents and examples, which this request leaves empty; Landscape, which it leaves as the spec has it; Features, which it does not change."
    end
  end
end
