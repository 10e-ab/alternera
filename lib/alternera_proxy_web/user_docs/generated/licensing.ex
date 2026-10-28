defmodule AlterneraProxyWeb.UserDocs.Generated.Licensing do
  @moduledoc """
  The `reference-licensing` page of the user guide: every feature
  `AlterneraProxy.Licensing` knows, whether the free tier has it, and its
  one-sentence description — emitted as Markdown at compile time and built
  by `AlterneraProxyWeb.UserDocs` like a written page. Contract:
  `specs/039-user-guide-full/contracts/generated-reference.md`.
  """

  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.UserDocs.Generated.Markdown
  alias AlterneraProxyWeb.UserDocs.Omitted

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    rows =
      for feature <- Licensing.features(),
          not Omitted.omitted?({:licensing_feature, feature}) do
        free = if feature in Licensing.free_features(), do: "yes", else: "no"
        [Markdown.code(feature), free, Licensing.description(feature)]
      end

    Markdown.front_matter(
      title: "Licensed features",
      section: "Reference",
      order: 40,
      summary: "Every feature a licence can enable, and which ones the free tier includes."
    ) <>
      """
      This page lists the features a licence controls. Most of the proxy is
      not on it and is never gated: recording and searching traffic,
      pipelines, mocks and spies, tests, certificates and the APIs all work on
      any installation.

      Of the features that are listed, only the ones marked free are on
      without a licence; a licence turns on the rest, and an installation
      can override any single flag in its configuration. Whether an
      installation can hold a licence at all is decided when it is
      started: with `ALTERNERA_PROXY_PRO=true` it is licensable, and the
      pages of this guide mark gated content with a badge, which means the
      feature is listed here with "no" in the free-tier column. Without
      it, the installation is the Free edition: it takes no licence key,
      and this guide leaves the gated pages and sections out.

      ## Features

      """ <>
      Markdown.table(["Feature", "Free tier", "Description"], rows)
  end
end
