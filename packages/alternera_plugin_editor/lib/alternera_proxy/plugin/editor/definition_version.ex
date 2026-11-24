defmodule AlterneraProxy.Plugin.Editor.DefinitionVersion do
  @moduledoc """
  The Version field of a step that reads an API definition, or a schema
  namespace of one, as the step editors draw it: what its `<.suggest_input>`
  offers (`suggestions/1`), whether a version reads the draft (`draft?/1`)
  and the lines under it (`hints/1`).

  The definition is an entry of the editor's `api_definitions`
  (`AlterneraProxy.Plugin.Editor`): `versions` its releases, highest first,
  and, where the page can open it, `open_key` (its Workbench tab) and
  `href` (the APIs tab, for a page without the Workbench). With them, the
  line for a definition with no releases links to it, where its Releases
  tab makes one.
  """

  use Phoenix.Component

  @typedoc "An entry as the `SuggestInput` hook reads it."
  @type suggestion :: %{value: String.t(), description: String.t()}

  # How many released versions the line under Version names.
  @shown 5

  @doc "The releases of `definition`, highest first; `[]` for none or no definition."
  @spec versions(map() | nil) :: [String.t()]
  def versions(%{versions: versions}) when is_list(versions), do: versions
  def versions(_definition), do: []

  @doc "Whether `version` reads the draft: none, empty or `draft`."
  @spec draft?(String.t() | nil) :: boolean()
  def draft?(nil), do: true
  def draft?(version), do: String.downcase(String.trim(version)) in ["", "draft"]

  @doc "`draft`, then `^X.Y.Z` and `X.Y.Z` for each release."
  @spec suggestions([String.t()]) :: [suggestion()]
  def suggestions(versions) do
    draft = %{value: "draft", description: "The stored definition, unreleased"}

    caret =
      Enum.map(
        versions,
        &%{value: "^" <> &1, description: "The highest compatible release from #{&1}"}
      )

    exact = Enum.map(versions, &%{value: &1, description: "Release #{&1} only"})

    [draft | caret ++ exact]
  end

  @doc """
  The lines under a Version field: the newest releases; or, for a
  definition with none, that the step reads the draft, with a link to the
  definition; or, while a definition with releases is read as a draft, a
  warning naming a release to pick. `id` starts every DOM id
  (`<id>-versions`, `<id>-versions-none`, `<id>-versions-open`,
  `<id>-version-draft`); `reads` is the step's verb ("reads", "serves").
  """
  attr :id, :string, required: true
  attr :definition, :map, default: nil, doc: "the entry, nil while none is found"
  attr :version, :string, default: nil
  attr :reads, :string, default: "reads"

  def hints(assigns) do
    versions = versions(assigns.definition)

    assigns =
      assign(assigns,
        versions: versions,
        shown: Enum.take(versions, @shown),
        more: max(length(versions) - @shown, 0),
        draft: draft?(assigns.version)
      )

    ~H"""
    <p
      :if={@versions != []}
      id={"#{@id}-versions"}
      class="mt-1 text-xs text-gray-500 dark:text-gray-300"
    >
      Releases: <span class="font-mono">{Enum.join(@shown, ", ")}</span>
      <span :if={@more > 0}>and {@more} older</span>
    </p>
    <p
      :if={@definition && @versions == []}
      id={"#{@id}-versions-none"}
      class="mt-1 text-xs text-gray-500 dark:text-gray-300"
    >
      {@definition.name} has no releases yet, so the step {@reads} the draft.
      <%= if @definition[:href] do %>
        <a
          id={"#{@id}-versions-open"}
          href={@definition.href}
          data-workbench-open={@definition[:open_key]}
          class="text-blue-600 hover:underline dark:text-blue-400"
        >Open {@definition.name}</a>
        to make one on its Releases tab.
      <% else %>
        Its Releases tab makes one.
      <% end %>
      A pipeline release takes the stored version as it is when the release is made.
    </p>
    <p
      :if={@versions != [] && @draft}
      id={"#{@id}-version-draft"}
      class="mt-1 text-xs text-amber-700 dark:text-amber-400"
    >
      The step {@reads} the draft: a pipeline release takes it as stored when the release is made, so later edits reach live traffic with the next release. Pick a release, such as ^{hd(
        @versions
      )}, to read that one.
    </p>
    """
  end
end
