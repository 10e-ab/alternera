defmodule AlterneraProxy.Pipelines.ApiExamplesTest do
  @moduledoc """
  API examples as rows (`Pipelines.ApiExample`): an import reads a file's
  named examples out into rows and cuts them from the stored text with its
  comments kept, a re-import names what changed, a Document save holding
  named examples is refused, Download writes them back, an example's save
  checks it against the operation, a definition release holds them and a
  Serve API step publishes them.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.ApiDefinitionImport
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Importer
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Examples
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Plugins.ServeApi
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers
  alias Ecto.Adapters.SQL

  @text """
  openapi: 3.1.0
  info:
    title: Orders
    version: "1.0"
  paths:
    # Orders by id.
    /orders/{id}:
      get:
        parameters:
          - name: id
            in: path
            required: true
            schema:
              type: string
            examples:
              found:
                value: o-1
              missing:
                value: o-404
        responses:
          "200":
            description: An order
            content:
              application/json:
                schema:
                  type: object
                examples:
                  found:
                    summary: An order that exists
                    value:
                      id: o-1
          "404":
            description: No such order
            content:
              application/json:
                schema:
                  type: object
                examples:
                  missing:
                    value:
                      error: not found
  """

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, user: user}
  end

  defp import_new(ctx, text) do
    Import.run(
      ctx.tenant.id,
      ctx.user,
      text,
      {:new, %{name: "Orders", namespace: "orders", hosts: ["api.example.com"]}}
    )
  end

  defp rows(ctx, definition) do
    {:ok, rows} = ApiExamples.rows(ctx.tenant.id, definition.id)
    rows
  end

  defp opts(ctx), do: [actor: ctx.user, tenant: ctx.tenant.id]

  describe "import" do
    test "reads named examples out into one row per scenario", ctx do
      assert {:ok, result} = import_new(ctx, @text)

      assert result.examples.created == ["GET /orders/{id} found", "GET /orders/{id} missing"]
      assert result.example_notes == []

      assert [found, missing] = rows(ctx, result.definition)
      assert {found.operation, found.key} == {"GET /orders/{id}", "found"}
      assert found.body["summary"] == "An order that exists"
      assert found.body["request"]["path"] == %{"id" => "o-1"}
      assert [%{"status" => "200", "value" => %{"id" => "o-1"}}] = found.body["responses"]

      assert missing.body["request"]["path"] == %{"id" => "o-404"}
      assert [%{"status" => "404"}] = missing.body["responses"]

      definition = result.definition
      refute definition.source =~ "examples:"
      assert definition.source =~ "# Orders by id."
      refute inspect(definition.document) =~ "examples"
    end

    test "a re-import updates, keeps and names what the file dropped", ctx do
      {:ok, %{definition: definition}} = import_new(ctx, @text)

      changed =
        @text
        |> String.replace("summary: An order that exists", "summary: A known order")
        |> String.replace(
          "              examples:\n                missing:\n                  value:\n" <>
            "                    error: not found\n",
          ""
        )
        |> String.replace("            missing:\n              value: o-404\n", "")

      refute changed =~ "o-404"
      refute changed =~ "not found"

      assert {:ok, result} = Import.run(ctx.tenant.id, ctx.user, changed, {:existing, definition})
      assert result.examples.updated == ["GET /orders/{id} found"]
      assert result.examples.dropped == ["GET /orders/{id} missing"]

      # A dropped example is kept, as a dropped schema is.
      assert [_found, _missing] = rows(ctx, definition)

      assert {:ok, again} = Import.run(ctx.tenant.id, ctx.user, changed, {:existing, definition})
      assert again.examples.unchanged == ["GET /orders/{id} found"]
    end
  end

  test "a Document save holding named examples is refused", ctx do
    {:ok, %{definition: definition}} = import_new(ctx, @text)

    assert {:error, error} =
             definition
             |> Ash.Changeset.for_update(:update, %{source: @text}, opts(ctx))
             |> Ash.update()

    assert Exception.message(error) =~ "holds named examples"
  end

  test "Download writes the examples back under their keys, comments kept", ctx do
    {:ok, %{definition: definition}} = import_new(ctx, @text)

    assert {:ok, {text, []}} = ApiDefinitions.whole_source(definition)
    assert text =~ "# Orders by id."

    {:ok, document} = YamlElixir.read_from_string(text)
    get = get_in(document, ["paths", "/orders/{id}", "get"])

    assert [%{"examples" => %{"found" => %{"value" => "o-1"}, "missing" => _}}] =
             get["parameters"]

    assert get_in(get, ["responses", "200", "content", "application/json", "examples", "found"]) ==
             %{"summary" => "An order that exists", "value" => %{"id" => "o-1"}}
  end

  describe "an example's save" do
    setup ctx do
      {:ok, %{definition: definition}} = import_new(ctx, @text)
      {:ok, definition: definition}
    end

    defp create_example(ctx, attrs) do
      ApiExample.create(
        Map.merge(%{tenant_id: ctx.tenant.id, api_definition_id: ctx.definition.id}, attrs),
        opts(ctx)
      )
    end

    test "is refused for an operation the definition lacks", ctx do
      assert {:error, error} =
               create_example(ctx, %{
                 operation: "POST /orders",
                 key: "new",
                 source: "summary: x\n"
               })

      assert Exception.message(error) =~ "the definition has no"

      assert {:error, error} =
               create_example(ctx, %{
                 operation: "get /orders/{id}",
                 key: "x",
                 source: "summary: x\n"
               })

      assert Exception.message(error) =~ "method in capitals"
    end

    test "is refused for a status the operation does not answer", ctx do
      source = """
      responses:
        - status: "500"
          value: {}
      """

      assert {:error, error} =
               create_example(ctx, %{operation: "GET /orders/{id}", key: "boom", source: source})

      assert Exception.message(error) =~ "has no"
    end

    test "keeps the YAML as written and counts revisions", ctx do
      source = "# A comment\nsummary: Slow order\nrequest:\n  path:\n    id: o-9\n"

      assert {:ok, example} =
               create_example(ctx, %{operation: "GET /orders/{id}", key: "slow", source: source})

      assert example.source == source
      assert example.body["request"]["path"] == %{"id" => "o-9"}

      assert {:ok, updated} =
               ApiExample.update(example, %{source: source <> "description: later\n"}, opts(ctx))

      assert updated.revision == 2
    end

    test "a rename takes the next revision, keeps the text and tells the lists", ctx do
      source = "# A comment\nsummary: Slow order\n"

      {:ok, example} =
        create_example(ctx, %{operation: "GET /orders/{id}", key: "slow", source: source})

      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.topic(ctx.tenant.id))

      assert {:ok, renamed} =
               ApiExample.update(
                 example,
                 %{key: "slow-order", expected_updated_at: example.updated_at},
                 opts(ctx)
               )

      assert renamed.key == "slow-order"
      assert renamed.source == source
      assert renamed.revision == 2
      assert DateTime.compare(renamed.updated_at, example.updated_at) == :gt

      tenant_id = ctx.tenant.id
      assert_receive {:api_definitions_changed, ^tenant_id}

      assert {:ok, nil} =
               ApiExample.by_key(ctx.definition.id, "GET /orders/{id}", "slow", opts(ctx))

      # The key it has is no change: no revision is taken.
      assert {:ok, same} = ApiExample.update(renamed, %{key: "slow-order"}, opts(ctx))
      assert same.revision == 2
    end

    test "a rename to a key another example of the operation has is refused under key", ctx do
      {:ok, example} =
        create_example(ctx, %{operation: "GET /orders/{id}", key: "slow", source: "summary: x\n"})

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               ApiExample.update(example, %{key: "found"}, opts(ctx))

      assert [%{field: :key, message: message}] = errors
      assert message =~ "already used by another example of this operation"

      assert {:ok, %{key: "slow", revision: 1}} =
               Ash.get(ApiExample, example.id, opts(ctx))

      # A new example under a taken key is refused the same way.
      assert {:error, %Ash.Error.Invalid{errors: [%{field: :key}]}} =
               create_example(ctx, %{
                 operation: "GET /orders/{id}",
                 key: "found",
                 source: "summary: x\n"
               })
    end

    test "a create with a key another example of the operation has is refused under key", ctx do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               create_example(ctx, %{
                 operation: "GET /orders/{id}",
                 key: "found",
                 source: "summary: again\n"
               })

      assert [%{field: :key, message: message}] = errors
      assert message =~ "already used by another example of this operation"
      assert length(rows(ctx, ctx.definition)) == 2
    end

    test "a rename to a key an example of another operation has is allowed", ctx do
      text = """
      openapi: 3.1.0
      info:
        title: Two
        version: "1.0"
      paths:
        /a:
          get:
            responses:
              "200":
                description: A
        /b:
          get:
            responses:
              "200":
                description: B
      """

      {:ok, %{definition: definition}} =
        Import.run(
          ctx.tenant.id,
          ctx.user,
          text,
          {:new, %{name: "Two", namespace: "two", hosts: ["two.example.com"]}}
        )

      ctx = %{ctx | definition: definition}
      {:ok, _a} = create_example(ctx, %{operation: "GET /a", key: "k", source: "summary: x\n"})
      {:ok, b} = create_example(ctx, %{operation: "GET /b", key: "other", source: "summary: x\n"})

      assert {:ok, %{key: "k", operation: "GET /b"}} =
               ApiExample.update(b, %{key: "k"}, opts(ctx))
    end

    test "a rename from a read that has gone stale is refused", ctx do
      {:ok, example} =
        create_example(ctx, %{operation: "GET /orders/{id}", key: "slow", source: "summary: x\n"})

      {:ok, _saved} = ApiExample.update(example, %{source: "summary: y\n"}, opts(ctx))

      assert {:error, error} =
               ApiExample.update(
                 example,
                 %{key: "slow-order", expected_updated_at: example.updated_at},
                 opts(ctx)
               )

      assert Exception.message(error) =~ "saved elsewhere since"
      assert {:ok, %{key: "slow"}} = Ash.get(ApiExample, example.id, opts(ctx))
    end
  end

  describe "the order of an operation's examples" do
    setup ctx do
      {:ok, %{definition: definition}} = import_new(ctx, @text)
      {:ok, definition: definition}
    end

    @operation "GET /orders/{id}"

    defp add!(ctx, key) do
      {:ok, example} =
        create_example(ctx, %{operation: @operation, key: key, source: "summary: #{key}\n"})

      example
    end

    defp order(ctx) do
      {:ok, rows} = ApiExample.for_definition(ctx.definition.id, opts(ctx))
      for row <- rows, row.operation == @operation, do: {row.key, row.position}
    end

    defp by_key!(ctx, key) do
      {:ok, %ApiExample{} = example} =
        ApiExample.by_key(ctx.definition.id, @operation, key, opts(ctx))

      example
    end

    test "an import numbers them by key and a new one lands last", ctx do
      assert order(ctx) == [{"found", 0}, {"missing", 1}]

      # "a" sorts first by key, and is listed last.
      assert add!(ctx, "a").position == 2
      assert order(ctx) == [{"found", 0}, {"missing", 1}, {"a", 2}]

      assert {:ok, listed} = ApiExamples.Listing.list(ctx.definition, ctx.user)
      assert Enum.map(listed, & &1.example.key) == ~w(found missing a)

      assert {:ok, stored} = ApiExamples.stored(ctx.tenant.id, ctx.definition.id)
      assert Enum.map(stored, & &1.key) == ~w(found missing a)
    end

    # `missing` moved before `found`, against their keys' order.
    defp missing_first!(ctx) do
      ids = Enum.map(~w(missing found), &by_key!(ctx, &1).id)

      assert {:ok, :moved} =
               ApiExamples.reorder(ctx.tenant.id, ctx.definition.id, @operation, ids,
                 actor: ctx.user
               )
    end

    defp before?(text, first, second) do
      {at, _length} = :binary.match(text, first)
      {other, _length} = :binary.match(text, second)
      at < other
    end

    test "Download writes them in that order", ctx do
      assert {:ok, {text, []}} = ApiDefinitions.whole_source(ctx.definition)
      # The parameter's examples come first in the text.
      assert before?(text, "found:", "missing:")

      missing_first!(ctx)

      assert {:ok, {text, []}} = ApiDefinitions.whole_source(ctx.definition)
      assert text =~ "# Orders by id."
      assert before?(text, "missing:", "found:")

      {:ok, document} = YamlElixir.read_from_string(text)

      assert %{"found" => %{"value" => "o-1"}, "missing" => %{"value" => "o-404"}} =
               document
               |> get_in(["paths", "/orders/{id}", "get", "parameters"])
               |> hd()
               |> Map.fetch!("examples")
    end

    test "a Serve API step writes them in that order, as JSON and as YAML", ctx do
      {:ok, _pid} = SettingsCache.start_test_instance(self())
      SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)
      missing_first!(ctx)

      assert {:ok, %{"api_definition" => read}} =
               StepSettings.resolve_settings(
                 ServeApi,
                 %{"api_definition" => "Orders"},
                 %{tenant_id: ctx.tenant.id, schemas: :newest},
                 SchemaRegistry.lookup(ctx.tenant.id, :newest)
               )

      # The order is in the document: the examples as an ordered object.
      parameter = ["paths", "/orders/{id}", "get", "parameters"]
      refute Map.has_key?(read, "example_order")

      assert [%{"examples" => %Jason.OrderedObject{values: [{"missing", _}, {"found", _}]}}] =
               get_in(read["document"], parameter)

      plain = read["document"] |> Jason.encode!() |> Jason.decode!()

      assert {:ok, %{definition: %{body: json}}} = ServeApi.init(%{"api_definition" => read})

      assert %Jason.OrderedObject{values: [{"missing", _}, {"found", _}]} =
               json
               |> Jason.decode!(objects: :ordered_objects)
               |> get_in(["paths", "/orders/{id}", "get", "parameters"])
               |> hd()
               |> Access.get("examples")

      assert Jason.decode!(json) == plain

      assert {:ok, %{definition: %{body: yaml}}} =
               ServeApi.init(%{"api_definition" => read, "format" => "yaml"})

      assert before?(yaml, "missing:", "found:")
      assert {:ok, document} = YamlElixir.read_from_string(yaml)
      assert document == plain

      # A release serves the order it was made with.
      {:ok, _release} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0")

      assert {:ok, %{"api_definition" => %{"version" => "1.0.0"} = released}} =
               StepSettings.resolve_settings(
                 ServeApi,
                 %{"api_definition" => "Orders", "api_definition_version" => "^1.0"},
                 %{tenant_id: ctx.tenant.id, schemas: :newest},
                 SchemaRegistry.lookup(ctx.tenant.id, :newest)
               )

      assert get_in(released["document"], parameter) == get_in(read["document"], parameter)
    end

    test "the first example of an operation is at 0", ctx do
      {:ok, %{definition: definition}} =
        Import.run(
          ctx.tenant.id,
          ctx.user,
          String.replace(@text, "/orders/{id}", "/items/{id}"),
          {:new, %{name: "Items", namespace: "items", hosts: ["items.example.com"]}}
        )

      {:ok, rows} = ApiExample.for_definition(definition.id, opts(ctx))
      for row <- rows, do: assert(:ok = ApiExample.destroy(row, opts(ctx)))

      assert {:ok, %{position: 0}} =
               ApiExample.create(
                 %{
                   tenant_id: ctx.tenant.id,
                   api_definition_id: definition.id,
                   operation: "GET /items/{id}",
                   key: "first",
                   source: "summary: first\n"
                 },
                 opts(ctx)
               )
    end

    test "a move swaps with the neighbour, keeps the revision and tells the lists", ctx do
      added = add!(ctx, "a")
      tenant_id = ctx.tenant.id
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.topic(tenant_id))

      assert {:ok, :moved} = ApiExamples.move(added, :up, actor: ctx.user)
      assert order(ctx) == [{"found", 0}, {"a", 1}, {"missing", 2}]
      assert_receive {:api_definitions_changed, ^tenant_id}

      assert {:ok, :moved} = ApiExamples.move(by_key!(ctx, "found"), :down, actor: ctx.user)
      assert order(ctx) == [{"a", 0}, {"found", 1}, {"missing", 2}]

      # Neither a revision nor a newer `updated_at`: an editor opened before
      # the move still saves.
      moved = by_key!(ctx, "a")
      assert moved.revision == added.revision
      assert DateTime.compare(moved.updated_at, added.updated_at) == :eq

      assert {:ok, saved} =
               ApiExample.update(
                 moved,
                 %{source: "summary: later\n", expected_updated_at: added.updated_at},
                 opts(ctx)
               )

      # A save keeps the place.
      assert saved.position == 0
      assert saved.revision == added.revision + 1
    end

    test "a move at an edge changes nothing and tells no one", ctx do
      tenant_id = ctx.tenant.id
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.topic(tenant_id))

      assert {:ok, :unchanged} = ApiExamples.move(by_key!(ctx, "found"), :up, actor: ctx.user)
      assert {:ok, :unchanged} = ApiExamples.move(by_key!(ctx, "missing"), :down, actor: ctx.user)
      assert order(ctx) == [{"found", 0}, {"missing", 1}]
      refute_receive {:api_definitions_changed, ^tenant_id}, 50
    end

    test "a move of an example deleted meanwhile is not found and writes nothing", ctx do
      added = add!(ctx, "a")
      :ok = ApiExample.destroy(added, opts(ctx))

      tenant_id = ctx.tenant.id
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.topic(tenant_id))

      assert {:error, :not_found} = ApiExamples.move(added, :up, actor: ctx.user)
      assert {:error, :not_found} = ApiExamples.move(added, :down, actor: ctx.user)
      assert order(ctx) == [{"found", 0}, {"missing", 1}]
      refute_receive {:api_definitions_changed, ^tenant_id}, 50
    end

    test "an import places the file's new examples after the stored ones", ctx do
      assert {:ok, :moved} = ApiExamples.move(by_key!(ctx, "missing"), :up, actor: ctx.user)
      add!(ctx, "a")

      next = ApiExamples.next_positions(rows(ctx, ctx.definition))
      assert next == %{@operation => 3}
      assert {3, next} = ApiExamples.place(next, @operation)
      assert {4, next} = ApiExamples.place(next, @operation)
      assert {0, _next} = ApiExamples.place(next, "GET /other")

      # A position given in the context is taken as it is: nothing is read.
      assert {:ok, %{position: 7}} =
               ApiExample.create(
                 %{
                   tenant_id: ctx.tenant.id,
                   api_definition_id: ctx.definition.id,
                   operation: @operation,
                   key: "placed",
                   source: "summary: placed\n"
                 },
                 Keyword.put(opts(ctx), :context, %{example_position: 7})
               )
    end

    test "reorder writes the order given; an example left out follows", ctx do
      a = add!(ctx, "a")
      missing = by_key!(ctx, "missing")

      assert {:ok, :moved} =
               ApiExamples.reorder(
                 ctx.tenant.id,
                 ctx.definition.id,
                 @operation,
                 [a.id, missing.id],
                 actor: ctx.user
               )

      assert order(ctx) == [{"a", 0}, {"missing", 1}, {"found", 2}]
    end

    test "a reader is refused", ctx do
      reader = TestHelpers.create_user()
      TestHelpers.create_membership(reader, ctx.tenant, "log_viewer")

      assert {:error, :forbidden} = ApiExamples.move(by_key!(ctx, "missing"), :up, actor: reader)
      assert order(ctx) == [{"found", 0}, {"missing", 1}]
    end

    test "a definition release holds them in that order", ctx do
      assert {:ok, :moved} = ApiExamples.move(by_key!(ctx, "missing"), :up, actor: ctx.user)

      assert {:ok, release} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0")

      assert Enum.map(release.examples, & &1["key"]) == ~w(missing found)
    end
  end

  test "a definition release holds the examples and a later edit shows as a change", ctx do
    {:ok, %{definition: definition}} = import_new(ctx, @text)
    {:ok, release} = Versions.release(ctx.tenant.id, definition.id, "1.0.0")

    assert [%{"key" => "found"}, %{"key" => "missing"}] =
             Enum.sort_by(release.examples, & &1["key"])

    [found | _] = rows(ctx, definition)
    {:ok, _found} = ApiExample.update(found, %{source: "summary: changed\n"}, opts(ctx))

    {:ok, definition} = Ash.get(ApiDefinition, definition.id, opts(ctx))
    {:ok, contents} = Versions.contents(ctx.tenant.id, definition)

    assert [{:example, "GET /orders/{id} found", 1, 2}] =
             Versions.changes_since(release, contents)
  end

  test "a Serve API step publishes the examples", ctx do
    {:ok, _pid} = SettingsCache.start_test_instance(self())
    SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)
    {:ok, _result} = import_new(ctx, @text)

    assert {:ok, %{"api_definition" => read}} =
             StepSettings.resolve_settings(
               ServeApi,
               %{"api_definition" => "Orders"},
               %{tenant_id: ctx.tenant.id, schemas: :newest},
               SchemaRegistry.lookup(ctx.tenant.id, :newest)
             )

    get = get_in(read, ["document", "paths", "/orders/{id}", "get"])

    assert get_in(get, ["responses", "404", "content", "application/json", "examples", "missing"]) ==
             %{"value" => %{"error" => "not found"}}
  end

  describe "a document stored with named examples" do
    # As a definition saved before examples were rows holds them.
    setup ctx do
      {:ok, %{definition: definition}} = import_new(ctx, @text)
      {:ok, document} = YamlElixir.read_from_string(@text)

      {:ok, _result} =
        SQL.query(Repo, "UPDATE api_definitions SET document = $1 WHERE id = $2", [
          document,
          Ecto.UUID.dump!(definition.id)
        ])

      {:ok, definition} = Ash.get(ApiDefinition, definition.id, opts(ctx))
      {:ok, definition: definition, document: document}
    end

    defp save_document(ctx, document) do
      ctx.definition
      |> Ash.Changeset.for_update(:update, %{document: document}, opts(ctx))
      |> Ash.update()
    end

    test "saves a change elsewhere, its examples as they were", ctx do
      document = put_in(ctx.document, ["info", "title"], "Orders, renamed")
      assert {:ok, _definition} = save_document(ctx, document)
    end

    test "refuses a change of its examples", ctx do
      path = ["paths", "/orders/{id}", "get", "parameters"]
      [param] = get_in(ctx.document, path)
      param = put_in(param, ["examples", "found", "value"], "o-2")

      assert {:error, error} = save_document(ctx, put_in(ctx.document, path, [param]))
      assert Exception.message(error) =~ "holds named examples"
    end
  end

  test "a release's examples without an operation, a key or a valid body are left out" do
    good = %{"operation" => "GET /a", "key" => "k", "body" => %{"summary" => "s"}}

    assert ApiExamples.from_release([
             good,
             %{"operation" => "GET /a", "key" => "no body"},
             %{"key" => "k", "body" => %{}},
             %{"operation" => "GET /a", "key" => "bad", "body" => %{"nope" => 1}},
             "not a map"
           ]) == [%{operation: "GET /a", key: "k", body: %{"summary" => "s"}}]

    assert ApiExamples.from_release(nil) == []
  end

  describe "an archive import" do
    defp data(examples) do
      {:ok, document} =
        @text
        |> String.replace(~r/\n +examples:\n(?: {10,}.*\n)+/, "\n")
        |> YamlElixir.read_from_string()

      %{
        "name" => "Imported",
        "namespace" => "imported",
        "hosts" => ["imported.example.com"],
        "document" => document,
        "examples" => examples
      }
    end

    defp apply_import(ctx, data) do
      %{api_definitions: ApiDefinitionImport.empty_results()}
      |> ApiDefinitionImport.apply([data], ctx.tenant.id, :update_existing, nil)
      |> Map.fetch!(:api_definitions)
    end

    test "writes nothing of a definition when one of its examples is refused", ctx do
      examples = [
        %{"operation" => "GET /orders/{id}", "key" => "ok", "source" => "summary: fine\n"},
        %{
          "operation" => "GET /orders/{id}",
          "key" => "bad",
          "source" => "summary: x\n",
          "labels" => %{"n" => 1}
        }
      ]

      refute Examples.named_examples?(data([])["document"])
      assert %{failed: 1, created: 0} = apply_import(ctx, data(examples))
      assert {:ok, []} = Ash.read(ApiDefinition, opts(ctx))
      assert {:ok, []} = Ash.read(ApiExample, opts(ctx))
    end

    test "keeps a detached example as it came", ctx do
      source = "responses:\n  - status: \"500\"\n"
      examples = [%{"operation" => "GET /orders/{id}", "key" => "gone", "source" => source}]

      assert %{created: 1, failed: 0} = apply_import(ctx, data(examples))
      assert {:ok, [%{key: "gone"}]} = Ash.read(ApiExample, opts(ctx))
    end
  end

  describe "with release control on" do
    setup ctx do
      {:ok, _pid} = SettingsCache.start_test_instance(self())
      SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, %{definition: definition}} = import_new(%{ctx | tenant: tenant}, @text)
      {:ok, tenant: tenant, definition: definition}
    end

    defp release!(ctx) do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Orders")
      {:ok, active} = Releases.activate(ctx.tenant, ready.id, ctx.user)
      active
    end

    defp summary(ctx, source) do
      {:ok, examples} = ApiExamples.for_traffic(ctx.tenant.id, ctx.definition.id, source)
      examples |> Enum.find(&(&1.key == "found")) |> then(& &1.body["summary"])
    end

    test "live traffic reads the pinned revision; preview reads the newest", ctx do
      release = release!(ctx)
      assert map_size(release.pinned_examples) == 2

      [found | _] = rows(ctx, ctx.definition)
      {:ok, _found} = ApiExample.update(found, %{source: "summary: changed\n"}, opts(ctx))

      assert summary(ctx, :live) == "An order that exists"
      assert summary(ctx, :newest) == "changed"

      release!(ctx)
      assert summary(ctx, :live) == "changed"
    end

    defp live_keys(ctx) do
      {:ok, examples} = ApiExamples.for_traffic(ctx.tenant.id, ctx.definition.id, :live)
      Enum.map(examples, & &1.key)
    end

    defp move_up!(ctx, key) do
      {:ok, %ApiExample{} = example} =
        ApiExample.by_key(ctx.definition.id, "GET /orders/{id}", key, opts(ctx))

      assert {:ok, :moved} = ApiExamples.move(example, :up, actor: ctx.user)
    end

    test "a release serves the order as it was when it was made", ctx do
      # A move writes no version: the order is the release's own.
      move_up!(ctx, "missing")
      first = release!(ctx)

      assert %{"revision" => 1, "position" => _position} =
               first.pinned_examples |> Map.values() |> hd()

      assert live_keys(ctx) == ~w(missing found)

      # A later move does not reach it,
      move_up!(ctx, "found")
      assert live_keys(ctx) == ~w(missing found)

      # the next release has it,
      release!(ctx)
      assert live_keys(ctx) == ~w(found missing)

      # and a rollback to the first serves the first's order again.
      {:ok, _rolled_back} = Releases.roll_back(ctx.tenant.id, first.id, ctx.user)
      assert live_keys(ctx) == ~w(missing found)
    end

    test "a release that pinned revisions alone keeps the versions' order", ctx do
      release = release!(ctx)
      move_up!(ctx, "missing")

      # As a release made before positions were pinned stored them.
      revisions = Map.new(release.pinned_examples, fn {id, pin} -> {id, pin["revision"]} end)

      {:ok, _result} =
        AlterneraProxy.Repo.query(
          "UPDATE pipeline_releases SET pinned_examples = $1 WHERE id = $2",
          [revisions, Ecto.UUID.dump!(release.id)]
        )

      assert live_keys(ctx) == ~w(found missing)
    end

    test "a release file carries the pinned examples to another tenant", ctx do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Serves orders",
          host_pattern: "api.example.com",
          priority: 10,
          before: [
            %{
              "id" => "serve",
              "plugin" => "serve_api",
              "settings" => %{"api_definition" => "Orders"}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        opts(ctx)
      )
      |> Ash.create!(tenant: ctx.tenant.id)

      # A release refuses a step naming an API with no Active version.
      {:ok, _version} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0")
      {:ok, _definition} = ApiDefinition.make_active(ctx.definition, "1.0.0", opts(ctx))

      {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, name: "Orders")
      [found | _] = rows(ctx, ctx.definition)
      {:ok, _found} = ApiExample.update(found, %{source: "summary: later\n"}, opts(ctx))

      {:ok, map} = Exporter.export_release(release, :unmasked)
      yaml = Exporter.to_yaml(map)

      prod = TestHelpers.create_tenant()
      prod_user = TestHelpers.create_user(%{current_tenant_id: prod.id})
      SettingsCache.update_tenant_settings_sync(prod.id, prod)
      {:ok, _prod} = Releases.turn_on(prod, prod_user)

      assert {:ok, results} =
               Importer.apply_import(yaml, prod.id, :create_only, actor: prod_user)

      assert results.pipelines.failed == 0, inspect(results.pipelines.errors)

      {:ok, [definition]} = Ash.read(ApiDefinition, actor: prod_user, tenant: prod.id)
      {:ok, examples} = ApiExamples.stored(prod.id, definition.id)
      assert Enum.map(examples, & &1.key) == ["found", "missing"]
      assert Enum.find(examples, &(&1.key == "found")).body["summary"] == "An order that exists"
    end
  end
end
