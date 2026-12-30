defmodule AlterneraWeb.PipelinesLive.Editor.PreviewColumn do
  @moduledoc """
  The pipeline editor's Preview column (`PipelinesLive.Editor`), right of
  the form on wide screens: the preview selector, a note when the
  exchange the editor was opened from cannot be read, and the preview
  (`PreviewPanel.panel/1`) or its empty state without an exchange.

  A function component: the preview's events go to the editor, whose
  `myself` it takes as `myself`. What the inputs list shows
  (`PreviewFields.preview_input_rows/1`) the editor works out from its
  assigns and passes in as `input_rows`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]

  alias Alternera.Pipelines.Private
  alias AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.PipelinesLive.Editor.Draft
  alias AlterneraWeb.PipelinesLive.Editor.Layout
  alias AlterneraWeb.PipelinesLive.Editor.PreviewFields
  alias AlterneraWeb.PipelinesLive.PreviewPanel

  @doc """
  The Preview column, its strip while collapsed and its content.
  """
  attr :pipeline, :map, required: true, doc: "the pipeline as the editor holds it"
  attr :sections, :map, required: true
  attr :previous, :map, required: true, doc: "the sections as last saved (`previous_sections/1`)"
  attr :preview_exchange_id, :string, required: true

  attr :preview_exchange, :any,
    required: true,
    doc: "the previewed exchange as read, `{:ok, exchange}`"

  attr :preview, :any, required: true
  attr :preview_options, :list, required: true
  attr :preview_kind, :atom, required: true
  attr :preview_copy_at, :any, required: true
  attr :preview_running, :boolean, required: true
  attr :preview_failed, :boolean, required: true
  attr :preview_large, :boolean, required: true
  attr :preview_sampling, :any, required: true
  attr :preview_full, :boolean, required: true

  attr :opened_exchange, :any,
    required: true,
    doc:
      "the exchange the editor was opened from, as checked (`:unavailable` when it cannot be read)"

  attr :input_rows, :map,
    required: true,
    doc: "the inputs as the preview lists them (`PreviewFields.preview_input_rows/1`)"

  attr :recorded_at, :any, required: true

  attr :called_drafts, :list,
    required: true,
    doc: "the open drafts of the pipelines this one calls"

  attr :wrapper_drafts, :list, required: true, doc: "the open drafts of the pipelines around it"
  attr :request_drafts, :list, required: true, doc: "the request's other drafts"
  attr :granted_clients, :list, required: true
  attr :current_user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  attr :can_save_test, :boolean,
    default: false,
    doc: "offer Save as pipeline test on the exchange (`PreviewPanel.panel/1`'s)"

  def preview_column(assigns) do
    ~H"""
    <aside
      id={@dom_prefix <> "pipeline-editor-preview-column"}
      data-palette-section="Preview"
      data-editor-column="preview"
      class="min-w-0 xl:max-h-[var(--alternera-editor-column,calc(100dvh-15rem))] xl:overflow-y-auto"
    >
      <Layout.column_strip
        column="preview"
        label="Preview"
        icon="hero-chevron-double-left"
        dom_prefix={@dom_prefix}
      />
      <div
        id={@dom_prefix <> "pipeline-editor-preview-content"}
        data-editor-content="preview"
        class="min-w-0"
      >
        <div class={[Layout.column_header_class(), "mb-4"]} data-editor-header>
          <PreviewPanel.selector
            :if={@pipeline.id && @preview_exchange_id}
            options={@preview_options}
            selected={@preview_kind}
            copy_at={@preview_copy_at}
            current_user={@current_user}
            target={@myself}
            dom_prefix={@dom_prefix}
          />
          <Layout.column_collapse
            column="preview"
            class="ml-auto"
            label="Preview"
            icon="hero-chevron-double-right"
            dom_prefix={@dom_prefix}
          />
        </div>
        <p
          :if={@opened_exchange == :unavailable}
          id={@dom_prefix <> "pipeline-preview-opened-unavailable"}
          class="mb-3 text-xs text-gray-600 dark:text-gray-300"
        >
          <.icon name="hero-information-circle" class="w-4 h-4 align-text-bottom" />
          The exchange you opened the editor from is not available: it is not recorded for this tenant, or you cannot read it.
        </p>
        <AlterneraDetailsView.details_empty
          :if={is_nil(@preview_exchange_id)}
          id={@dom_prefix <> "pipeline-preview-empty"}
          icon="hero-eye-slash"
          message={
            cond do
              is_nil(@pipeline.id) ->
                "Link an exchange in Details to preview the pipeline against it."

              # A private pipeline matches no request (`Pipelines.Private`).
              Private.private?(@pipeline) ->
                "No exchange to preview against. A private pipeline matches no request: link an exchange in Details, such as one a caller ran on."

              true ->
                "No exchange to preview against. Link an exchange in Details, or send a request this pipeline matches; a match from the last day is used automatically."
            end
          }
          class="rounded-md border border-dashed border-gray-300 dark:border-gray-600 px-4"
        />
        <PreviewPanel.panel
          :if={@preview_exchange_id}
          exchange_id={@preview_exchange_id}
          preview={@preview}
          copy_at={@preview_copy_at}
          current_user={@current_user}
          descriptions={PreviewFields.preview_descriptions(assigns)}
          streaming={Draft.step_streaming(@sections, @previous)}
          client_names={Map.new(@granted_clients, &{&1.id, &1.display_name})}
          target={@myself}
          recorded_at={@recorded_at}
          recorded_by={PreviewPanel.recorded_by(@preview_exchange)}
          updating={@preview_running}
          failed={@preview_failed}
          sampling={if @preview_large, do: @preview_sampling}
          full_body={@preview_full}
          inputs={@input_rows}
          called_drafts={@called_drafts}
          wrapper_drafts={@wrapper_drafts}
          request_drafts={@request_drafts}
          dom_prefix={@dom_prefix}
          can_save_test={@can_save_test}
        />
      </div>
    </aside>
    """
  end
end
