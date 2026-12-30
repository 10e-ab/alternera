defmodule Alternera.Intakes.SpecChangeTest do
  @moduledoc """
  A request that changes a spec, against the database: it starts from the
  spec's landscape, its changes land in the spec when it is built, what
  the spec changed meanwhile is kept, building again brings only what
  changed since, and the spec's history says which request it was.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.Accounts.MemberName
  alias Alternera.Intakes.SpecChange
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.Specs.History
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, shop} = Systems.create(tenant.id, admin, %{key: "shop", name: "Web shop"})

    {:ok, spec} = Library.create(tenant.id, admin, %{name: "Sales quotations"})
    {:ok, _} = Library.link(tenant.id, admin, spec.id, :system, crm.id, role: "sends")
    {:ok, _} = Library.link(tenant.id, admin, spec.id, :system, erp.id, role: "receives")

    {:ok, create} =
      Library.put_flow(tenant.id, admin, spec.id, %{name: "Create", from: [crm.id], to: [erp.id]})

    {:ok, cancel} =
      Library.put_flow(tenant.id, admin, spec.id, %{name: "Cancel", from: [crm.id], to: [erp.id]})

    {:ok, quotation} =
      Library.put_data_row(tenant.id, admin, spec.id, %{what: "Quotation", from: "CRM", to: "ERP"})

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    %{
      tenant: tenant,
      admin: admin,
      crm: crm,
      erp: erp,
      shop: shop,
      spec: spec,
      create: create,
      cancel: cancel,
      quotation: quotation,
      type: type
    }
  end

  defp request!(ctx, title \\ "Quotations from the web shop") do
    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, title, %{}, spec_id: ctx.spec.id)

    request
  end

  defp save!(ctx, request, attrs) do
    {:ok, request} = Submissions.save(request, ctx.admin, attrs)
    request
  end

  # Draft to built, the shortest way the flow allows.
  defp build!(ctx, request) do
    request =
      if request.status == :draft do
        {:ok, request} = Submissions.submit(request, ctx.admin, %{})
        {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
        request
      else
        request
      end

    {:ok, request} = Submissions.transition(request, ctx.admin, :built)
    request
  end

  defp rebuild!(ctx, request, change) do
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)
    {:ok, %{intake: request}} = Versions.write(request, ctx.admin, change, [])
    {:ok, request} = Submissions.transition(request, ctx.admin, :built)
    request
  end

  defp view!(ctx) do
    {:ok, view} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    view
  end

  defp names(rows, key \\ "name"), do: Enum.map(rows, & &1[key])
  defp roles(view), do: Map.new(view.systems, &{&1.name, &1.role})

  # Entries are told apart by a second without a write.
  defp age(ctx) do
    for table <- ~w(specs_versions spec_scenarios_versions spec_links_versions) do
      Alternera.Repo.query!(
        "UPDATE #{table} SET version_inserted_at = version_inserted_at - interval '10 seconds' WHERE tenant_id = $1",
        [Ecto.UUID.dump!(ctx.tenant.id)]
      )
    end

    :ok
  end

  describe "starting" do
    test "a request that names a spec starts with its systems, flows and data rows", ctx do
      request = request!(ctx)

      assert request.spec_id == ctx.spec.id

      assert request.systems == [
               %{"id" => ctx.crm.id, "role" => "sends"},
               %{"id" => ctx.erp.id, "role" => "receives"}
             ]

      assert request.flows == [ctx.create, ctx.cancel]
      assert request.data_rows == [ctx.quotation]

      assert request.spec_base == %{
               "systems" => request.systems,
               "flows" => request.flows,
               "data_rows" => request.data_rows
             }

      {:ok, read} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
      assert SpecChange.spec(read) == %{id: ctx.spec.id, name: "Sales quotations"}

      assert {:ok, %{systems: [], flows: [], data_rows: [], kept: []}} =
               SpecChange.landscape_changes(read)
    end

    test "a spec of another tenant, or no spec at all, is refused", ctx do
      other = TestHelpers.create_tenant()
      stranger = member(other, "tenant_admin")
      {:ok, theirs} = Library.create(other.id, stranger, %{name: "Theirs"})

      for id <- [theirs.id, Ecto.UUID.generate()] do
        assert {:error, error} =
                 Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "X", %{}, spec_id: id)

        assert Exception.message(error) =~ "is not a spec of this tenant"
      end
    end

    test "a request without a spec starts empty and is built as before", ctx do
      {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "Plain")
      assert request.spec_id == nil
      assert request.flows == []
      assert request.spec_base == nil
      assert SpecChange.spec(request) == nil
      assert SpecChange.landscape_changes(request) == {:ok, nil}

      request = save!(ctx, request, %{flows: [%{"name" => "Alone"}]})
      assert [%{"name" => "Alone", "id" => id}] = request.flows
      assert is_binary(id)

      built = build!(ctx, request)
      assert built.status == :built
      assert names(view!(ctx).flows) == ["Create", "Cancel"]
    end

    test "rows that come back without their ids keep them", ctx do
      request = request!(ctx)

      request =
        save!(ctx, request, %{
          flows: [
            %{"name" => "Cancel", "from" => [ctx.crm.id], "to" => [ctx.erp.id]},
            %{"name" => "Create", "does" => "Makes a sales order"},
            %{"name" => "Brand new"}
          ]
        })

      assert [cancel, create, new] = request.flows
      assert cancel["id"] == ctx.cancel["id"]
      assert create["id"] == ctx.create["id"]
      assert new["id"] not in [ctx.cancel["id"], ctx.create["id"]]
    end
  end

  describe "landscape_changes/1" do
    test "says what the request adds, changes and removes, by row", ctx do
      request = request!(ctx)
      changed = Map.put(ctx.create, "does", "Makes a sales order")

      request =
        save!(ctx, request, %{
          systems: [
            %{"id" => ctx.crm.id, "role" => "sends_receives"},
            %{"id" => ctx.shop.id, "role" => "sends"}
          ],
          flows: [changed, %{"name" => "From the shop", "from" => [ctx.shop.id], "to" => []}],
          data_rows: []
        })

      [_, added] = request.flows

      assert {:ok, changes} = SpecChange.landscape_changes(request)

      assert changes.flows == [
               %{id: added["id"], name: "From the shop", change: :added},
               %{id: ctx.create["id"], name: "Create", change: :changed},
               %{id: ctx.cancel["id"], name: "Cancel", change: :removed}
             ]

      assert changes.data_rows == [
               %{id: ctx.quotation["id"], name: "Quotation", change: :removed}
             ]

      # The ERP is off the request, but the request's own Create still goes to it.
      assert changes.systems == [
               %{id: ctx.shop.id, name: "Web shop", change: :added},
               %{id: ctx.crm.id, name: "CRM", change: :changed}
             ]

      assert changes.kept == [
               "The system ERP stays, though the request removed it: the spec's flow Create still names it."
             ]

      request = save!(ctx, request, %{flows: [Map.put(changed, "to", [])]})
      assert {:ok, %{systems: systems, kept: []}} = SpecChange.landscape_changes(request)
      assert %{id: ctx.erp.id, name: "ERP", change: :removed} in systems
    end

    test "leaves out what the spec gained or changed that the request did not touch", ctx do
      request = request!(ctx)

      {:ok, _} = Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, %{name: "Gained"})

      {:ok, _} =
        Library.put_flow(
          ctx.tenant.id,
          ctx.admin,
          ctx.spec.id,
          Map.put(ctx.cancel, "does", "Changed in the spec")
        )

      assert {:ok, %{systems: [], flows: [], data_rows: [], kept: []}} =
               SpecChange.landscape_changes(request)
    end
  end

  describe "building" do
    test "adds, changes and removes in the spec what the request did", ctx do
      request = request!(ctx)
      changed = Map.put(ctx.create, "does", "Makes a sales order")

      request =
        save!(ctx, request, %{
          systems: request.systems ++ [%{"id" => ctx.shop.id, "role" => "sends"}],
          flows: [changed, %{"name" => "From the shop", "from" => [ctx.shop.id], "to" => []}],
          data_rows: [Map.put(ctx.quotation, "note", "Daily"), %{"what" => "Customer"}]
        })

      built = build!(ctx, request)
      assert built.status == :built

      assert %{added: added, changed: changed_rows, removed: removed, kept: []} =
               built.__metadata__.spec_change

      assert Enum.map(added, &{&1.part, &1.name}) == [
               {:systems, "Web shop"},
               {:flows, "From the shop"},
               {:data_rows, "Customer"}
             ]

      assert Enum.map(changed_rows, &{&1.part, &1.name}) == [
               {:flows, "Create"},
               {:data_rows, "Quotation"}
             ]

      assert Enum.map(removed, &{&1.part, &1.name}) == [{:flows, "Cancel"}]

      view = view!(ctx)
      assert view.flows == request.flows
      assert view.data_rows == request.data_rows
      assert roles(view) == %{"CRM" => "sends", "ERP" => "receives", "Web shop" => "sends"}

      # The request now stands on the spec as it left it.
      assert built.spec_base["flows"] == view.flows
      assert built.spec_base["request"]["flows"] == request.flows

      assert {:ok, %{systems: [], flows: [], data_rows: [], kept: []}} =
               SpecChange.landscape_changes(built)
    end

    test "keeps what the spec gained and changed, and what it changed that the request removed",
         ctx do
      request = request!(ctx)
      tenant = ctx.tenant.id

      # Meanwhile, on the spec: a new flow, Cancel changed, Create changed.
      {:ok, _} = Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{name: "Gained"})

      {:ok, _} =
        Library.put_flow(tenant, ctx.admin, ctx.spec.id, Map.put(ctx.cancel, "does", "Spec's"))

      {:ok, _} =
        Library.put_flow(tenant, ctx.admin, ctx.spec.id, Map.put(ctx.create, "does", "Spec's"))

      # The request removes Cancel and changes Create.
      request =
        save!(ctx, request, %{flows: [Map.put(ctx.create, "does", "The request's")]})

      built = build!(ctx, request)

      assert [sentence] = built.__metadata__.spec_change.kept
      assert sentence =~ "The flow Cancel was changed in the spec since, so it stays"

      flows = view!(ctx).flows
      assert names(flows) == ["Create", "Cancel", "Gained"]
      # The request wins where both changed a row.
      assert Enum.map(flows, & &1["does"]) == ["The request's", "Spec's", nil]
    end

    test "a system the request removed stays while a flow of the spec names it", ctx do
      request = request!(ctx)

      # The request drops the ERP and every flow; the spec gains a flow to the ERP.
      {:ok, _} =
        Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, %{
          name: "Gained",
          to: [ctx.erp.id]
        })

      request =
        save!(ctx, request, %{
          systems: [%{"id" => ctx.crm.id, "role" => "sends"}],
          flows: []
        })

      built = build!(ctx, request)

      assert [sentence] = built.__metadata__.spec_change.kept

      assert sentence ==
               "The system ERP stays, though the request removed it: the spec's flow Gained still names it."

      view = view!(ctx)
      assert names(view.flows) == ["Gained"]
      assert Map.keys(roles(view)) == ["CRM", "ERP"]
    end

    test "a system the request removed is unlinked when nothing names it", ctx do
      request = request!(ctx)

      request =
        save!(ctx, request, %{systems: [%{"id" => ctx.crm.id, "role" => "between"}], flows: []})

      built = build!(ctx, request)
      assert built.__metadata__.spec_change.kept == []

      view = view!(ctx)
      assert roles(view) == %{"CRM" => "between"}
      # The data row names the ERP in words; it is the request's to remove.
      assert names(view.data_rows, "what") == ["Quotation"]
    end

    test "building again brings only what changed since", ctx do
      request = request!(ctx)
      request = save!(ctx, request, %{flows: [ctx.create, ctx.cancel, %{"name" => "Third"}]})
      built = build!(ctx, request)
      [_, _, third] = built.flows

      # On the spec, after the build: Third changed, a flow gained.
      {:ok, _} =
        Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, Map.put(third, "does", "Spec's"))

      {:ok, _} = Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, %{name: "Gained"})

      # The request goes on: Cancel goes, a fourth flow comes.
      rebuilt =
        rebuild!(ctx, built, %{"_flows" => [ctx.create, third, %{"name" => "Fourth"}]})

      assert %{added: [%{name: "Fourth"}], changed: [], removed: [%{name: "Cancel"}], kept: []} =
               rebuilt.__metadata__.spec_change

      flows = view!(ctx).flows
      assert names(flows) == ["Create", "Third", "Gained", "Fourth"]
      assert Enum.find(flows, &(&1["name"] == "Third"))["does"] == "Spec's"
    end

    test "a tenant admin who may not edit specs still builds, and the history says who and why",
         ctx do
      request = request!(ctx)
      age(ctx)
      request = save!(ctx, request, %{flows: [ctx.create, ctx.cancel, %{"name" => "Third"}]})
      build!(ctx, request)

      {:ok, [entry | _]} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id)

      assert entry.reason == %{
               request_id: request.id,
               request_name: "Quotations from the web shop"
             }

      assert History.reason_words(entry) == "from the request Quotations from the web shop"
      assert entry.who == MemberName.shown(ctx.admin)
      assert [%{kind: :flow_added, after: "Third"}] = entry.changes
    end

    test "a change by hand right after a request's is an entry of its own, without a reason",
         ctx do
      request = request!(ctx)
      age(ctx)
      request = save!(ctx, request, %{flows: [ctx.create, ctx.cancel, %{"name" => "Third"}]})
      build!(ctx, request)
      {:ok, _} = Library.put_flow(ctx.tenant.id, ctx.admin, ctx.spec.id, %{name: "By hand"})

      {:ok, [by_hand, from_request | _]} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id)
      assert by_hand.reason == nil
      assert History.reason_words(by_hand) == nil
      assert [%{after: "By hand"}] = by_hand.changes
      assert from_request.reason.request_id == request.id
    end

    test "what a request brought is undone as one entry", ctx do
      request = request!(ctx)
      age(ctx)

      request =
        save!(ctx, request, %{
          systems: request.systems ++ [%{"id" => ctx.shop.id, "role" => "sends"}],
          flows: [ctx.create, %{"name" => "From the shop", "from" => [ctx.shop.id]}]
        })

      build!(ctx, request)
      assert names(view!(ctx).flows) == ["Create", "From the shop"]

      {:ok, [entry | _]} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id)

      assert Enum.sort(Enum.map(entry.changes, & &1.kind)) == [
               :flow_added,
               :flow_removed,
               :linked
             ]

      assert {:ok, _notes} = Library.undo(ctx.tenant.id, ctx.admin, ctx.spec.id, entry)

      view = view!(ctx)
      assert names(view.flows) == ["Create", "Cancel"]
      assert Map.keys(roles(view)) == ["CRM", "ERP"]
    end

    test "a spec deleted meanwhile leaves the request buildable, with no spec", ctx do
      request = request!(ctx)
      request = save!(ctx, request, %{flows: [ctx.create]})
      :ok = Library.delete(ctx.tenant.id, ctx.admin, ctx.spec.id)

      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
      assert request.spec_id == nil
      assert SpecChange.spec(request) == nil

      built = build!(ctx, request)
      assert built.status == :built
      assert built.flows == [ctx.create]
    end

    test "a spec found gone at the build does not stop it: the request is built without it",
         ctx do
      request = request!(ctx)
      {:ok, request} = Submissions.submit(request, ctx.admin, %{})
      {:ok, approved} = Submissions.transition(request, ctx.admin, :approved)

      # The record still names a spec the tenant no longer has (the test
      # logger is off, so the warning is not asserted).
      {:ok, built} =
        Submissions.transition(%{approved | spec_id: Ecto.UUID.generate()}, ctx.admin, :built)

      assert built.status == :built
      assert built.spec_id == nil
      assert built.spec_base == nil
    end

    test "a write the spec refuses fails the move with a sentence, and nothing is written", ctx do
      request = request!(ctx)
      stranger = Ecto.UUID.generate()

      # A flow that names a system the request does not list, so the spec will not link it.
      request =
        save!(ctx, request, %{flows: [ctx.create, %{"name" => "Astray", "to" => [stranger]}]})

      {:ok, request} = Submissions.submit(request, ctx.admin, %{})
      {:ok, request} = Submissions.transition(request, ctx.admin, :approved)

      assert {:error, error} = Submissions.transition(request, ctx.admin, :built)
      message = Exception.message(error)
      assert message =~ "the request's changes could not be written to its spec"
      assert message =~ "name a system that is not linked to the spec"

      {:ok, still} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
      assert still.status == :approved
      assert names(view!(ctx).flows) == ["Create", "Cancel"]
    end

    test "a member who is no spec editor builds through the same write", ctx do
      # The transition is a tenant admin's; the write itself runs past the spec's policies.
      request = request!(ctx)
      request = save!(ctx, request, %{flows: [ctx.create]})
      {:ok, request} = Submissions.submit(request, ctx.admin, %{})
      {:ok, request} = Submissions.transition(request, ctx.admin, :approved)

      {:ok, built} =
        Ash.update(request, %{to: :built},
          action: :transition,
          actor: Alternera.SystemActor.new(),
          tenant: ctx.tenant.id
        )

      assert built.status == :built
      assert names(view!(ctx).flows) == ["Create"]

      {:ok, [entry | _]} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id)
      assert entry.reason.request_id == request.id
    end
  end

  describe "open_requests/3" do
    test "the spec's requests that are neither built nor declined, newest first", ctx do
      draft = request!(ctx, "A draft")
      {:ok, submitted} = Submissions.submit(request!(ctx, "Submitted"), ctx.admin, %{})

      {:ok, approved} = Submissions.submit(request!(ctx, "Approved"), ctx.admin, %{})
      {:ok, approved} = Submissions.transition(approved, ctx.admin, :approved)

      {:ok, working} = Submissions.submit(request!(ctx, "In progress"), ctx.admin, %{})
      {:ok, working} = Submissions.transition(working, ctx.admin, :approved)
      {:ok, working} = Submissions.transition(working, ctx.admin, :in_progress)

      _built = build!(ctx, request!(ctx, "Built"))

      {:ok, declined} = Submissions.submit(request!(ctx, "Declined"), ctx.admin, %{})
      {:ok, _declined} = Submissions.transition(declined, ctx.admin, :declined)

      assert {:ok, requests} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, ctx.spec.id)

      assert Enum.map(requests, & &1.id) == [working.id, approved.id, submitted.id, draft.id]
      assert Enum.map(requests, & &1.status) == [:in_progress, :approved, :submitted, :draft]
    end

    test "comes with what a card needs: the type, its version's fields and the requester", ctx do
      request!(ctx)

      assert {:ok, [request]} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, ctx.spec.id)
      assert request.intake_type.name == "Request"
      assert [%{"key" => "purpose"}] = request.intake_type_version.fields
      assert request.requester.id == ctx.admin.id
    end

    test "a built request changed since is not open here", ctx do
      built = build!(ctx, request!(ctx))
      {:ok, _} = Versions.write(built, ctx.admin, %{title: "Changed after it was built"}, [])

      assert {:ok, []} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, ctx.spec.id)
    end

    test "leaves out another spec's requests and those that name no spec", ctx do
      {:ok, other} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Customer master data"})
      mine = request!(ctx)

      {:ok, theirs} =
        Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "For the other", %{},
          spec_id: other.id
        )

      {:ok, _none} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "For no spec")

      assert {:ok, [%{id: id}]} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, ctx.spec.id)
      assert id == mine.id

      assert {:ok, [%{id: id}]} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, other.id)
      assert id == theirs.id
    end

    test "is read as the actor, within the tenant", ctx do
      request!(ctx)
      reader = member(ctx.tenant, "log_viewer")
      assert {:ok, [_one]} = SpecChange.open_requests(ctx.tenant.id, reader, ctx.spec.id)

      elsewhere = TestHelpers.create_tenant()
      stranger = member(elsewhere, "tenant_admin")

      # Another tenant has no such requests, and a stranger reads none here.
      assert {:ok, []} = SpecChange.open_requests(elsewhere.id, stranger, ctx.spec.id)
      assert {:ok, []} = SpecChange.open_requests(ctx.tenant.id, stranger, ctx.spec.id)
    end

    test "something that is no id reads nothing", ctx do
      assert {:ok, []} = SpecChange.open_requests(ctx.tenant.id, ctx.admin, "not-an-id")
    end
  end
end
