defmodule Alternera.Pipelines.SchemaRegistryTest do
  @moduledoc """
  The schema registry (`Pipelines.Schema`, `Pipelines.SchemaRegistry`):
  what a save checks, revisions, what a delete refuses, resolution when a
  pipeline is prepared, and what live traffic reads under release control.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.LogLevelHelpers
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.UsedBy
  alias Alternera.SettingsCache

  @order %{"type" => "object", "required" => ["id"]}

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant, user: user}
  end

  defp create(ctx, name, body, attrs \\ %{}) do
    Schema.create(
      Map.merge(%{tenant_id: ctx.tenant.id, name: name, body: body}, attrs),
      actor: ctx.user,
      tenant: ctx.tenant.id
    )
  end

  defp save(ctx, schema, attrs),
    do: Schema.update(schema, attrs, actor: ctx.user, tenant: ctx.tenant.id)

  defp destroy(ctx, schema), do: Schema.destroy(schema, actor: ctx.user, tenant: ctx.tenant.id)

  defp message({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  defp validate_step(schema),
    do: %{"id" => "check", "plugin" => "validate", "settings" => %{"schema" => schema}}

  defp pipeline!(ctx, steps) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "orders.example.com",
        priority: 100,
        before: steps,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp prepared_error(steps, identity) do
    %{id: "p", name: "p", on_receive: steps, on_send: [], on_error: []}
    |> Runner.prepare_pipeline(Map.merge(%{pipeline_id: "p", pipeline_name: "p"}, identity))
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end

  describe "a save" do
    test "keeps a revision that counts body changes", ctx do
      {:ok, schema} = create(ctx, "orders/Order", @order)
      assert schema.revision == 1

      {:ok, schema} = save(ctx, schema, %{description: "An order"})
      assert schema.revision == 1

      {:ok, schema} = save(ctx, schema, %{body: Map.put(@order, "title", "Order")})
      assert schema.revision == 2
    end

    test "refuses a bad name, a draft 4 body, a body that does not build, a missing reference",
         ctx do
      assert create(ctx, "orders//Order", @order) |> message() =~ "namespace"

      draft_4 = %{"$schema" => "http://json-schema.org/draft-04/schema#"}
      assert create(ctx, "Old", draft_4) |> message() =~ "draft 7"

      assert create(ctx, "Bad", %{"type" => "nope"}) |> message() =~ "is not a type"

      assert create(ctx, "shop/Line", %{"$ref" => "registry:shop/Nope"}) |> message() =~
               "no schema named shop/Nope"
    end

    test "accepts a reference to itself and to another schema", ctx do
      {:ok, _line} = create(ctx, "orders/Line", %{"type" => "object", "required" => ["sku"]})

      assert {:ok, _order} =
               create(ctx, "orders/Order", %{
                 "properties" => %{
                   "lines" => %{"items" => %{"$ref" => "registry:orders/Line"}},
                   "parent" => %{"$ref" => "registry:orders/Order"}
                 }
               })
    end

    test "a name is unique in its tenant", ctx do
      {:ok, _schema} = create(ctx, "shop/Order", @order)
      assert {:error, _taken} = create(ctx, "shop/Order", @order)
    end

    test "a save from an outdated read is refused, and revisions never repeat", ctx do
      {:ok, opened} = create(ctx, "shop/Order", @order)
      {:ok, saved} = save(ctx, opened, %{body: %{"type" => "object"}})
      assert saved.revision == 2

      # An editor names the updated_at it opened with: a save made since
      # refuses its write.
      assert save(ctx, opened, %{
               body: %{"type" => "array"},
               expected_updated_at: opened.updated_at
             })
             |> message() =~ "Order was saved elsewhere since it was opened here"

      # Without it the write goes through, and the revision moves on from
      # the stored one, not from the one read.
      {:ok, later} = save(ctx, opened, %{body: %{"type" => "array"}})
      assert later.revision == 3

      assert {:ok, %{"type" => "object"}} =
               SchemaRegistry.revision_body(ctx.tenant.id, "shop/Order", 2)

      assert {:ok, %{"type" => "array"}} =
               SchemaRegistry.revision_body(ctx.tenant.id, "shop/Order", 3)
    end

    test "a name created again continues its revisions", ctx do
      {:ok, schema} = create(ctx, "shop/Order", @order)
      {:ok, schema} = save(ctx, schema, %{body: %{"type" => "object"}})
      :ok = destroy(ctx, schema)

      {:ok, again} = create(ctx, "shop/Order", @order)
      assert again.revision == 3
    end
  end

  describe "a delete" do
    test "is refused while a step or another schema refers to the schema", ctx do
      {:ok, line} = create(ctx, "shop/Line", @order)
      {:ok, order} = create(ctx, "shop/Order", %{"items" => %{"$ref" => "registry:shop/Line"}})
      pipeline!(ctx, [validate_step(%{"$ref" => "registry:shop/Order"})])

      assert {:ok, [%{kind: :schema, name: "shop/Order"}]} = UsedBy.of(ctx.tenant.id, "shop/Line")

      assert {:ok, [%{kind: :step, pipeline_name: "Orders", step: step}]} =
               UsedBy.of(ctx.tenant.id, "shop/Order")

      assert step =~ "check"
      assert destroy(ctx, line) |> message() =~ "schema shop/Order"
      assert destroy(ctx, order) |> message() =~ "Orders (step"
    end
  end

  describe "a pipeline save" do
    test "refuses a step naming a schema the tenant does not have", ctx do
      error =
        assert_raise Ash.Error.Invalid, fn ->
          pipeline!(ctx, [validate_step(%{"$ref" => "registry:shop/Nope"})])
        end

      assert Exception.message(error) =~ "no schema named shop/Nope in the registry"

      {:ok, _order} = create(ctx, "shop/Nope", @order)
      assert %Pipeline{} = pipeline!(ctx, [validate_step(%{"$ref" => "registry:shop/Nope"})])
    end
  end

  describe "a json parameter's schema" do
    defp declaring!(ctx, parameter) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Callee",
          host_pattern: "callee.example.com",
          priority: 100,
          parameters: [Map.merge(%{"name" => "order", "type" => "json"}, parameter)],
          implementation: [
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
          ]
        },
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.create(tenant: ctx.tenant.id)
    end

    test "a save refuses a name the tenant has no schema of, and a default it refuses", ctx do
      assert {:error, error} = declaring!(ctx, %{"schema" => "shop/Order"})
      assert Exception.message(error) =~ "parameter order: the schema: no schema named shop/Order"

      {:ok, _order} = create(ctx, "shop/Order", @order)

      assert {:error, error} = declaring!(ctx, %{"schema" => "shop/Order", "default" => %{}})
      assert Exception.message(error) =~ "the default does not match the schema: $: missing id"

      assert {:ok, pipeline} = declaring!(ctx, %{"schema" => "shop/Order"})
      assert UsedBy.of(ctx.tenant.id, "shop/Order") |> elem(1) |> length() == 1
      assert {:ok, _} = {:ok, pipeline}
    end

    test "preparing resolves it, and binding holds a value to it", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)
      parameters = [%{"name" => "order", "type" => "json", "schema" => "shop/Order"}]

      [prepared] =
        Runner.prepare_parameters(parameters, %{tenant_id: ctx.tenant.id, schemas: :newest})

      assert {:ok, _bound} =
               Declarations.bind(
                 [prepared],
                 %{"order" => ~s({"id":1})},
                 "c"
               )

      assert {:error, message} =
               Declarations.bind([prepared], %{"order" => "{}"}, "c")

      assert message =~ "missing id"
    end
  end

  describe "a preview" do
    test "binds a call's value to a json parameter's stored schema", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)

      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: ctx.tenant.id,
        host_pattern: "callee.invalid",
        conditions: [],
        parameters: [%{"name" => "order", "type" => "json", "schema" => "shop/Order"}],
        before: [],
        implementation: [
          %{"id" => "answer", "plugin" => "return", "settings" => %{"value" => "got it"}}
        ],
        after: [],
        on_error: []
      }

      exchange = %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: ctx.tenant.id,
        method: "GET",
        url: "https://callee.invalid/",
        request_headers: %{},
        status_code: 200,
        response_headers: %{},
        response_text_body: ""
      }

      run = fn value ->
        callee
        |> Preview.run(exchange,
          body_transformations_enabled: true,
          body_cap: 10_000,
          inputs: %{start: %{}, inner: %{}, call: %{"order" => value}}
        )
        |> inspect(limit: :infinity, printable_limit: :infinity)
      end

      fits = run.(~s({"id":1}))
      assert fits =~ "got it"
      refute fits =~ "input_error"

      refused = run.("{}")
      assert refused =~ "input_error"
      assert refused =~ "missing id"
    end
  end

  describe "a pipeline prepared" do
    test "reads the registry body in place of the reference", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)
      steps = [validate_step(%{"$ref" => "registry:shop/Order"})]

      prepared = prepared_error(steps, %{tenant_id: ctx.tenant.id, schemas: :newest})
      refute prepared =~ "no schema named"
      assert prepared =~ "registry:shop/Order"
    end

    test "with a missing schema has the step refuse its settings", ctx do
      steps = [validate_step(%{"$ref" => "registry:shop/Nope"})]

      assert prepared_error(steps, %{tenant_id: ctx.tenant.id}) =~
               "schema: no schema named shop/Nope in the registry"
    end
  end

  describe "a list's read-ahead" do
    # The reads of the tenant's stored schema bodies, by whichever process
    # makes them (`Engine` may read a list in a task).
    defp counting_body_reads(ctx, fun) do
      counter = :counters.new(1, [])
      tenant = Ecto.UUID.dump!(ctx.tenant.id)
      handler = "schema-body-reads-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:alternera, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          with query when is_binary(query) <- metadata[:query],
               true <- query =~ "FROM pipeline_schemas WHERE",
               [^tenant | _] <- metadata[:params] do
            :counters.add(counter, 1, 1)
          end
        end,
        nil
      )

      try do
        result = fun.()
        {result, :counters.get(counter, 1)}
      after
        :telemetry.detach(handler)
      end
    end

    defp prepare_with_snapshot(ctx, steps) do
      SchemaRegistry.with_snapshot(ctx.tenant.id, :newest, fn lookup ->
        prepared_error(steps, %{tenant_id: ctx.tenant.id, schemas: :newest, schema_lookup: lookup})
      end)
    end

    test "reads no schema for steps that name none", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)

      {prepared, reads} =
        counting_body_reads(ctx, fn -> prepare_with_snapshot(ctx, [validate_step(@order)]) end)

      refute prepared =~ "no schema named"
      assert reads == 0
    end

    test "reads every body once for all the names asked, as snapshot/2 answers", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)
      {:ok, _line} = create(ctx, "shop/Line", %{"type" => "object"})

      {answers, reads} =
        counting_body_reads(ctx, fn ->
          SchemaRegistry.with_snapshot(ctx.tenant.id, :newest, fn lookup ->
            Enum.map(["shop/Order", "shop/Line", "shop/Nope", "shop/Order"], lookup)
          end)
        end)

      snapshot = SchemaRegistry.snapshot(ctx.tenant.id, :newest)
      assert answers == Enum.map(["shop/Order", "shop/Line", "shop/Nope", "shop/Order"], snapshot)
      assert [{:ok, @order} | _] = answers
      assert reads == 1
    end

    test "a step that names a schema reads it from the read-ahead", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)
      steps = [validate_step(%{"$ref" => "registry:shop/Order"})]

      {prepared, reads} = counting_body_reads(ctx, fn -> prepare_with_snapshot(ctx, steps) end)

      refute prepared =~ "no schema named"
      assert reads == 1
    end

    test "returns what the function returns; a lookup kept past it finds nothing", ctx do
      {:ok, _order} = create(ctx, "shop/Order", @order)

      {result, lookup} =
        SchemaRegistry.with_snapshot(ctx.tenant.id, :newest, fn lookup -> {:done, lookup} end)

      assert result == :done
      LogLevelHelpers.raise_module_level(SchemaRegistry, :error)

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert lookup.("shop/Order") == :error
             end) =~ "called after its list was prepared"
    end

    test "the engine's list reads no schema unless a step names one", ctx do
      Pipelines.Cache.clear(ctx.tenant.id)
      on_exit(fn -> Engine.erase_pipelines(ctx.tenant.id) end)
      {:ok, _order} = create(ctx, "shop/Order", @order)
      plain = pipeline!(ctx, [validate_step(@order)])

      assert {[_], 0} = counting_body_reads(ctx, fn -> Engine.tenant_pipelines(ctx.tenant.id) end)

      Ash.destroy!(plain, tenant: ctx.tenant.id, authorize?: false)
      pipeline!(ctx, [validate_step(%{"$ref" => "registry:shop/Order"})])
      Pipelines.Cache.clear(ctx.tenant.id)

      assert {[_], 1} = counting_body_reads(ctx, fn -> Engine.tenant_pipelines(ctx.tenant.id) end)
    end

    test "without a tenant every name is missing" do
      assert SchemaRegistry.with_snapshot(nil, :live, & &1.("shop/Order")) == :error
    end
  end

  describe "with release control on" do
    defp release!(ctx, opts \\ []) do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, opts)
      {:ok, active} = Releases.activate(ctx.tenant, ready.id, ctx.user)
      active
    end

    # What `source` traffic reads for `name`, which the read-ahead lookups
    # a whole list's preparation takes (`snapshot/2`, `with_snapshot/3`)
    # answer alike.
    defp read(ctx, source, name) do
      one = SchemaRegistry.lookup(ctx.tenant.id, source).(name)
      assert SchemaRegistry.snapshot(ctx.tenant.id, source).(name) == one
      assert SchemaRegistry.with_snapshot(ctx.tenant.id, source, & &1.(name)) == one
      one
    end

    defp body(ctx, source, name) do
      {:ok, body} = read(ctx, source, name)
      body
    end

    test "live traffic reads the released revision; preview reads the newest", ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, schema} = create(ctx, "shop/Order", @order)

      # Created after the last release: not live yet.
      assert read(ctx, :live, "shop/Order") == :error

      first = release!(ctx)
      assert first.pinned_schemas == %{"shop/Order" => 1}

      {:ok, _schema} = save(ctx, schema, %{body: %{"type" => "array"}})
      assert body(ctx, :live, "shop/Order") == @order
      assert body(ctx, :newest, "shop/Order") == %{"type" => "array"}

      _second = release!(ctx)
      assert body(ctx, :live, "shop/Order") == %{"type" => "array"}

      {:ok, ready} = Releases.roll_back(ctx.tenant.id, first.id, ctx.user)
      assert ready.pinned_schemas == %{"shop/Order" => 1}
      assert body(ctx, :live, "shop/Order") == @order
    end

    test "an environment's release reads its own pins, whatever is live", ctx do
      {:ok, schema} = create(ctx, "shop/Order", @order)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      {:ok, _schema} = save(ctx, schema, %{body: %{"type" => "array"}})

      # Release control is off: live traffic reads the newest.
      assert body(ctx, :live, "shop/Order") == %{"type" => "array"}
      assert body(ctx, {:release, ready}, "shop/Order") == @order

      # A release made before schemas were pinned reads the newest.
      assert body(ctx, {:release, %{ready | pinned_schemas: nil}}, "shop/Order") ==
               %{"type" => "array"}
    end

    test "a deleted schema's released revision stays live until a release", ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, schema} = create(ctx, "shop/Order", @order)
      release!(ctx)

      :ok = destroy(ctx, schema)
      assert body(ctx, :live, "shop/Order") == @order
      assert read(ctx, :newest, "shop/Order") == :error

      release!(ctx)
      assert read(ctx, :live, "shop/Order") == :error
    end
  end
end
