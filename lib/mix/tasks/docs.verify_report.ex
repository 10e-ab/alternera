defmodule Mix.Tasks.Docs.VerifyReport do
  @shortdoc "Lists user-guide pages whose verified marker is behind the release"

  @moduledoc """
  Reports the pages of the in-app user guide (`docs/user/*.md`) whose
  `verified:` front matter is older than the release, so they can be
  re-read before a release is tagged.

      mix docs.verify_report
      mix docs.verify_report --against 0.2.0

  Compares every written page's `verified` marker with the application
  version (`version:` in `mix.exs`), or with `--against VERSION`. Generated
  pages are always current and are not listed. Nor are the pages of
  packages outside this project (plugins and resource packages from Hex or
  another checkout): each is re-read in its own repository, with its
  package's release; the report names them. Exits 1 when any page is
  stale. The task itself is not part of `mix precommit` or CI, but the
  user guide's tests are (`UserDocsTest` asserts no page is stale for
  this build), so bumping the version fails the build until every page
  has been re-read.
  """

  use Boundary, classify_to: AlterneraWeb

  use Mix.Task

  alias AlterneraWeb.UserDocs

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: [against: :string, help: :boolean]) do
      {opts, [], []} ->
        if opts[:help], do: Mix.shell().info(@moduledoc), else: report(opts[:against])

      {_opts, _positional, invalid} ->
        Mix.raise("unknown arguments #{inspect(invalid)}\n\n" <> @moduledoc)
    end
  end

  defp report(against) do
    version = against || UserDocs.app_version()

    case Version.parse(version) do
      {:ok, _} -> :ok
      :error -> Mix.raise("#{inspect(version)} is not a version (expected e.g. 0.1.0)")
    end

    written = Enum.reject(UserDocs.all(), &(&1.generated or &1.external))
    external = Enum.filter(UserDocs.all(), & &1.external)
    stale = UserDocs.stale_pages(version)

    Mix.shell().info(
      "#{length(written)} written pages, checked against release #{version} " <>
        "(#{length(UserDocs.all()) - length(written) - length(external)} generated pages are always current)"
    )

    if external != [] do
      Mix.shell().info(
        "#{length(external)} pages from packages outside this project, " <>
          "re-read with their own releases: " <> Enum.map_join(external, ", ", & &1.slug)
      )
    end

    case stale do
      [] ->
        Mix.shell().info("no stale pages")

      stale ->
        for page <- stale do
          Mix.shell().info("  #{String.pad_trailing(page.slug, 32)} verified #{page.verified}")
        end

        Mix.raise(
          "#{length(stale)} stale page(s): re-read each against release #{version} and bump its verified marker"
        )
    end
  end
end
