defmodule AlterneraProxyWeb.TestsLive.Editor.TextMode do
  @moduledoc """
  The test editor's layouts: **Parallel**, the form's columns side by side
  (what the editor has always drawn), **Text**, the test as YAML
  (`Testing.TestText`) in a CodeMirror editor in the columns' place, and
  **Horizontal** and **Vertical**, the test on a canvas (`Editor.FlowMode`,
  which draws them). The
  counterpart of the pipeline flow's Text layout
  (`PipelinesLive.Editor.TextMode`), on the same pieces: the
  `YamlTextEditor` component (the `YamlText` hook, `test_yaml` in the
  `lua_editor.js` bundle, events `test_text_*`) and `TextSuggestions`.

  The text is a view of the editor's working copy, like the form is:

    * it shows the editor's document (`EditorSync.wanted_doc/1`) with the
      values the tenant masks masked (`EditorSync.display_doc/2`) for
      everyone, so Text reveals nothing Parallel keeps behind its eye; a
      value that still reads as it was shown keeps the stored one
      (`TestText.merge/3`);
    * a change the browser sends (`test_text_change`, debounced by the
      hook) that reads becomes the working copy, and the editor's own event
      path sends it to the editing session as any field's change. Text that
      does not read changes nothing: its errors go back to the browser,
      each on its line;
    * the save's check (`TestText.check/3`) runs on text that reads, and
      its errors go back the same way. They do not stop the change, as a
      field's do not: Save refuses what it refuses;
    * a change from anywhere else (another member of the draft, a switch in
      the heading) replaces the text (`"test_text:set"`).

  The layout is the editor's (`:layout`), from its host (the address's
  `?test_layout=`, else the user's `default_editor_layout`); the
  `LayoutAddress` hook on the switch writes a pick
  into the address, so a reload, a shared link and the next test opened
  keep it, and asks for the address's layout as it mounts when the host
  could not pass it (a Workbench tab opened before the Workbench knew the
  page's address).
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.YamlTextEditor, only: [yaml_text_editor: 1]

  alias AlterneraProxy.Features
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestText
  alias AlterneraProxyWeb.TestsLive.EditorSync
  alias Ash.Resource.Info

  @events ~w(test_text_change test_text_open test_text_suggest)

  @flow_layouts [
    {:horizontal, "Horizontal", "hero-arrow-long-right", "The test on a canvas, left to right"},
    {:vertical, "Vertical", "hero-arrow-long-down", "The test on a canvas, top to bottom"}
  ]
  @form_layouts [
    {:parallel, "Parallel", "hero-view-columns", "The test's fields, side by side"},
    {:text, "Text", "hero-code-bracket", "The test as YAML"}
  ]

  # The test's fields' kinds, for completion; the descriptions are the
  # `Test` resource's own.
  @booleans ~w(enabled answer_over_pipeline schedule_enabled use_host_auth)
  @integers ~w(priority status_code response_delay_ms concurrency_limit queue_size
               queue_timeout_ms over_limit_status timeout_ms)
  @maps ~w(labels request_headers query_params assertions similarity_config url_pattern_config
           ignored_diff_patterns)
  @lists ~w(conditions response_headers)

  @header [
    %{key: "name", type: "string", description: "The header's name."},
    %{key: "value", type: "string", description: "The header's value."},
    %{
      key: "enabled",
      type: "boolean",
      description: "false keeps the header in the test without sending it."
    }
  ]

  @assertions [
    %{
      key: "combinator",
      type: "enum",
      values: ~w(and or),
      description: "Whether all of the assertions and groups must hold (and), or one (or)."
    },
    %{key: "assertions", description: "The checks on the response the client got."},
    %{key: "groups", description: "Nested groups, each with its own combinator and assertions."},
    %{key: "request", description: "The checks on the request the client sent."}
  ]

  @doc "The text mode's events."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The layout an address's `test_layout` names: `:text`, else `:parallel`."
  @spec layout(term()) :: :parallel | :text
  def layout(layout) when layout in [:text, "text"], do: :text
  def layout(layout) when layout in [:horizontal, "horizontal"], do: :horizontal
  def layout(layout) when layout in [:vertical, "vertical"], do: :vertical
  def layout(_other), do: :parallel

  @doc "The DOM id of the text editor (its hook's element)."
  @spec dom_id(map()) :: String.t()
  def dom_id(assigns), do: assigns.dom_prefix <> "test-text"

  @doc "The working copy's document (`doc`) as the text shows it."
  @spec text(map(), map()) :: String.t()
  def text(doc, masking), do: doc |> display(masking) |> TestText.render()

  @doc """
  The text read back into `doc` (the working copy's document), or the
  reasons it cannot be, each on its line.
  """
  @spec read(String.t(), map(), map()) :: {:ok, map()} | {:error, [TestText.diagnostic()]}
  def read(text, doc, masking) do
    with {:ok, fields} <- TestText.parse(text) do
      {:ok, TestText.merge(fields, doc, display(doc, masking))}
    end
  end

  @doc "The document as the layouts that show it whole do: masked, for everyone."
  @spec display(map(), map()) :: map()
  def display(doc, masking), do: EditorSync.display_doc(doc, masking.tenant_id)

  @doc "The save check's errors on `doc` on the lines of `text` they are about."
  @spec diagnostics(String.t(), map(), map()) :: [TestText.diagnostic()]
  def diagnostics(text, doc, assigns),
    do: TestText.diagnostics(text, TestText.check(doc, assigns.tenant_id, assigns.current_user))

  @doc """
  What the text editor's completion and hover offer
  (`assets/js/lua_editor/test_completions.js`): the test's fields with the
  resource's descriptions and, for a closed set, their values; a response
  header row's keys; the assertions' keys; the condition types
  (`Catalogue.vocabulary/0`, the ones a pipeline's match takes too).
  """
  @spec schema() :: map()
  def schema do
    %{
      fields: Enum.map(TestText.text_fields(), &field/1),
      header: @header,
      assertions: @assertions,
      conditions:
        Catalogue.vocabulary().conditions.match
        |> Enum.uniq_by(& &1.type)
        |> Enum.map(&Map.take(&1, [:type, :operators, :keys]))
    }
  end

  defp field(key) do
    %{key: key, description: Info.attribute(Test, String.to_existing_atom(key)).description}
    |> Map.merge(kind(key))
  end

  defp kind("type"), do: %{type: "enum", values: types()}

  defp kind("target_method"),
    do: %{type: "enum", values: ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)}

  defp kind(key) when key in @booleans, do: %{type: "boolean"}
  defp kind(key) when key in @integers, do: %{type: "number"}
  defp kind(key) when key in @maps, do: %{type: "map"}
  defp kind(key) when key in @lists, do: %{type: "list"}
  defp kind(_key), do: %{type: "string"}

  defp types, do: if(Features.probes_enabled?(), do: ~w(mock spy probe), else: ~w(mock spy))

  @doc """
  The layout switch: Horizontal and Vertical (`Editor.FlowMode`, the test
  on a canvas, where `flow`), Parallel (the form's columns) and Text. A
  segmented control the `LayoutAddress` hook watches, writing the layout
  picked into the address's `?test_layout=`.
  """
  attr :layout, :atom, required: true
  attr :for, :any, default: nil, doc: "the test's id, for the `LayoutAddress` hook"
  attr :flow, :boolean, default: false, doc: "whether the test can be drawn on the canvas"
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def layout_switch(assigns) do
    assigns =
      assign(assigns,
        layouts: if(assigns.flow, do: @flow_layouts, else: []) ++ @form_layouts,
        drawn: if(assigns.flow or assigns.layout == :text, do: assigns.layout, else: :parallel)
      )

    ~H"""
    <div
      id={@dom_prefix <> "test-layout"}
      phx-hook="LayoutAddress"
      phx-target={@myself}
      data-param="test_layout"
      data-for={@for}
      data-event="test_layout"
      class="alternera-segmented"
      role="radiogroup"
      aria-label="Layout"
    >
      <button
        :for={{layout, label, icon, title} <- @layouts}
        type="button"
        id={@dom_prefix <> "test-layout-#{layout}"}
        role="radio"
        aria-checked={to_string(@drawn == layout)}
        data-layout={layout}
        phx-click="test_layout"
        phx-value-layout={layout}
        phx-target={@myself}
        class="alternera-segment px-3"
        title={title}
      >
        <.icon name={icon} class="w-4 h-4 mr-1" /> {label}
      </button>
    </div>
    """
  end

  @doc """
  The text column, in the form's columns' place: the text editor and what
  it is. Save posts the editor's form, which in this layout holds no field
  (`test[_layout]`): the working copy is the test.
  """
  attr :text, :string, required: true
  attr :read_only, :boolean, required: true
  attr :ai, :boolean, default: false
  attr :unreadable, :boolean, default: false, doc: "the last change's text did not read"
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def text_column(assigns) do
    ~H"""
    <div id={@dom_prefix <> "test-editor-column-text"} class="min-w-0 space-y-2">
      <.yaml_text_editor
        id={@dom_prefix <> "test-text"}
        events="test_text"
        language="test_yaml"
        text={@text}
        label="Test as YAML"
        read_only={@read_only}
        ai={@ai}
        unreadable={@unreadable}
        target={@myself}
      >
        <:note>
          The test as YAML. Changes go into the draft as you type; comments are not kept.
          Values the tenant masks read masked here, as they do in Parallel until you reveal them.
        </:note>
      </.yaml_text_editor>
    </div>
    """
  end
end
