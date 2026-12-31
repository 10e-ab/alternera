defmodule Alternera.ExportImport.IntakesImportTest do
  @moduledoc """
  Intake types, with every version, and requests, only when asked for,
  travel in an archive (format version 22, spec 071 FR-018): a type
  matched by key or by its shipped type, versions kept by number, an
  intake still pinned to the version it was filled in against, users by
  email.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Importer, IntakeRecords}
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers

  @fields [
    %{"key" => "purpose", "label" => "Purpose", "type" => "long_text", "required" => true},
    %{"key" => "flow", "label" => "Flow", "type" => "pipeline"},
    %{"key" => "urgent", "label" => "Urgent", "type" => "yes_no"}
  ]

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    source_admin = admin(source)
    target_admin = admin(target)

    # A requester who is a member of both tenants, and may build in the
    # source: named by email.
    requester = TestHelpers.create_user(%{})
    TestHelpers.create_membership(requester, source, "developer")
    TestHelpers.create_membership(requester, target, "log_viewer")
    requester = %{requester | current_tenant_id: source.id}

    {:ok, type} =
      Types.create(source.id, source_admin, %{key: "request", name: "Request"}, @fields)

    PipelineFactory.insert_pipeline(%{tenant_id: source.id, name: "Orders"})
    target_pipeline = PipelineFactory.insert_pipeline(%{tenant_id: target.id, name: "Orders"})

    {:ok, intake} =
      Submissions.start(source.id, requester, type.id, "Orders to ERP", %{
        "purpose" => "Sync",
        "flow" => "Orders" |> pipeline_answer(source),
        "urgent" => true
      })

    {:ok, intake} = Submissions.submit(intake, requester, %{})
    {:ok, intake} = Submissions.transition(intake, source_admin, :approved, "Go")
    {:ok, intake} = Submissions.assign(intake, source_admin, source_admin.id)

    {:ok, _link} =
      Submissions.link(intake, source_admin, :pipeline, pipeline_id(source, "Orders"))

    # A second version after the intake was filled in.
    {:ok, type, %{number: 2}} =
      Types.save(
        type,
        source_admin,
        %{},
        @fields ++ [%{"key" => "volume", "label" => "Volume", "type" => "number"}]
      )

    %{
      source: source,
      target: target,
      source_admin: source_admin,
      target_admin: target_admin,
      requester: requester,
      type: type,
      target_pipeline: target_pipeline
    }
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    %{user | current_tenant_id: tenant.id}
  end

  defp pipeline_id(tenant, name) do
    {:ok, [{^name, id}]} = Links.options(tenant.id, :pipeline)
    id
  end

  defp pipeline_answer(name, tenant), do: %{"id" => pipeline_id(tenant, name), "name" => name}

  defp export!(tenant, opts \\ []) do
    {:ok, records} = IntakeRecords.export(tenant.id, opts)
    {:ok, zip} = Archive.create_archive([], [], tenant, intake_records: records)
    zip
  end

  test "the export carries every version of a type; the requests only when asked", ctx do
    {:ok, %{request_types: [type], requests: []}} = IntakeRecords.export(ctx.source.id)
    assert %{"key" => "request", "current_version" => 2, "versions" => [v1, v2]} = type

    assert {v1["number"], length(v1["fields"]), v2["number"], length(v2["fields"])} ==
             {1, 3, 2, 4}

    {:ok, %{requests: [intake]}} = IntakeRecords.export(ctx.source.id, requests: true)

    assert %{"type" => "request", "version" => 1, "status" => "approved", "links" => [link]} =
             intake

    assert intake["requester"] == String.downcase(to_string(ctx.requester.email))
    assert link["name"] == "Orders"
    assert Enum.map(intake["events"], & &1["kind"]) == ~w(created status status assigned linked)
  end

  # An event's details are a free map: an id in them, planted by an import,
  # must not be answered with that user's address.
  test "an id in an event's details names nobody outside the tenant", ctx do
    stranger = TestHelpers.create_user(%{})

    {:ok, %{requests: [doc], request_types: types}} =
      IntakeRecords.export(ctx.source.id, requests: true)

    refute inspect(doc) =~ to_string(stranger.email)

    Alternera.Repo.query!(
      "update intake_events set details = $1 where tenant_id = $2 and kind = 'assigned'",
      [%{"assignee_id" => stranger.id}, Ecto.UUID.dump!(ctx.source.id)]
    )

    {:ok, %{requests: [doc]}} = IntakeRecords.export(ctx.source.id, requests: true)
    refute inspect(doc, limit: :infinity) =~ to_string(stranger.email)

    # And an id in the file is not taken.
    assert types != []
  end

  test "types with their versions and requests land in another tenant, pinned to their version",
       ctx do
    zip = export!(ctx.source, requests: true)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.request_types.create == 1
    assert preview.summary.requests.create == 1

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.request_types.created == 1, inspect(results.request_types)
    assert results.requests.created == 1, inspect(results.requests)

    {:ok, type} = Types.get(ctx.target.id, ctx.target_admin, "request")
    assert type.current_version == 2
    {:ok, versions} = Types.versions(type, ctx.target_admin)
    assert versions |> Enum.map(& &1.number) |> Enum.sort() == [1, 2]

    {:ok, [listed]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, intake} = Submissions.get(ctx.target.id, ctx.target_admin, listed.id)

    assert intake.intake_type_version.number == 1
    assert intake.status == :approved
    assert intake.requester_id == ctx.requester.id
    # The assignee is no member of the target: left unassigned.
    assert intake.assignee_id == nil
    assert intake.answers["urgent"] == true
    # The pipeline answer and link name the target's pipeline of that name.
    assert intake.answers["flow"]["id"] == ctx.target_pipeline.id
    assert [%{kind: :pipeline, target_id: target_id}] = intake.links
    assert target_id == ctx.target_pipeline.id
    # The history as it was: no extra entry for the link.
    assert Enum.map(intake.events, & &1.kind) == [:created, :status, :status, :assigned, :linked]

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.request_types.unchanged == 1, inspect(again.request_types)
    assert again.requests.unchanged == 1, inspect(again.requests)
  end

  test "an update brings a request the tenant has up to the file; create only leaves it", ctx do
    {:ok, _} =
      Importer.apply_import(export!(ctx.source, requests: true), ctx.target.id, :create_only)

    {:ok, [listed]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, before} = Submissions.get(ctx.target.id, ctx.target_admin, listed.id)

    # The target moves on by itself: overwritten by an update.
    {:ok, _} = Versions.write(before, ctx.target_admin, %{"purpose" => "Changed here"})

    # The source moves on: a new revision that also retitles it, a flow
    # built by a pipeline, another builder.
    {:ok, [listed]} = Submissions.list(ctx.source.id, ctx.source_admin, %{})
    {:ok, intake} = Submissions.get(ctx.source.id, ctx.source_admin, listed.id)

    {:ok, %{intake: intake}} =
      Versions.write(intake, ctx.source_admin, %{
        "purpose" => "Sync every hour",
        "_title" => "Orders to the ERP"
      })

    {:ok, intake} =
      Submissions.plan(intake, ctx.source_admin, %{
        flows: [%{"name" => "Order batch", "pipeline_id" => pipeline_id(ctx.source, "Orders")}]
      })

    {:ok, _} = Submissions.assign(intake, ctx.source_admin, ctx.requester.id)

    zip = export!(ctx.source, requests: true)
    {:ok, %{requests: [doc]}} = IntakeRecords.export(ctx.source.id, requests: true)

    # Create only: counted as skipped, and nothing is written.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.summary.requests == %{create: 0, update: 0, skip: 1}
    refute Enum.any?(preview.changes, &(&1.resource_type == "request"))

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.requests.unchanged == 1, inspect(results.requests)
    assert results.requests.updated == 0
    {:ok, kept} = Submissions.get(ctx.target.id, ctx.target_admin, before.id)
    assert kept.title == "Orders to ERP"
    assert kept.answers["purpose"] == "Changed here"

    # Update: counted as changed, found though its title changed.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.requests == %{create: 0, update: 1, skip: 0}

    assert [%{action: :update, name: "Orders to the ERP"}] =
             Enum.filter(preview.changes, &(&1.resource_type == "request"))

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.requests.updated == 1, inspect(results.requests)
    assert results.requests.created == 0

    # The same request, with the file's fields, history, revisions and links.
    {:ok, [%{id: id}]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    assert id == before.id
    {:ok, updated} = Submissions.get(ctx.target.id, ctx.target_admin, id)
    assert updated.title == "Orders to the ERP"
    assert updated.answers["purpose"] == "Sync every hour"
    assert updated.answers["flow"]["id"] == ctx.target_pipeline.id
    assert updated.version == intake.version
    assert updated.assignee_id == ctx.requester.id

    assert [%{"name" => "Order batch", "pipeline_id" => built_by}] = updated.flows
    assert built_by == to_string(ctx.target_pipeline.id)

    assert Enum.map(updated.events, &to_string(&1.kind)) == Enum.map(doc["events"], & &1["kind"])
    assert [%{kind: :pipeline, target_id: target_id}] = updated.links
    assert target_id == ctx.target_pipeline.id

    {:ok, versions} = Versions.list(updated, ctx.target_admin)

    assert versions.saved |> Enum.map(& &1.number) |> Enum.sort() ==
             doc["versions"] |> Enum.map(& &1["number"]) |> Enum.sort()

    refute Enum.any?(versions.saved, &(get_in(&1.changes, ["purpose", "to"]) == "Changed here"))

    # Nothing left to bring up: unchanged, in the preview too.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :overwrite_all)
    assert preview.summary.requests == %{create: 0, update: 0, skip: 1}
    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :overwrite_all)
    assert again.requests.unchanged == 1, inspect(again.requests)
  end

  test "drafts of one title each land on their own request, import after import", ctx do
    purposes = ["First", "Second", "Third"]

    for purpose <- purposes do
      {:ok, _draft} =
        Submissions.start(ctx.source.id, ctx.requester, ctx.type.id, "New request", %{
          "purpose" => purpose
        })
    end

    drafts = fn tenant, admin ->
      {:ok, listed} = Submissions.list(tenant.id, admin, %{})

      for %{title: "New request", id: id} <- listed do
        {:ok, intake} = Submissions.get(tenant.id, admin, id)
        intake
      end
    end

    zip = export!(ctx.source, requests: true)
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.requests.created == 4, inspect(results.requests)

    # The same file again: each draft is found, none is written on another.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.summary.requests == %{create: 0, update: 0, skip: 4}

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.requests.errors == []
    assert %{created: 0, updated: 0, unchanged: 4, failed: 0} = results.requests

    assert ctx.target
           |> drafts.(ctx.target_admin)
           |> Enum.map(& &1.answers["purpose"])
           |> Enum.sort() ==
             purposes

    # One draft changes at the source: that one alone is updated here.
    second =
      ctx.source |> drafts.(ctx.source_admin) |> Enum.find(&(&1.answers["purpose"] == "Second"))

    {:ok, _} =
      Submissions.save(second, ctx.requester, %{answers: %{"purpose" => "Second, changed"}})

    zip = export!(ctx.source, requests: true)
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.requests.errors == []
    assert %{created: 0, updated: 1, unchanged: 3, failed: 0} = results.requests

    assert ctx.target
           |> drafts.(ctx.target_admin)
           |> Enum.map(& &1.answers["purpose"])
           |> Enum.sort() ==
             ["First", "Second, changed", "Third"]
  end

  test "a request's scenario changes name their tests by pipeline and test name", ctx do
    source_test =
      pipeline_test!(ctx.source, pipeline_id(ctx.source, "Orders"), "accepts an order")

    target_test = pipeline_test!(ctx.target, ctx.target_pipeline.id, "accepts an order")

    {:ok, [listed]} = Submissions.list(ctx.source.id, ctx.source_admin, %{})
    {:ok, intake} = Submissions.get(ctx.source.id, ctx.source_admin, listed.id)

    {:ok, _} =
      Submissions.plan(intake, ctx.source_admin, %{
        scenario_changes: [
          %{
            "kind" => "added",
            "feature" => "Orders",
            "text" => "The order is sent",
            "then" => ["The ERP has it"],
            "test_ids" => [source_test.id, Ecto.UUID.generate()],
            "note" => "Read by Anna"
          }
        ]
      })

    {:ok, %{requests: [doc]}} = IntakeRecords.export(ctx.source.id, requests: true)

    assert [%{"text" => "The order is sent", "tests" => [%{"pipeline" => "Orders"}]} = row] =
             doc["scenario_changes"]

    refute Map.has_key?(row, "test_ids")

    zip = export!(ctx.source, requests: true)
    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.requests.created == 1, inspect(results.requests)

    {:ok, [listed]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, imported} = Submissions.get(ctx.target.id, ctx.target_admin, listed.id)

    assert [
             %{
               "id" => id,
               "kind" => "added",
               "feature" => "Orders",
               "text" => "The order is sent",
               "then" => ["The ERP has it"],
               "test_ids" => [test_id],
               "note" => "Read by Anna"
             }
           ] = imported.scenario_changes

    assert id == row["id"]
    assert test_id == to_string(target_test.id)

    # The same file again writes nothing.
    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :overwrite_all)
    assert again.requests.unchanged == 1, inspect(again.requests)
  end

  test "a flow names its systems by key, and the target's systems of those keys", ctx do
    systems = fn tenant, admin ->
      for {key, name} <- [{"shop", "Web shop"}, {"queue", "Order queue"}, {"erp", "ERP"}],
          into: %{} do
        {:ok, system} =
          Systems.create(tenant.id, admin, %{key: key, name: name})

        {key, system.id}
      end
    end

    source = systems.(ctx.source, ctx.source_admin)
    target = systems.(ctx.target, ctx.target_admin)
    gone = Ecto.UUID.generate()

    {:ok, [listed]} = Submissions.list(ctx.source.id, ctx.source_admin, %{})
    {:ok, intake} = Submissions.get(ctx.source.id, ctx.source_admin, listed.id)

    {:ok, _} =
      intake
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:systems, [
        %{"id" => source["shop"], "role" => "sends"},
        %{"id" => source["queue"], "role" => "between"},
        %{"id" => source["erp"], "role" => "receives"}
      ])
      |> Ash.Changeset.force_change_attribute(:flows, [
        %{
          "name" => "Order batch",
          "from" => [source["shop"], gone],
          "comes_through" => source["queue"],
          "to" => [source["erp"]],
          "pipeline_id" => pipeline_id(ctx.source, "Orders")
        },
        %{
          "name" => "Report",
          "from" => [],
          "goes_through" => source["queue"],
          "to" => [source["shop"]]
        },
        %{"name" => "Lost", "from" => [gone], "to" => [source["erp"]]},
        %{"name" => "Old flow"}
      ])
      |> Ash.update(authorize?: false)

    {:ok, %{requests: [doc]}} = IntakeRecords.export(ctx.source.id, requests: true)

    # A system no longer in the registry keeps its id, so a flow that only
    # named it does not turn into one that starts in Alternera (`[]`); the
    # ids of known systems do not travel, and the pipeline travels by name.
    assert [
             %{
               "name" => "Order batch",
               "from" => ["shop", ^gone],
               "comes_through" => "queue",
               "to" => ["erp"],
               "pipeline" => "Orders"
             } = batch,
             %{"name" => "Report", "from" => [], "goes_through" => "queue", "to" => ["shop"]},
             %{"name" => "Lost", "from" => [^gone], "to" => ["erp"]},
             %{"name" => "Old flow"} = old
           ] = doc["flows"]

    refute Map.has_key?(batch, "pipeline_id")
    assert old == %{"name" => "Old flow"}

    {:ok, results} =
      Importer.apply_import(export!(ctx.source, requests: true), ctx.target.id, :create_only)

    assert results.requests.created == 1, inspect(results.requests)
    {:ok, [listed]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, imported} = Submissions.get(ctx.target.id, ctx.target_admin, listed.id)

    assert [
             %{"from" => [shop, ^gone], "comes_through" => queue, "to" => [erp]} = built,
             %{"from" => [], "goes_through" => queue_out, "to" => [shop_out]} = planned,
             %{"name" => "Lost", "from" => [^gone], "to" => [erp_lost]},
             %{"name" => "Old flow"}
           ] = imported.flows

    assert {shop, queue, erp} == {target["shop"], target["queue"], target["erp"]}

    # The flow is built by the target's pipeline of that name; the file's
    # name is not kept beside it.
    assert built["pipeline_id"] == to_string(ctx.target_pipeline.id)
    refute Map.has_key?(built, "pipeline")
    refute Map.has_key?(planned, "pipeline_id")
    assert {queue_out, shop_out, erp_lost} == {target["queue"], target["shop"], target["erp"]}
  end

  defp pipeline_test!(tenant, pipeline_id, name) do
    Ash.create!(
      Alternera.Testing.PipelineTest,
      %{
        pipeline_id: pipeline_id,
        name: name,
        input: %{"method" => "GET", "url" => "http://orders.example/"}
      },
      authorize?: false,
      tenant: tenant.id
    )
  end

  test "requests are left out unless the export asks, or when the import leaves them out", ctx do
    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert results.request_types.created == 1
    assert results.requests.created == 0

    {:ok, results} =
      Importer.apply_import(export!(ctx.source, requests: true), ctx.target.id, :create_only,
        include_work: false
      )

    assert results.requests.created == 0
    assert {:ok, []} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
  end

  test "a shipped type updates the target's copy of it; a version that differs is added", ctx do
    {:ok, source_types} = Types.list(ctx.source.id, ctx.source_admin)
    change = Enum.find(source_types, &(&1.default_key == "flow_change"))
    {:ok, current} = Types.current_version(change, ctx.source_admin)
    fields = current.fields ++ [%{"key" => "ticket", "label" => "Ticket", "type" => "short_text"}]
    {:ok, _, %{number: 2}} = Types.save(change, ctx.source_admin, %{key: "changes"}, fields)

    # The target has its own copy, under the shipped key, and a request
    # type of its own whose version 1 is not the file's.
    {:ok, target_types} = Types.list(ctx.target.id, ctx.target_admin)
    copy = Enum.find(target_types, &(&1.default_key == "flow_change"))

    {:ok, own} =
      Types.create(ctx.target.id, ctx.target_admin, %{key: "request", name: "Request"}, [
        %{"key" => "other", "label" => "Other", "type" => "short_text"}
      ])

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :update_existing)
    assert results.request_types.updated == 2, inspect(results.request_types)
    assert results.request_types.errors == []

    {:ok, updated} = Types.get(ctx.target.id, ctx.target_admin, copy.id)
    assert updated.current_version == 2
    assert updated.key == copy.key

    {:ok, target_types} = Types.list(ctx.target.id, ctx.target_admin)
    assert Enum.count(target_types, &(&1.default_key == "flow_change")) == 1

    # The target's version 1 is as it was; the file's two follow it.
    {:ok, own} = Types.get(ctx.target.id, ctx.target_admin, own.id)
    assert own.current_version == 3
    {:ok, versions} = Types.versions(own, ctx.target_admin)

    assert versions |> Enum.sort_by(& &1.number) |> Enum.map(&{&1.number, length(&1.fields)}) ==
             [{1, 1}, {2, 3}, {3, 4}]

    assert Enum.find(versions, &(&1.number == 2)).note == "Imported: version 1 in the file"
  end

  test "a file from before Landscape was renamed: \"Systems and data\" is read as Landscape",
       ctx do
    {:ok, type} =
      Types.create(ctx.source.id, ctx.source_admin, %{key: "feed", name: "Feed"}, [
        %{
          "key" => "volume",
          "label" => "Volume",
          "type" => "short_text",
          "section" => "Landscape"
        }
      ])

    # The file as it was written then: every Landscape field under the old words.
    {:ok, records} = IntakeRecords.export(ctx.source.id)

    old_types =
      for type <- records.request_types do
        Map.update!(type, "versions", fn versions ->
          for version <- versions do
            Map.update!(version, "fields", fn fields ->
              Enum.map(fields, fn
                %{"section" => "Landscape"} = field -> %{field | "section" => "Systems and data"}
                field -> field
              end)
            end)
          end
        end)
      end

    assert inspect(old_types) =~ "Systems and data"

    {:ok, zip} =
      Archive.create_archive([], [], ctx.source,
        intake_records: %{records | request_types: old_types}
      )

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.request_types.errors == []
    # "feed" and "request" are new to the target; its shipped types, which
    # hold Landscape, are the file's and get no new version.
    assert results.request_types.created == 2, inspect(results.request_types)
    assert results.request_types.updated == 0, inspect(results.request_types)

    {:ok, imported} = Types.get(ctx.target.id, ctx.target_admin, type.key)
    {:ok, %{fields: [field]}} = Types.current_version(imported, ctx.target_admin)
    assert field["section"] == "Landscape"

    {:ok, target_types} = Types.list(ctx.target.id, ctx.target_admin)

    for type <- target_types do
      {:ok, versions} = Types.versions(type, ctx.target_admin)
      refute inspect(Enum.map(versions, & &1.fields)) =~ "Systems and data"
    end
  end

  describe "a type whose version 1 differs between the tenants" do
    setup ctx do
      # The target's own `request` type, and a request on its version 1.
      {:ok, own} =
        Types.create(ctx.target.id, ctx.target_admin, %{key: "request", name: "Own name"}, [
          %{"key" => "other", "label" => "Other", "type" => "short_text"}
        ])

      {:ok, kept} =
        Submissions.start(ctx.target.id, ctx.target_admin, own.id, "Kept", %{"other" => "Mine"})

      %{own: own, kept: kept, zip: export!(ctx.source, requests: true)}
    end

    @type_after %{create_only: {"Own name", 1}, update_existing: {"Request", 3}}

    for mode <- [:create_only, :update_existing] do
      test "#{mode}: the file's versions are added and its request is pinned to its own", ctx do
        mode = unquote(mode)

        {:ok, preview} = Importer.validate(ctx.zip, ctx.target.id, mode: mode)
        assert preview.valid, inspect(preview.errors)
        assert preview.summary.request_types.update == 1
        assert preview.summary.requests.create == 1

        assert Enum.any?(
                 preview.warnings,
                 &(&1 ==
                     "request type request: version 1 of the file differs from version 1 here " <>
                       "and is added as version 2")
               )

        {:ok, results} = Importer.apply_import(ctx.zip, ctx.target.id, mode)
        assert results.request_types.updated == 1, inspect(results.request_types)
        assert results.request_types.errors == []
        assert results.requests.created == 1, inspect(results.requests)

        {:ok, type} = Types.get(ctx.target.id, ctx.target_admin, ctx.own.id)
        {:ok, versions} = Types.versions(type, ctx.target_admin)

        assert versions |> Enum.sort_by(& &1.number) |> Enum.map(&{&1.number, length(&1.fields)}) ==
                 [{1, 1}, {2, 3}, {3, 4}]

        # Create only leaves the type's name and current version alone.
        assert {type.name, type.current_version} == Map.fetch!(@type_after, mode)

        # The file's request shows its answers against the fields it was
        # filled in with; the target's own request is as it was.
        {:ok, requests} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
        imported = Enum.find(requests, &(&1.title == "Orders to ERP"))
        {:ok, imported} = Submissions.get(ctx.target.id, ctx.target_admin, imported.id)
        assert imported.intake_type_version.number == 2

        assert Enum.map(imported.intake_type_version.fields, & &1["key"]) ==
                 ~w(purpose flow urgent)

        assert imported.answers["purpose"] == "Sync"

        {:ok, kept} = Submissions.get(ctx.target.id, ctx.target_admin, ctx.kept.id)
        assert kept.intake_type_version.number == 1
        assert kept.answers == %{"other" => "Mine"}

        # The same file again: no further version, no second request.
        {:ok, preview} = Importer.validate(ctx.zip, ctx.target.id, mode: mode)
        assert preview.summary.request_types.update == 0
        assert preview.summary.requests == %{create: 0, update: 0, skip: 1}
        {:ok, again} = Importer.apply_import(ctx.zip, ctx.target.id, mode)
        assert again.request_types.updated == 0, inspect(again.request_types)
        assert again.requests.created == 0, inspect(again.requests)
        {:ok, versions} = Types.versions(type, ctx.target_admin)
        assert length(versions) == 3
        assert {:ok, [_, _]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
      end
    end
  end
end
