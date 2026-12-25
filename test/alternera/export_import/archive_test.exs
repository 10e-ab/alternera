defmodule Alternera.ExportImport.ArchiveTest do
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Format
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  describe "create_archive/4" do
    test "produces valid ZIP with correct folder structure", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      {:ok, pipeline} = create_pipeline_resource(tenant, user)

      assert {:ok, zip_binary} = Archive.create_archive([test], [pipeline], tenant)
      assert is_binary(zip_binary)

      # Extract and verify structure
      assert {:ok, contents} = Archive.extract_archive(zip_binary)
      assert contents.meta != nil
      assert contents.settings != nil
      assert length(contents.pipelines) == 1
      assert length(contents.tests) == 1
    end

    test "meta.yaml contains format_version and resource counts", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test1} = create_test_resource(tenant, user)
      {:ok, test2} = create_test_resource(tenant, user)
      {:ok, pipeline} = create_pipeline_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test1, test2], [pipeline], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.meta["format_version"] ==
               Format.current_version()

      assert contents.meta["source_tenant"] == tenant.name
      assert contents.meta["resource_counts"]["tests"] == 2
      assert contents.meta["resource_counts"]["pipelines"] == 1
      assert contents.meta["resource_counts"]["settings"] == 1
      assert contents.meta["exported_at"] != nil
    end

    # The import would refuse it (`read_files/1`), so the export says so
    # instead of writing a file that cannot be read back.
    test "refuses resource records over the import's limit", %{tenant: tenant} do
      record = %{"id" => "x", "code" => String.duplicate("a", 1024)}
      records = List.duplicate(record, div(Archive.max_resource_records_size(), 1024) + 1)
      doc = %{"resource" => "finance.currency", "records" => records}

      assert {:error, {:too_large, message}} =
               Archive.create_archive([], [], tenant, resource_records: [doc])

      assert message =~ "could not be imported again"
      assert message =~ "resource records are too large"
    end

    test "resources whose names sanitise alike get distinct entries", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test1} = create_test_resource(tenant, user, %{name: "Foo Bar"})
      {:ok, test2} = create_test_resource(tenant, user, %{name: "foo_bar"})
      {:ok, pipeline1} = create_pipeline_resource(tenant, user, %{name: "Pipeline One"})
      {:ok, pipeline2} = create_pipeline_resource(tenant, user, %{name: "pipeline one"})

      {:ok, zip_binary} = Archive.create_archive([test1, test2], [pipeline1, pipeline2], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert length(contents.tests) == 2
      assert length(contents.pipelines) == 2

      {:ok, entries} = :zip.unzip(zip_binary, [:memory])
      names = Enum.map(entries, fn {name, _} -> to_string(name) end)
      assert "tests/mocks/foo_bar.yaml" in names
      assert "tests/mocks/foo_bar-2.yaml" in names
      assert "pipelines/pipeline_one.yaml" in names
      assert "pipelines/pipeline_one-2.yaml" in names
    end

    test "settings.yaml contains tenant settings", %{tenant: tenant} do
      {:ok, zip_binary} = Archive.create_archive([], [], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.settings["format_version"] ==
               Format.current_version()

      assert contents.settings["resource_type"] == "tenant_settings"
      assert is_map(contents.settings["recording"])
      assert is_map(contents.settings["protocol"])
    end

    test "leaves settings.yaml out on request and counts it as absent", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test} = create_test_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test], [], tenant, include_settings: false)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.settings == nil
      assert contents.meta["resource_counts"]["settings"] == 0
      assert contents.meta["resource_counts"]["tests"] == 1
      assert length(contents.tests) == 1
    end

    test "writes the recipes it is given to recipes/ and counts them", %{tenant: tenant} do
      recipes =
        for title <- ["Add a trace header", "Drop the cookie"] do
          %Recipe{
            tenant_id: tenant.id,
            title: title,
            slug: RecipeIndex.slug(title),
            description: "One line.",
            category: :headers,
            labels: %{"plugin" => "set"},
            pipeline_text: "name: #{title}\nbefore: []\n",
            tests_text: "- name: it works\n  request: {method: GET}\n",
            stale: title == "Drop the cookie",
            stale_reason: if(title == "Drop the cookie", do: "a test fails")
          }
        end

      {:ok, zip_binary} = Archive.create_archive([], [], tenant, recipes: recipes)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.meta["resource_counts"]["recipes"] == 2

      {:ok, entries} = :zip.unzip(zip_binary, [:memory])
      names = Enum.map(entries, fn {name, _} -> to_string(name) end)
      assert "recipes/add_a_trace_header.yaml" in names
      assert "recipes/drop_the_cookie.yaml" in names

      by_slug = Map.new(contents.recipes, &{&1["slug"], &1})
      trace = by_slug["add_a_trace_header"]
      assert trace["resource_type"] == "recipe"
      assert trace["format_version"] == Format.current_version()
      assert trace["category"] == "headers"
      assert trace["labels"] == %{"plugin" => "set"}
      # The texts come back byte for byte.
      assert trace["pipeline_text"] == "name: Add a trace header\nbefore: []\n"
      assert trace["tests_text"] == "- name: it works\n  request: {method: GET}\n"
      refute trace["stale"]
      refute Map.has_key?(trace, "id")
      refute Map.has_key?(trace, "source_pipeline_id")

      assert by_slug["drop_the_cookie"]["stale"] == true
      assert by_slug["drop_the_cookie"]["stale_reason"] == "a test fails"
    end

    test "a recipe holding a masked value is left out and not counted", %{tenant: tenant} do
      masked = %Recipe{
        tenant_id: tenant.id,
        title: "Leaky",
        slug: "leaky",
        description: "Holds a token.",
        category: :other,
        labels: %{},
        pipeline_text: "name: leaky\n",
        tests_text: "- name: leaks\n  value: masked:0123abcd\n"
      }

      {:ok, zip_binary} = Archive.create_archive([], [], tenant, recipes: [masked])
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.recipes == []
      assert contents.meta["resource_counts"]["recipes"] == 0
    end

    test "handles empty tests and pipelines", %{tenant: tenant} do
      assert {:ok, zip_binary} = Archive.create_archive([], [], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.tests == []
      assert contents.pipelines == []
      assert contents.recipes == []
      assert contents.meta["resource_counts"]["tests"] == 0
      assert contents.meta["resource_counts"]["pipelines"] == 0
      assert contents.meta["resource_counts"]["recipes"] == 0
    end
  end

  describe "extract_archive/1" do
    test "parses ZIP and returns structured contents", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      {:ok, pipeline} = create_pipeline_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test], [pipeline], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert is_map(contents.meta)
      assert is_map(contents.settings)
      assert is_list(contents.pipelines)
      assert is_list(contents.tests)
      assert is_map(contents.bodies)
    end

    test "returns error for invalid ZIP",
      do: assert({:error, _} = Archive.extract_archive("not a zip"))
  end

  describe "extract_archive/1 limits" do
    test "refuses on the declared size, before inflating anything" do
      zip = zip!([{~c"bodies/abc.bin", "small"}]) |> declare_size(200 * 1024 * 1024)

      assert {:error, message} = Archive.extract_archive(zip)
      assert message =~ "Archive too large"
    end

    test "refuses an entry that inflates past its declared size" do
      zip = zip!([{~c"bodies/abc.bin", :binary.copy(<<0>>, 1024 * 1024)}]) |> declare_size(10)

      assert {:error, message} = Archive.extract_archive(zip)
      assert message =~ "larger than its declared size"
    end

    test "refuses a stored entry that is larger than its declared size" do
      zip = zip!([{~c"bodies/abc.bin", "uncompressed"}], compress: []) |> declare_size(4)

      assert {:error, message} = Archive.extract_archive(zip)
      assert message =~ "larger than its declared size"
    end

    test "refuses an archive with too many entries" do
      entries = for n <- 1..10_001, do: {~c"rules/r#{n}.yaml", ""}

      assert {:error, message} = Archive.extract_archive(zip!(entries))
      assert message =~ "too many entries"
    end

    test "refuses a YAML entry over 1 MB, by name, without parsing it" do
      oversized = "name: big\n# " <> String.duplicate("a", 1024 * 1024)

      for name <- ~w(meta.yaml settings.yaml pipelines/big.yaml tests/mocks/big.yaml) do
        zip = zip!([{~c"meta.yaml", "format_version: 1\n"}, {to_charlist(name), oversized}])

        assert {:error, message} = Archive.extract_archive(zip)
        assert message =~ name
        assert message =~ "1 MB"
      end
    end

    # Every directory the parser reads YAML from is held to the limit, by
    # its archive name: `variables/`, not its group's `tenant_variables`.
    test "refuses an oversized YAML entry in every directory the parser reads" do
      oversized = "key: " <> String.duplicate("a", 1024 * 1024)

      dirs = ~w(pipelines tests recipes schemas api_definitions environments variables
                reverse_sites clients systems dismissed_hosts people request_types requests
                conversation_messages conversation_files work_tasks alerts alert_rules
                alert_entries)

      for dir <- dirs, name = "#{dir}/big.yaml" do
        zip = zip!([{~c"meta.yaml", "format_version: 1\n"}, {to_charlist(name), oversized}])

        assert {:error, message} = Archive.extract_archive(zip), name
        assert message =~ name
      end
    end

    test "refuses resource records over 32 MB on the declared size, before inflating" do
      zip =
        zip!([{~c"resources/finance.currency.json", ~s({"records": []})}])
        |> declare_size(33 * 1024 * 1024)

      assert {:error, message} = Archive.extract_archive(zip)
      assert message =~ "resource records are too large"
      assert message =~ "32 MB"
    end

    # Many files each under any one-file cap could still fill the archive,
    # so the limit is on the files together.
    test "holds the resource records to 32 MB together, not each file" do
      padding = String.duplicate(" ", 17 * 1024 * 1024)
      json = ~s({"records": []}) <> padding

      one = zip!([{~c"resources/a.b.json", json}])
      assert {:ok, %{resource_records: [%{"records" => []}]}} = Archive.extract_archive(one)

      two = zip!([{~c"resources/a.b.json", json}, {~c"resources/a.c.json", json}])
      assert {:error, message} = Archive.extract_archive(two)
      assert message =~ "resource records are too large"
    end

    # Each under its own 1 MB, together over 50 MB: refused before any is
    # inflated or parsed.
    test "holds the YAML entries to 50 MB together" do
      entry = "key: " <> String.duplicate("a", 1024 * 1024 - 100)
      entries = for n <- 1..51, do: {~c"pipelines/p#{n}.yaml", entry}

      assert {:error, message} = Archive.extract_archive(zip!(entries))
      assert message =~ "YAML entries are too large"
      assert message =~ "50 MB"
    end

    test "a body file is not held to the YAML limit" do
      body = :binary.copy(<<0>>, 2 * 1024 * 1024)
      zip = zip!([{~c"bodies/abc.bin", body}])

      assert {:ok, %{bodies: %{"abc" => ^body}}} = Archive.extract_archive(zip)
    end

    test "reads a stored entry" do
      zip = zip!([{~c"bodies/abc.bin", "uncompressed"}], compress: [])

      assert {:ok, %{bodies: %{"abc" => "uncompressed"}}} = Archive.extract_archive(zip)
    end

    test "reads an entry too large for one inflate step" do
      body = :crypto.strong_rand_bytes(64 * 1024) |> :binary.copy(8)
      zip = zip!([{~c"bodies/abc.bin", body}])

      assert {:ok, %{bodies: %{"abc" => ^body}}} = Archive.extract_archive(zip)
    end

    test "refuses an entry whose content does not match its checksum" do
      zip = zip!([{~c"bodies/abc.bin", "uncompressed"}], compress: [])
      {at, _} = :binary.match(zip, "uncompressed")
      <<head::binary-size(^at), _::8, tail::binary>> = zip

      assert {:error, message} = Archive.extract_archive(head <> "U" <> tail)
      assert message =~ "checksum"
    end
  end

  describe "round-trip" do
    test "create → extract preserves all data", %{tenant: tenant, user: user} do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          name: "Login Mock",
          status_code: 200,
          response_text_body: ~s({"token": "abc"}),
          response_content_type: "application/json"
        })

      {:ok, pipeline} =
        create_pipeline_resource(tenant, user, %{
          name: "API Redirect",
          conditions: [%{"type" => "path", "value" => "/api"}]
        })

      {:ok, zip} = Archive.create_archive([test], [pipeline], tenant)
      {:ok, contents} = Archive.extract_archive(zip)

      [exported_test] = contents.tests
      assert exported_test["name"] == "Login Mock"
      assert exported_test["response"]["status_code"] == 200
      assert exported_test["response"]["body"] == ~s({"token": "abc"})

      [exported_pipeline] = contents.pipelines
      assert exported_pipeline["name"] == "API Redirect"
      assert exported_pipeline["conditions"] == [%{"type" => "path", "value" => "/api"}]
    end
  end

  # Helpers

  defp zip!(entries, opts \\ []) do
    {:ok, {_name, zip}} = :zip.create(~c"import.zip", entries, [:memory | opts])
    zip
  end

  # Rewrites the uncompressed size a single-entry archive declares, in its
  # local header (at offset 0) and in its central directory.
  defp declare_size(zip, size) do
    {central, _} = zip |> :binary.matches(<<"PK", 1, 2>>) |> List.last()

    zip |> put_uint32(22, size) |> put_uint32(central + 24, size)
  end

  defp put_uint32(binary, at, value) do
    <<head::binary-size(^at), _::32, tail::binary>> = binary
    <<head::binary, value::little-32, tail::binary>>
  end

  defp create_test_resource(tenant, user, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200
    }

    TestResource
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp create_pipeline_resource(tenant, user, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Pipeline #{System.unique_integer([:positive])}",
      host_pattern: "example.com",
      priority: 100,
      enabled: true
    }

    Pipeline
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
