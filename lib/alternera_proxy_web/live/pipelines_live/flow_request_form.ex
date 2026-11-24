defmodule AlterneraProxyWeb.PipelinesLive.FlowRequestForm do
  @moduledoc """
  The Request end's request (`FlowComponents.terminal_details`): method,
  URL, headers and body of the flow's Preview, typed over the recorded ones
  for the dry run (`FlowRequest`). It draws only what the viewer may see
  (`FlowRequest.fields/2`), never the recorded head; its changes go to
  `FlowEvents`, each running the dry run again.
  """

  use AlterneraProxyWeb, :html

  alias AlterneraProxyWeb.Components.EditorFind
  alias AlterneraProxyWeb.Components.InputField
  alias AlterneraProxyWeb.Components.MaskedValue
  alias AlterneraProxyWeb.PipelinesLive.FlowInputs
  alias AlterneraProxyWeb.PipelinesLive.FlowRequest

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :preview, :map, required: true, doc: "the flow's preview, with its `request_base`"
  attr :target, :any, required: true

  def section(assigns) do
    %{request_base: base, edit: %{request: request}} = assigns.preview
    fields = FlowRequest.fields(base, request)

    assigns =
      assign(assigns,
        form:
          to_form(%{"method" => fields.method, "url" => fields.url, "body" => fields.body},
            as: :request
          ),
        rows: fields.headers,
        masking: FlowRequest.masking(base, request),
        methods: FlowRequest.methods(base),
        body_note: base.body_note,
        url_note: FlowRequest.url_note(base, request),
        edited?: FlowInputs.edited?(assigns.preview),
        values_edited?: FlowInputs.values_edited?(assigns.preview)
      )

    ~H"""
    <section id={"#{@id}-request"} class="space-y-2">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 class="alternera-flow-details-heading">Request</h3>
        <button
          :if={@edited?}
          type="button"
          id={"#{@id}-request-reset"}
          phx-click="preview_inputs_reset"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Back to recorded
        </button>
      </div>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        For this preview only. The response stays the recorded one.
      </p>
      <p
        :if={@values_edited?}
        id={"#{@id}-request-reset-note"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        Back to recorded also clears what was changed under Into the pipeline.
      </p>
      <.form
        for={@form}
        id={"#{@id}-request-form"}
        phx-change="preview_request_change"
        phx-submit="flow_noop"
        phx-target={@target}
        class="space-y-2"
      >
        <div class="flex items-end gap-2">
          <.input
            field={@form[:method]}
            id={"#{@id}-request-method"}
            type="select"
            label="Method"
            options={@methods}
            control_size="xs"
            class="w-28 font-mono"
          />
          <div class="min-w-0 flex-1">
            <.input
              field={@form[:url]}
              id={"#{@id}-request-url"}
              type="text"
              label="URL"
              control_size="xs"
              class="w-full font-mono"
              autocomplete="off"
              spellcheck="false"
              phx-debounce="300"
            />
          </div>
        </div>
        <p
          :if={@url_note}
          id={"#{@id}-request-url-note"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          {@url_note}
        </p>
        <div id={"#{@id}-request-headers"}>
          <div class="flex flex-wrap items-center justify-between gap-2">
            <InputField.label>Headers</InputField.label>
            <button
              type="button"
              id={"#{@id}-request-header-add"}
              phx-click="preview_request_header_add"
              phx-target={@target}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            >
              <.icon name="hero-plus" class="w-3 h-3 mr-1" /> Add header
            </button>
          </div>
          <div class="mt-1 space-y-1">
            <div
              :for={{row, index} <- Enum.with_index(@rows)}
              id={"#{@id}-request-header-#{index}"}
              class="flex items-center gap-2"
            >
              <input
                type="text"
                id={"#{@id}-request-header-#{index}-name"}
                name={"request[headers][#{index}][name]"}
                value={row["name"]}
                placeholder="name"
                aria-label="Header name"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="300"
                class="alternera-input-xs w-40 min-w-0 font-mono"
              />
              <%!-- A header the tenant masks shows the token (MaskedValue):
                   the eye reveals it to a viewer who may see it, the pencil
                   types over it; the token posted keeps the recorded value. --%>
              <%= if row["masked"] == "masked" do %>
                <input type="hidden" name={"request[headers][#{index}][value]"} value={row["value"]} />
                <MaskedValue.masked_value
                  id={"#{@id}-request-header-#{index}-value"}
                  ref={row["ref"]}
                  masking={@masking}
                  target={@target}
                  class="flex-1"
                />
              <% else %>
                <input
                  type="text"
                  id={"#{@id}-request-header-#{index}-value"}
                  name={"request[headers][#{index}][value]"}
                  value={row["value"]}
                  placeholder="value"
                  aria-label={"Value of header #{row["name"]}"}
                  autocomplete="off"
                  spellcheck="false"
                  phx-debounce="300"
                  class="alternera-input-xs min-w-0 flex-1 font-mono"
                />
                <MaskedValue.open_control
                  :if={row["masked"] == "open"}
                  id={"#{@id}-request-header-#{index}-value"}
                  ref={row["ref"]}
                  masking={@masking}
                  target={@target}
                />
              <% end %>
              <button
                type="button"
                id={"#{@id}-request-header-#{index}-remove"}
                phx-click="preview_request_header_remove"
                phx-value-index={index}
                phx-target={@target}
                aria-label={"Remove header #{row["name"]}"}
                class="alternera-icon-btn shrink-0"
              >
                <.icon name="hero-x-mark" class="h-3.5 w-3.5" />
              </button>
            </div>
          </div>
        </div>
        <%!-- The find box sits on the label's line; its marks go on the
          mirror, which lines itself up with the textarea in this wrapper. --%>
        <div :if={is_nil(@body_note)} class="relative">
          <EditorFind.editor_find
            id={"#{@id}-request-body-find"}
            target_id={"#{@id}-request-body"}
            mode="textarea"
            placeholder="Find in body"
            input_class="w-36"
            class="absolute right-0 top-0"
          />
          <.input
            field={@form[:body]}
            id={"#{@id}-request-body"}
            type="textarea"
            label="Body"
            rows="6"
            control_size="xs"
            class="w-full font-mono"
            spellcheck="false"
            phx-debounce="300"
          />
          <EditorFind.find_mirror for={"#{@id}-request-body"} />
        </div>
        <div :if={@body_note} id={"#{@id}-request-body-note"}>
          <InputField.label>Body</InputField.label>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {@body_note} The recorded body runs.
          </p>
        </div>
      </.form>
    </section>
    """
  end
end
