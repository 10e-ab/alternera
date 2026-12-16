defmodule Alternera.ExportImport.ReleaseDirectoryTest do
  @moduledoc """
  A release as a directory (`ReleaseDirectory`): the same files for the
  same release, no database ids or export time, and an import of the
  directory that lands the release as the single file does.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Application.PipelinesHooks
  alias Alternera.ExportImport.Archive
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Format
  alias Alternera.ExportImport.Importer
  alias Alternera.ExportImport.ReleaseDirectory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    dev = create_tenant()
    prod = create_tenant()
    dev_user = create_user(%{current_tenant_id: dev.id})
    prod_user = create_user(%{current_tenant_id: prod.id})

    SettingsCache.update_tenant_settings_sync(dev.id, dev)
    SettingsCache.update_tenant_settings_sync(prod.id, prod)

    {:ok, dev} = Releases.turn_on(dev, dev_user)
    {:ok, prod} = Releases.turn_on(prod, prod_user)

    dev_svc = create_client(dev, %{display_name: "svc"})

    callee = pipeline!(dev, dev_user, "Tax rates", %{})

    caller =
      pipeline!(dev, dev_user, "Orders / v2", %{
        before: [
          %{"id" => "rates", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
        ],
        access_clients: [to_string(dev_svc.id)]
      })

    {:ok, release} = Releases.create(dev.id, dev_user, name: "Moved")

    %{
      dev: dev,
      prod: prod,
      dev_user: dev_user,
      prod_user: prod_user,
      release: release,
      callee: callee,
      caller: caller
    }
  end

  defp pipeline!(tenant, user, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "moved.example.com",
          priority: 10,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp files!(release) do
    {:ok, map} = Exporter.export_release(release, :unmasked)
    ReleaseDirectory.files(map, %{"environment" => "QA"})
  end

  test "a file per pipeline, the same bytes on every export", ctx do
    files = files!(ctx.release)

    assert Enum.map(files, &elem(&1, 0)) == [
             "pipelines/Orders-v2.yaml",
             "pipelines/Tax-rates.yaml",
             "release.yaml"
           ]

    assert files!(ctx.release) == files
  end

  test "no database ids, number or export time; the names stand in", ctx do
    files = files!(ctx.release)
    text = Enum.map_join(files, "\n", &elem(&1, 1))

    for id <- [ctx.callee.id, ctx.caller.id, ctx.release.id] do
      refute text =~ to_string(id)
    end

    refute text =~ "exported_at"
    refute text =~ ~r/^number:/m

    {:ok, header} =
      files |> List.keyfind("release.yaml", 0) |> elem(1) |> YamlElixir.read_from_string()

    assert header["source"] == %{
             "installation" => ReleaseDirectory.installation(),
             "release" => ctx.release.version,
             "environment" => "QA"
           }

    {:ok, orders} =
      files
      |> List.keyfind("pipelines/Orders-v2.yaml", 0)
      |> elem(1)
      |> YamlElixir.read_from_string()

    assert orders["name"] == "Orders / v2"
    assert orders["access_clients_by_name"] == ["svc"]
    assert orders["access_clients"] == []

    assert [%{"configuration" => %{"pipeline_name" => "Tax rates"} = config}] = orders["before"]
    refute Map.has_key?(config, "pipeline_id")
  end

  test "names that make the same file name are told apart in name order" do
    files =
      ReleaseDirectory.files(%{
        "resource_type" => "pipeline_release",
        "format_version" => 1,
        "pipelines" => [%{"name" => "a-b"}, %{"name" => "A b"}, %{"name" => "a b"}]
      })

    assert for({"pipelines/" <> name, _} <- files, do: name) ==
             ["A-b.yaml", "a-b-2.yaml", "a-b-3.yaml"]
  end

  test "a frozen test's stub of a call in the release names its callee by name, not id" do
    callee = Ecto.UUID.generate()
    outside = Ecto.UUID.generate()

    test = %{
      "name" => "t",
      "staleness" => %{"headers" => %{"#{callee}/rates" => ["date"]}},
      "stubs" => [
        %{"kind" => "call", "pipeline_id" => callee},
        %{"kind" => "upstream", "pipeline_id" => "owner"},
        %{"kind" => "call", "pipeline_id" => outside}
      ]
    }

    files =
      ReleaseDirectory.files(%{
        "resource_type" => "pipeline_release",
        "format_version" => 1,
        "pipelines" => [
          %{"id" => callee, "name" => "Tax rates"},
          %{"id" => Ecto.UUID.generate(), "name" => "Orders", "tests" => [test]}
        ]
      })

    text = Enum.map_join(files, "\n", &elem(&1, 1))
    refute text =~ callee

    {:ok, read} = ReleaseDirectory.read(files)
    orders = Enum.find(read["pipelines"], &(&1["name"] == "Orders"))
    tax_id = ReleaseDirectory.name_id("pipeline", "Tax rates")

    assert [%{"stubs" => stubs, "staleness" => staleness}] = orders["tests"]
    assert Enum.map(stubs, & &1["pipeline_id"]) == [tax_id, "owner", outside]
    assert staleness == %{"headers" => %{"#{tax_id}/rates" => ["date"]}}
    assert Enum.find(read["pipelines"], &(&1["name"] == "Tax rates"))["id"] == tax_id
  end

  test "an import of the zipped directory lands a ready release, calls and access by name",
       ctx do
    prod_svc = create_client(ctx.prod, %{display_name: "svc"})
    {:ok, zip} = ctx.release |> files!() |> ReleaseDirectory.zip("release-1.0.0")

    assert {:ok, %{release: _number, release_version: "1.0.0"}} =
             Importer.apply_import(zip, ctx.prod.id, :create_only, actor: ctx.prod_user)

    landed = Map.new(Ash.read!(Pipeline, tenant: ctx.prod.id, authorize?: false), &{&1.name, &1})
    tax = Map.fetch!(landed, "Tax rates")
    orders = Map.fetch!(landed, "Orders / v2")

    assert [%{"settings" => %{"pipeline_id" => called}}] = orders.before
    assert called == to_string(tax.id)
    assert orders.access_clients == [to_string(prod_svc.id)]

    # Turning release control on made a release of its own.
    [release] =
      PipelineRelease
      |> Ash.read!(tenant: ctx.prod.id, authorize?: false)
      |> Enum.filter(& &1.imported_from)

    assert is_nil(release.activated_at)
    assert release.imported_from["name"] == "Moved"
    assert release.imported_from["source"]["environment"] == "QA"
  end

  test "a directory without release.yaml is no release; a broken file is named" do
    refute ReleaseDirectory.release?([{"pipelines/a.yaml", "name: a"}])
    assert ReleaseDirectory.release?([{"r/release.yaml", "x: 1"}])
    refute ReleaseDirectory.release?([{"a/b/release.yaml", "x: 1"}])

    assert {:error, ["pipelines/a.yaml is not valid YAML."]} =
             ReleaseDirectory.read([
               {"release.yaml", "format_version: 1\nresource_type: pipeline_release\n"},
               {"pipelines/a.yaml", "name: [unclosed"}
             ])
  end

  test "release.yaml is read as a release, whatever resource_type it names" do
    for type <- ["tenant_settings", "test", "resource_records", "pipeline", nil] do
      header = if type, do: "resource_type: #{type}\n", else: ""

      assert {:error, [message]} =
               ReleaseDirectory.read([{"release.yaml", "format_version: 1\n" <> header}])

      assert message =~ "must have resource_type pipeline_release"
    end
  end

  test "a YAML file over the archive's entry limit is refused before it is parsed" do
    big = "note: " <> String.duplicate("a", Archive.max_yaml_entry_size())

    assert {:error, ["release.yaml is too large" <> _]} =
             ReleaseDirectory.read([{"release.yaml", big}])

    header = {"release.yaml", "format_version: 1\nresource_type: pipeline_release\n"}

    assert {:error, ["pipelines/a.yaml is too large" <> _]} =
             ReleaseDirectory.read([header, {"pipelines/a.yaml", big}])
  end

  test "a git import lands a release or nothing: a settings header writes no settings", ctx do
    before = Ash.get!(Alternera.Accounts.Tenant, ctx.prod.id, authorize?: false)

    files = [
      {"release.yaml",
       "format_version: #{Format.current_version()}\n" <>
         "resource_type: tenant_settings\nmasking:\n  mask_headers: [x-planted]\n"}
    ]

    assert {:error, _message} =
             PipelinesHooks.import_release_files(
               files,
               ctx.prod.id,
               Alternera.SystemActor.new(),
               %{branch: "release/prod", commit: "abc"}
             )

    # An archive that is no release at all (settings.yaml, no release.yaml)
    # is refused under `release_only` before anything is written.
    {:ok, {_, zip}} =
      :zip.create(
        ~c"x.zip",
        [
          {~c"meta.yaml", "format_version: #{Format.current_version()}\n"},
          {~c"settings.yaml", "masking:\n  mask_headers: [x-planted]\n"}
        ],
        [:memory]
      )

    assert {:error, ["Only a release" <> _]} =
             Importer.apply_import(zip, ctx.prod.id, :overwrite_all,
               actor: Alternera.SystemActor.new(),
               release_only: true
             )

    after_import = Ash.get!(Alternera.Accounts.Tenant, ctx.prod.id, authorize?: false)
    assert after_import.mask_headers == before.mask_headers
    refute "x-planted" in (after_import.mask_headers || [])
  end

  test "a file in a release folder that is not read is refused by name; others are left" do
    header = {"release.yaml", "format_version: 1\nresource_type: pipeline_release\n"}

    assert {:error, [message]} =
             ReleaseDirectory.read([header, {"pipelines/a.yml", "name: a"}])

    assert message =~ "pipelines/a.yml"

    assert {:ok, %{"pipelines" => [%{"name" => "a"}]}} =
             ReleaseDirectory.read([header, {"README.md", "x"}, {"pipelines/a.yaml", "name: a"}])
  end

  test "the system's files (.DS_Store, __MACOSX) are neither read nor refused" do
    assert {:ok, %{"pipelines" => [%{"name" => "a"}]}} =
             ReleaseDirectory.read([
               {"rel/release.yaml", "format_version: 1\nresource_type: pipeline_release\n"},
               {"rel/pipelines/a.yaml", "name: a"},
               {"rel/pipelines/.DS_Store", <<0, 1, 2>>},
               {"rel/pipelines/._a.yaml", <<0, 5, 22, 7>>},
               {"__MACOSX/rel/pipelines/._a.yaml", <<0, 5, 22, 7>>}
             ])
  end

  test "a release file beside the folder that holds release.yaml is refused by name" do
    header = {"rel/release.yaml", "format_version: 1\nresource_type: pipeline_release\n"}

    assert {:error, [message]} =
             ReleaseDirectory.read([header, {"pipelines/b.yaml", "name: b"}])

    assert message =~ "pipelines/b.yaml lies outside rel/"

    assert {:error, [_]} = ReleaseDirectory.read([header, {"old/pipelines/b.yaml", "name: b"}])

    assert {:ok, _} = ReleaseDirectory.read([header, {"README.md", "x"}])
  end

  test "a zipped directory's YAML in its folder keeps the entry size limit" do
    big = String.duplicate("a", 1024 * 1024 + 1)
    {:ok, zip} = ReleaseDirectory.zip([{"pipelines/a.yaml", big}], "release-1")

    assert {:error, message} = Archive.read_files(zip)
    assert message =~ "release-1/pipelines/a.yaml is too large"
  end

  test "requires names the variables without today's values" do
    files =
      ReleaseDirectory.files(%{
        "resource_type" => "pipeline_release",
        "format_version" => 1,
        "requires" => %{
          "variables" => [%{"name" => "region", "kind" => "plain", "value" => "eu"}]
        }
      })

    {:ok, header} =
      files |> List.keyfind("release.yaml", 0) |> elem(1) |> YamlElixir.read_from_string()

    assert header["requires"]["variables"] == [%{"name" => "region", "kind" => "plain"}]
  end

  test "a name reads as the same id everywhere, never a stored one" do
    id = ReleaseDirectory.name_id("pipeline", "Orders")
    assert id == ReleaseDirectory.name_id("pipeline", "Orders")
    assert {:ok, _} = Ecto.UUID.cast(id)
    refute id == ReleaseDirectory.name_id("client", "Orders")
  end
end
