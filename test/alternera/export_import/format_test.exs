defmodule Alternera.ExportImport.FormatTest do
  use ExUnit.Case, async: true

  alias Alternera.ExportImport.Format

  describe "current_version/0" do
    # Version 10 carries the tenant's assistant context switches, version 11
    # its own guide topics, version 12 its notes per plugin, version 13 its
    # registry schemas, version 14 its API definitions, version 17 its
    # environments, variables, reverse sites and clients, version 18
    # the records of the resource packages, version 19 the systems and
    # dismissed hosts, version 20 the rename of proxy users to clients,
    # versions 21 to 27 the context module, version 28 the usage plans,
    # trusted issuers and clients' JWT subjects, version 29 the specs, version 30 a
    # request's scenario changes.
    test "returns 30" do
      assert Format.current_version() == 30
    end
  end

  describe "supported?/1" do
    test "returns true for current version" do
      assert Format.supported?(1)
    end

    test "returns false for version higher than current" do
      assert Format.supported?(2)
      assert Format.supported?(3)
      assert Format.supported?(4)
      assert Format.supported?(5)
      assert Format.supported?(6)
      assert Format.supported?(7)
      assert Format.supported?(8)
      assert Format.supported?(9)
      assert Format.supported?(10)
      assert Format.supported?(11)
      assert Format.supported?(12)
      assert Format.supported?(14)
      assert Format.supported?(16)
      assert Format.supported?(17)
      assert Format.supported?(18)
      assert Format.supported?(19)
      assert Format.supported?(20)
      assert Format.supported?(21)
      assert Format.supported?(26)
      assert Format.supported?(27)
      assert Format.supported?(28)
      assert Format.supported?(29)
      assert Format.supported?(30)
      refute Format.supported?(31)
    end

    test "returns false for version 0" do
      refute Format.supported?(0)
    end

    test "returns false for non-integer" do
      refute Format.supported?("1")
      refute Format.supported?(nil)
    end
  end

  describe "migrate/2" do
    # Version 13 carries the registry schemas: an older parsed document
    # gets none, whatever its archive held.
    test "a version 12 document gets an empty schema list" do
      assert {:ok, %{schemas: []}} = Format.migrate(%{schemas: [%{"name" => "a"}]}, 12)

      assert {:ok, %{schemas: [%{"name" => "a"}]}} =
               Format.migrate(%{schemas: [%{"name" => "a"}]}, 13)
    end

    # Version 14 carries the API definitions, likewise.
    test "a version 13 document gets an empty API definition list" do
      assert {:ok, %{api_definitions: []}} =
               Format.migrate(%{api_definitions: [%{"name" => "a"}]}, 13)

      assert {:ok, %{api_definitions: [%{"name" => "a"}]}} =
               Format.migrate(%{api_definitions: [%{"name" => "a"}]}, 14)
    end

    test "a version 17 document needs nothing for the resource records" do
      data = %{resource_records: []}
      assert {:ok, ^data} = Format.migrate(data, 17)
    end

    test "a version 18 document needs nothing for the systems" do
      data = %{tenant_resources: %{}}
      assert {:ok, ^data} = Format.migrate(data, 18)
    end

    test "a version 29 spec's headings are its features" do
      spec = %{
        "name" => "Sales quotations",
        "headings" => ["Create"],
        "scenarios" => [%{"heading" => "Create", "text" => "A quotation is sent"}]
      }

      assert {:ok, %{specs: [migrated]}} = Format.migrate(%{specs: [spec]}, 29)

      assert migrated == %{
               "name" => "Sales quotations",
               "features" => ["Create"],
               "scenarios" => [%{"feature" => "Create", "text" => "A quotation is sent"}]
             }

      # A document without specs stays as it is.
      assert {:ok, %{requests: []}} = Format.migrate(%{requests: []}, 29)
    end

    test "a version 29 request's review is its section checks" do
      checks = %{"request" => %{"state" => "checked", "by" => "Admin"}}
      request = %{"title" => "Orders to ERP", "review" => checks}

      assert {:ok, %{requests: [migrated]}} = Format.migrate(%{requests: [request]}, 29)
      assert migrated == %{"title" => "Orders to ERP", "section_checks" => checks}

      # A current document keeps its key, and one without requests has none.
      assert {:ok, %{requests: [^migrated]}} = Format.migrate(%{requests: [migrated]}, 30)
      refute Map.has_key?(elem(Format.migrate(%{specs: []}, 29), 1), :requests)
    end

    test "returns data unchanged for current version" do
      data = %{"name" => "test"}
      assert {:ok, ^data} = Format.migrate(data, 4)
      assert {:ok, ^data} = Format.migrate(data, 3)
      # Nothing for the older migrations to change either.
      assert {:ok, ^data} = Format.migrate(data, 2)
      assert {:ok, ^data} = Format.migrate(data, 1)
    end

    test "returns error for unsupported higher version" do
      assert {:error, message} = Format.migrate(%{}, 99)
      assert message =~ "Unsupported format version 99"
      assert message =~ "This system supports up to version 30"
      assert message =~ "Please upgrade"
    end

    test "returns error for invalid version" do
      assert {:error, _} = Format.migrate(%{}, "bad")
    end
  end

  describe "validate_version/1" do
    test "accepts valid format_version" do
      assert {:ok, 1} = Format.validate_version(%{"format_version" => 1})
    end

    test "rejects unsupported version" do
      assert {:error, message} = Format.validate_version(%{"format_version" => 99})
      assert message =~ "Unsupported"
    end

    test "rejects non-integer version" do
      assert {:error, _} = Format.validate_version(%{"format_version" => "1"})
    end

    test "rejects missing format_version" do
      assert {:error, _} = Format.validate_version(%{})
    end
  end

  describe "migrate/2 from version 1" do
    test "a script naming the old globals gets them bound from its side" do
      script = fn direction, source ->
        %{
          "plugin" => "script",
          "settings" => %{"direction" => direction, "language" => "lua", "source" => source}
        }
      end

      data = %{
        pipelines: [
          %{
            "name" => "p",
            "steps" => [
              script.("request", "return string.upper(body)"),
              script.("response", "return res.body"),
              %{"plugin" => "rewrite", "settings" => %{"direction" => "request"}}
            ]
          }
        ]
      }

      # Version 1 goes on through version 2 → 3: the steps land in sections.
      assert {:ok,
              %{
                pipelines: [
                  %{"on_receive" => [request, rewrite], "on_send" => [response]} = pipeline
                ]
              }} = Format.migrate(data, 1)

      refute Map.has_key?(pipeline, "steps")

      assert request["settings"]["source"] ==
               "local body, content_type = req.body, req.content_type\nreturn string.upper(body)"

      assert response["settings"]["source"] == "return res.body"

      assert rewrite == %{
               "plugin" => "rewrite",
               "settings" => %{},
               "on_error" => "continue"
             }
    end
  end

  describe "migrate/2 from version 2" do
    test "a document's flat steps go into sections by direction, each continue" do
      data = %{
        pipelines: [
          %{
            "name" => "p",
            "conditions" => [],
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{"direction" => "request", "rewrites" => []}
              },
              %{
                "plugin" => "rewrite",
                "settings" => %{"direction" => "response", "rewrites" => []}
              },
              %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 5_000}}
            ]
          }
        ]
      }

      assert {:ok, %{pipelines: [pipeline]}} = Format.migrate(data, 2)

      assert pipeline == %{
               "name" => "p",
               "conditions" => [],
               "on_receive" => [
                 %{
                   "plugin" => "rewrite",
                   "settings" => %{"rewrites" => []},
                   "on_error" => "continue"
                 },
                 %{
                   "plugin" => "configuration",
                   "settings" => %{"timeout_ms" => 5_000},
                   "on_error" => "continue"
                 }
               ],
               "on_send" => [
                 %{
                   "plugin" => "rewrite",
                   "settings" => %{"rewrites" => []},
                   "on_error" => "continue"
                 }
               ],
               "on_error" => []
             }
    end

    test "a single pipeline's map is split too" do
      assert {:ok, %{"name" => "p", "on_receive" => [], "on_send" => [], "on_error" => []}} =
               Format.migrate(%{"name" => "p", "steps" => []}, 2)
    end

    test "a version 3 document is left as it is" do
      data = %{pipelines: [%{"name" => "p", "on_receive" => [%{"plugin" => "rewrite"}]}]}
      assert {:ok, ^data} = Format.migrate(data, 3)
    end
  end

  describe "migrate/2 from version 7" do
    test "the importer's document gets an empty recipes list, whatever it held" do
      data = %{format_version: 7, pipelines: [], tests: [], recipes: [%{"title" => "stray"}]}
      assert {:ok, %{recipes: [], pipelines: [], tests: []}} = Format.migrate(data, 7)
    end

    test "older versions arrive at 8 the same way" do
      data = %{format_version: 6, settings: nil, pipelines: [], tests: [], recipes: [%{}]}
      assert {:ok, %{recipes: []}} = Format.migrate(data, 6)
    end

    test "a version 8 document keeps its recipes" do
      data = %{format_version: 8, pipelines: [], tests: [], recipes: [%{"title" => "kept"}]}
      assert {:ok, ^data} = Format.migrate(data, 8)
    end

    test "a map without recipes is left as it is" do
      data = %{"name" => "p", "before" => []}
      assert {:ok, ^data} = Format.migrate(data, 7)
    end
  end
end
