defmodule ReactiveProxyWeb.UserDocsScreenshotsTest do
  @moduledoc """
  Consistency of `docs/user/screenshots.json` with the images on disk and
  the pages that use them. The captures themselves are a maintainer job
  (`scripts/docs_screenshots/`), never CI. Contract:
  `specs/039-user-guide-full/contracts/screenshot-manifest.md`.

  `docs/user/images/` is not in version control (see `.gitignore`), so a
  clone has no captures until someone runs the capture tool. The two tests
  that read the directory therefore check the set is *complete and named
  correctly whenever it is non-empty*, and pass on an empty one — a partial
  or misnamed set is still an error, an absent one is not.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.UserDocs

  @docs_dir Path.expand("../../docs/user", __DIR__)
  @manifest Path.join(@docs_dir, "screenshots.json")
  @images_dir Path.join(@docs_dir, "images")

  setup_all do
    assert File.exists?(@manifest), "#{@manifest} is missing"
    manifest = @manifest |> File.read!() |> Jason.decode!()
    {:ok, manifest: manifest, entries: manifest["entries"]}
  end

  defp page_source(slug), do: File.read!(Path.join(@docs_dir, slug <> ".md"))

  # Capture files present on this machine, ".gitkeep" and friends excluded.
  defp captures do
    case File.ls(@images_dir) do
      {:ok, files} -> Enum.filter(files, &(Path.extname(&1) in ~w(.png .webp)))
      {:error, _} -> []
    end
  end

  test "the manifest has defaults and well-formed, unique entry ids", %{
    manifest: m,
    entries: entries
  } do
    assert %{"viewport" => %{"width" => _, "height" => _, "scale" => _}} = m["defaults"]
    ids = Enum.map(entries, & &1["id"])
    assert ids == Enum.uniq(ids)
    for id <- ids, do: assert(id =~ ~r/\A[a-z0-9-]+\z/, id)

    for entry <- entries do
      assert is_binary(entry["route"]), entry["id"]
      assert is_binary(entry["clip"]), entry["id"]
      assert is_list(entry["used_by"]) and entry["used_by"] != [], entry["id"]

      for action <- entry["actions"] || [] do
        assert map_size(action) == 1, "#{entry["id"]}: #{inspect(action)}"
        [{kind, _}] = Map.to_list(action)
        assert kind in ~w(click fill wait hover scroll), "#{entry["id"]}: #{inspect(action)}"
      end
    end
  end

  test "every entry has both theme images on disk, once any have been captured", %{
    entries: entries
  } do
    if captures() != [] do
      missing =
        for entry <- entries,
            theme <- ~w(light dark),
            Path.wildcard(Path.join(@images_dir, "#{entry["id"]}-#{theme}.*")) == [],
            do: "#{entry["id"]}-#{theme}"

      assert missing == [],
             "captures exist but these are missing: #{Enum.join(missing, ", ")}. " <>
               "Re-run scripts/docs_screenshots/capture.mjs."
    end
  end

  test "every used_by page exists and references the image", %{entries: entries} do
    for entry <- entries, slug <- entry["used_by"] do
      assert {:ok, _} = UserDocs.fetch(slug), "#{entry["id"]}: no page #{slug}"

      assert page_source(slug) =~ "images/#{entry["id"]}-light.png",
             "#{slug} does not use #{entry["id"]}"
    end
  end

  test "every image a page references has an entry that lists the page", %{entries: entries} do
    for page <- UserDocs.all(),
        not page.generated,
        [_, id] <- Regex.scan(~r{images/([a-z0-9-]+)-light\.[a-z]+}, page_source(page.slug)) do
      entry = Enum.find(entries, &(&1["id"] == id))
      assert entry, "#{page.slug} references #{id} which has no manifest entry"
      assert page.slug in entry["used_by"], "#{id} is used by #{page.slug} but used_by omits it"
    end
  end

  test "no image file lacks a manifest entry", %{entries: entries} do
    ids = MapSet.new(entries, & &1["id"])

    orphans =
      for file <- captures(),
          base = Path.rootname(file),
          id = String.replace(base, ~r/-(light|dark)\z/, ""),
          not MapSet.member?(ids, id),
          do: file

    assert orphans == [], "files without a manifest entry: #{inspect(orphans)}"
  end
end
