defmodule ReactiveProxyWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  augmented with daisyUI, a Tailwind CSS plugin that provides UI components
  and themes. Here are useful references:

    * [daisyUI](https://daisyui.com/docs/intro/) - a good place to get
      started and see the available components.

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext
  alias Phoenix.HTML.Form

  alias Phoenix.LiveView.JS

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash kind={:info} phx-mounted={show("#flash")}>Welcome Back!</.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      role="alert"
      class="toast toast-top toast-end z-50"
      {@rest}
    >
      <div class={[
        "alert w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap",
        @kind == :info && "alert-info",
        @kind == :error && "alert-error"
      ]}>
        <.icon :if={@kind == :info} name="hero-information-circle" class="size-5 shrink-0" />
        <.icon :if={@kind == :error} name="hero-exclamation-circle" class="size-5 shrink-0" />
        <div>
          <p :if={@title} class="font-semibold">{@title}</p>
          <p>{msg}</p>
        </div>
        <div class="flex-1" />
        <button type="button" class="group self-start cursor-pointer" aria-label={gettext("close")}>
          <.icon name="hero-x-mark" class="size-5 opacity-40 group-hover:opacity-70" />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global, include: ~w(href navigate patch method download name value disabled)
  attr :class, :string
  attr :variant, :string, values: ~w(primary)
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    variants = %{"primary" => "btn-primary", nil => "btn-primary btn-soft"}

    assigns =
      assign_new(assigns, :class, fn ->
        ["btn", Map.fetch!(variants, assigns[:variant])]
      end)

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@class} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as hidden and radio,
  are best written directly in your templates.

  ## Examples

      <.input field={@form[:email]} type="email" />
      <.input name="my-input" errors={["oh no!"]} />
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :string, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :string, default: nil, doc: "the input error class to use over defaults"

  attr :rest, :global,
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="fieldset mb-2">
      <label>
        <input type="hidden" name={@name} value="false" disabled={@rest[:disabled]} />
        <span class="label">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={@class || "checkbox checkbox-sm"}
            {@rest}
          />{@label}
        </span>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label>
        <span :if={@label} class="label mb-1">{@label}</span>
        <select
          id={@id}
          name={@name}
          class={[@class || "w-full select", @errors != [] && (@error_class || "select-error")]}
          multiple={@multiple}
          {@rest}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Phoenix.HTML.Form.options_for_select(@options, @value)}
        </select>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label>
        <span :if={@label} class="label mb-1">{@label}</span>
        <textarea
          id={@id}
          name={@name}
          class={[
            @class || "w-full textarea",
            @errors != [] && (@error_class || "textarea-error")
          ]}
          {@rest}
        >{Form.normalize_value("textarea", @value)}</textarea>
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <div class="fieldset mb-2">
      <label>
        <span :if={@label} class="label mb-1">{@label}</span>
        <input
          type={@type}
          name={@name}
          id={@id}
          value={Form.normalize_value(@type, @value)}
          class={[
            @class || "w-full input",
            @errors != [] && (@error_class || "input-error")
          ]}
          {@rest}
        />
      </label>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # Helper used by inputs to generate form errors
  defp error(assigns) do
    ~H"""
    <p class="mt-1.5 flex gap-2 items-center text-sm text-error">
      <.icon name="hero-exclamation-circle" class="size-5" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class={[@actions != [] && "flex items-center justify-between gap-6", "pb-4"]}>
      <div>
        <h1 class="text-lg font-semibold leading-8">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="text-sm text-base-content/70">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  Renders a table with generic styling.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="id">{user.id}</:col>
        <:col :let={user} label="username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table class="table table-zebra">
      <thead>
        <tr>
          <th :for={col <- @col}>{col[:label]}</th>
          <th :if={@action != []}>
            <span class="sr-only">{gettext("Actions")}</span>
          </th>
        </tr>
      </thead>
      <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
        <tr :for={row <- @rows} id={@row_id && @row_id.(row)}>
          <td
            :for={col <- @col}
            phx-click={@row_click && @row_click.(row)}
            class={@row_click && "hover:cursor-pointer"}
          >
            {render_slot(col, @row_item.(row))}
          </td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">
              <%= for action <- @action do %>
                {render_slot(action, @row_item.(row))}
              <% end %>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <ul class="list">
      <li :for={item <- @item} class="list-row">
        <div class="list-col-grow">
          <div class="font-bold">{item.title}</div>
          <div>{render_slot(item)}</div>
        </div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :string, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(ReactiveProxyWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(ReactiveProxyWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end

  @doc """
  Formats HTTP protocol version for display.
  Ensures consistent protocol naming: HTTP/1.1, HTTP/2, etc.
  """
  def format_protocol(protocol) when is_binary(protocol) do
    case protocol do
      "H2" -> "HTTP/2"
      "h2" -> "HTTP/2"
      "1.1" -> "HTTP/1.1"
      "1.0" -> "HTTP/1.0"
      "HTTP/2" -> "HTTP/2"
      "HTTP/1.1" -> "HTTP/1.1"
      "HTTP/1.0" -> "HTTP/1.0"
      _ -> protocol
    end
  end

  def format_protocol(nil), do: "HTTP/1.1"
  def format_protocol(_), do: "HTTP/1.1"

  @doc """
  Renders a modal dialog with backdrop.

  ## Examples

      <.reactive_modal :if={@show_modal} id="add-user" title="Add User" on_cancel="hide_modal">
        <:body>
          <.form for={@form} phx-submit="save">
            <.input field={@form[:email]} type="email" label="Email" />
          </.form>
        </:body>
        <:actions>
          <button type="submit" class="btn btn-primary">Save</button>
          <button type="button" phx-click="hide_modal" class="btn">Cancel</button>
        </:actions>
      </.reactive_modal>
  """
  attr :id, :string, required: true, doc: "unique identifier for the modal"
  attr :title, :string, required: true, doc: "modal title text"
  attr :on_cancel, :string, default: nil, doc: "phx-click event name for cancel/backdrop click"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"
  attr :show, :boolean, default: true, doc: "whether to show the modal"

  attr :size, :string,
    default: "md",
    doc: "modal size: sm, md, lg, xl, 2xl, full"

  slot :body, required: true, doc: "modal body content"
  slot :actions, doc: "modal action buttons (footer)"

  def reactive_modal(assigns) do
    size_class =
      case assigns.size do
        "sm" -> "sm:max-w-sm"
        "md" -> "sm:max-w-lg"
        "lg" -> "sm:max-w-xl"
        "xl" -> "sm:max-w-2xl"
        "2xl" -> "sm:max-w-4xl"
        "full" -> "sm:max-w-[98%] max-w-[2000px]"
        _ -> "sm:max-w-lg"
      end

    assigns = assign(assigns, :size_class, size_class)

    ~H"""
    <div
      :if={@show}
      id={@id}
      class="relative z-50"
      aria-labelledby={"#{@id}-title"}
      role="dialog"
      aria-modal="true"
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={@on_cancel_target}
    >
      <%!-- Background backdrop --%>
      <div
        class="fixed inset-0 bg-gray-500 bg-opacity-75 transition-opacity"
        phx-click={@on_cancel}
        phx-target={@on_cancel_target}
      >
      </div>

      <div class="fixed inset-0 z-10 overflow-y-auto">
        <div class="flex min-h-full items-end justify-center p-4 text-center sm:items-center sm:p-0">
          <%!-- Modal panel --%>
          <div class={[
            "relative transform overflow-hidden rounded-lg bg-white dark:bg-gray-800 text-left shadow-xl transition-all sm:my-8 sm:w-full",
            @size_class
          ]}>
            <div class="bg-white dark:bg-gray-800 px-4 pb-4 pt-5 sm:p-6 sm:pb-4">
              <div class="sm:flex sm:items-start">
                <div class="mt-3 w-full text-center sm:mt-0 sm:text-left">
                  <h3
                    :if={@title != ""}
                    class="text-lg font-medium leading-6 text-gray-900 dark:text-gray-100"
                    id={"#{@id}-title"}
                  >
                    {@title}
                  </h3>
                  <div class={[@title != "" && "mt-4"]}>
                    {render_slot(@body)}
                  </div>
                </div>
              </div>
            </div>
            <div
              :if={@actions != []}
              class="bg-gray-50 dark:bg-gray-700 px-4 py-3 sm:flex sm:flex-row-reverse sm:px-6 gap-3"
            >
              {render_slot(@actions)}
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders an inline form with ESC key support for cancellation.

  This component wraps a form that appears inline (not in a modal) and adds
  keyboard support so users can press ESC to cancel editing.

  ## Examples

      <.reactive_inline_form
        id="edit-name-form"
        for={@form}
        phx-submit="save"
        phx-change="validate"
        on_cancel="cancel_edit"
        on_cancel_target={@myself}
      >
        <.input field={@form[:name]} type="text" label="Name" />
        <:actions>
          <button type="submit">Save</button>
        </:actions>
      </.reactive_inline_form>
  """
  attr :id, :string, required: true, doc: "unique identifier for the form"
  attr :for, :any, default: nil, doc: "the form data structure"
  attr :as, :atom, default: nil, doc: "the form name"
  attr :on_cancel, :string, required: true, doc: "phx-click event name for cancel/ESC key"
  attr :on_cancel_target, :any, default: nil, doc: "phx-target for cancel event (e.g., @myself)"
  attr :class, :string, default: nil, doc: "additional CSS classes for the form"
  attr :rest, :global, include: ~w(phx-submit phx-change phx-target autocomplete)

  slot :inner_block, required: true, doc: "form fields and content"
  slot :actions, doc: "form action buttons (Save/Cancel)"

  def reactive_inline_form(assigns) do
    ~H"""
    <.form
      id={@id}
      for={@for}
      as={@as}
      class={@class}
      phx-window-keydown={@on_cancel}
      phx-key="escape"
      phx-target={@on_cancel_target}
      {@rest}
    >
      {render_slot(@inner_block)}
      <div :if={@actions != []} class="flex justify-end space-x-3 mt-4">
        {render_slot(@actions)}
      </div>
    </.form>
    """
  end

  @doc """
  Renders tab navigation with active state handling.

  ## Examples

      <.reactive_tabs active={@active_tab} on_change="switch_tab">
        <:tab id="user" label="Personal Settings" />
        <:tab id="security" label="Security" />
        <:tab id="api" label="API & Integration" />
      </.reactive_tabs>

      <%!-- Tab content --%>
      <div :if={@active_tab == "user"}>
        ...
      </div>
  """
  attr :active, :string, required: true, doc: "the currently active tab id"
  attr :on_change, :string, required: true, doc: "phx-click event name for tab changes"
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"
  attr :id, :string, default: "tabs", doc: "unique id for the tabs container"

  slot :tab, required: true do
    attr :id, :string, required: true
    attr :label, :string, required: true
  end

  def reactive_tabs(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="OverflowTabs"
      class={["relative border-b border-gray-200 dark:border-gray-700 mb-6", @class]}
    >
      <nav data-tabs-nav class="-mb-px flex items-center gap-x-3 sm:gap-x-6">
        <%!-- All tabs (JS will hide overflow ones) --%>
        <button
          :for={tab <- @tab}
          data-tab-item
          phx-click={@on_change}
          phx-value-tab={tab.id}
          class={[
            "whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm",
            @active == tab.id &&
              "border-blue-500 text-blue-600 dark:text-blue-400",
            @active != tab.id &&
              "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
          ]}
        >
          {tab.label}
        </button>

        <%!-- More dropdown (hidden by default, JS shows when needed) --%>
        <div class="sm:relative hidden flex-shrink-0" data-more-button>
          <button
            type="button"
            phx-click={JS.toggle_class("hidden", to: "##{@id}-dropdown")}
            class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm inline-flex items-center gap-1 border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
          >
            <span data-more-label class="hidden sm:inline">More</span>
            <.icon name="hero-chevron-down" class="w-4 h-4" />
          </button>
          <div
            id={"#{@id}-dropdown"}
            data-more-menu
            phx-click-away={JS.add_class("hidden", to: "##{@id}-dropdown")}
            class="hidden absolute left-0 right-0 sm:left-auto sm:right-0 top-full mt-1 z-50 sm:min-w-[200px] bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg py-1"
          >
            <button
              :for={tab <- @tab}
              data-menu-tab-item
              phx-click={
                JS.add_class("hidden", to: "##{@id}-dropdown")
                |> JS.push(@on_change, value: %{tab: tab.id})
              }
              class={[
                "hidden w-full text-left px-4 py-2 text-sm hover:bg-gray-100 dark:hover:bg-gray-700",
                @active == tab.id &&
                  "text-blue-600 dark:text-blue-400 bg-blue-50 dark:bg-blue-900/20",
                @active != tab.id &&
                  "text-gray-700 dark:text-gray-300"
              ]}
            >
              {tab.label}
            </button>
          </div>
        </div>
      </nav>
    </div>
    """
  end

  @doc """
  Renders a simple data table with consistent styling and optional empty state.

  This component is designed for basic admin tables with static data.
  For complex tables with streams, expandable rows, or real-time updates,
  use specialized components like `http_exchange_table` or `mock_table`.

  ## Examples

      <.reactive_simple_table id="users-table" rows={@users} empty_message="No users found">
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Email">{user.email}</:col>
        <:col :let={user} label="Actions">
          <button phx-click="edit" phx-value-id={user.id}>Edit</button>
        </:col>
      </.reactive_simple_table>

  For datetime columns with timezone support:

      <.reactive_simple_table id="users-table" rows={@users} timezone={@timezone}>
        <:col :let={user} label="Name">{user.name}</:col>
        <:col :let={user} label="Created" type="datetime" field={:inserted_at} />
        <:col :let={user} label="Last Sign In" type="datetime" field={:last_signed_in_at} />
      </.reactive_simple_table>

  ## Sorting

  To enable sorting, provide `sort_field`, `sort_direction`, and `sort_event` attributes.
  Mark columns as sortable with `sortable={true}` and specify the field with `field={:field_name}`.

      <.reactive_simple_table
        id="users-table"
        rows={@users}
        sort_field={@sort_field}
        sort_direction={@sort_direction}
        sort_event="sort"
      >
        <:col :let={user} label="Name" field={:name} sortable={true}>{user.name}</:col>
        <:col :let={user} label="Email" field={:email} sortable={true}>{user.email}</:col>
        <:col :let={user} label="Actions">Actions here</:col>
      </.reactive_simple_table>
  """
  attr :id, :string, required: true, doc: "unique identifier for the table"
  attr :rows, :list, required: true, doc: "list of data rows to display"
  attr :empty_message, :string, default: "No items found", doc: "message when rows is empty"
  attr :class, :string, default: nil, doc: "additional CSS classes for the table container"
  attr :timezone, :string, default: "UTC", doc: "timezone for datetime columns"

  attr :sort_field, :atom,
    default: nil,
    doc: "currently sorted field (atom, e.g. :name or :inserted_at)"

  attr :sort_direction, :atom,
    default: :asc,
    values: [:asc, :desc],
    doc: "current sort direction"

  attr :sort_event, :string,
    default: nil,
    doc: "event name for sorting (receives phx-value-field and phx-value-direction)"

  attr :sort_target, :any, default: nil, doc: "phx-target for sort event (e.g., @myself)"

  attr :row_navigate, :any,
    default: nil,
    doc: "function that takes a row and returns a navigate URL, making the entire row clickable"

  attr :resizable, :boolean,
    default: true,
    doc: "whether columns can be resized by dragging"

  slot :col, required: true do
    attr :label, :string, required: true
    attr :class, :string, doc: "additional CSS classes for the column (th and td)"
    attr :type, :string, doc: "column type: nil (default) or 'datetime'"
    attr :field, :atom, doc: "field name for sorting and datetime columns"
    attr :sortable, :boolean, doc: "whether this column is sortable"
  end

  def reactive_simple_table(assigns) do
    ~H"""
    <div class={@class}>
      <div
        id={"resizable-table-#{@id}"}
        phx-hook={@resizable && "ResizableTable"}
        data-table-id={@id}
        class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden"
      >
        <div class="overflow-x-auto">
          <%!-- Flexbox-based table for responsive column hiding --%>
          <div class="w-full min-w-0">
            <%!-- Header row --%>
            <div class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500 relative">
              <div class="flex items-center w-full">
                <div
                  :for={col <- @col}
                  data-col-id={slugify_col_id(col.label)}
                  class={[
                    "px-4 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider relative",
                    col[:sortable] && @sort_event &&
                      "group cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600 select-none",
                    simple_table_col_class(col[:class])
                  ]}
                  phx-click={col[:sortable] && @sort_event && @sort_event}
                  phx-target={col[:sortable] && @sort_event && @sort_target}
                  phx-value-field={col[:sortable] && @sort_event && col[:field]}
                  phx-value-direction={
                    col[:sortable] && @sort_event &&
                      toggle_sort_direction(@sort_field, @sort_direction, col[:field])
                  }
                >
                  <span class="inline-flex items-center gap-1 whitespace-nowrap">
                    {col.label}
                    <%= if col[:type] == "datetime" do %>
                      <span class="text-[10px] text-gray-400 normal-case">
                        ({get_timezone_abbreviation(@timezone)})
                      </span>
                    <% end %>
                    <%= if col[:sortable] && @sort_event do %>
                      <.sort_indicator
                        field={col[:field]}
                        sort_field={@sort_field}
                        sort_direction={@sort_direction}
                      />
                    <% end %>
                  </span>
                  <%= if @resizable do %>
                    <div
                      data-resize-handle={slugify_col_id(col.label)}
                      class="resize-handle absolute right-0 top-3 bottom-3 w-0.5 cursor-col-resize bg-gray-300/25 hover:bg-blue-500/60 hover:w-1 transition-all z-10"
                    >
                    </div>
                  <% end %>
                </div>
              </div>
              <%= if @resizable do %>
                <button
                  type="button"
                  class="reset-column-widths absolute right-0 top-0 bottom-0 flex items-center justify-center px-3 text-gray-400/70 hover:text-blue-500 bg-gray-100 dark:bg-gray-700/90 border-none cursor-pointer transition-colors z-20"
                  title="Reset column widths"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    stroke-width="1.5"
                    stroke="currentColor"
                    class="w-3.5 h-3.5"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      d="M9 4.5v15m6-15v15m-10.875 0h15.75c.621 0 1.125-.504 1.125-1.125V5.625c0-.621-.504-1.125-1.125-1.125H4.125C3.504 4.5 3 5.004 3 5.625v12.75c0 .621.504 1.125 1.125 1.125Z"
                    />
                  </svg>
                </button>
              <% end %>
            </div>
            <%!-- Body rows - supports both lists and streams --%>
            <% is_stream = is_struct(@rows, Phoenix.LiveView.LiveStream) %>
            <div
              id={@id}
              phx-update={is_stream && "stream"}
              class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800"
            >
              <%!-- Empty state for streams uses CSS :only-child since we can't check stream emptiness --%>
              <%= if is_stream do %>
                <div
                  id={"#{@id}-empty"}
                  class="hidden only:block px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-400"
                >
                  {@empty_message}
                </div>
              <% end %>
              <%= if !is_stream && @rows == [] do %>
                <div class="px-6 py-12 text-center text-sm text-gray-500 dark:text-gray-400">
                  {@empty_message}
                </div>
              <% else %>
                <%= for row_entry <- @rows do %>
                  <% {dom_id, row} = if is_stream, do: row_entry, else: {nil, row_entry} %>
                  <%= if @row_navigate do %>
                    <.link
                      id={dom_id}
                      navigate={@row_navigate.(row)}
                      class="flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50 cursor-pointer"
                    >
                      <div
                        :for={col <- @col}
                        data-col-id={slugify_col_id(col.label)}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          simple_table_col_class(col[:class])
                        ]}
                      >
                        <%= if col[:type] == "datetime" && col[:field] do %>
                          {format_table_datetime(Map.get(row, col[:field]), @timezone)}
                        <% else %>
                          {render_slot(col, row)}
                        <% end %>
                      </div>
                    </.link>
                  <% else %>
                    <div
                      id={dom_id}
                      class="flex items-center w-full hover:bg-gray-50 dark:hover:bg-gray-700/50"
                    >
                      <div
                        :for={col <- @col}
                        data-col-id={slugify_col_id(col.label)}
                        class={[
                          "px-4 py-4 text-sm text-gray-900 dark:text-gray-100 overflow-hidden",
                          simple_table_col_class(col[:class])
                        ]}
                      >
                        <%= if col[:type] == "datetime" && col[:field] do %>
                          {format_table_datetime(Map.get(row, col[:field]), @timezone)}
                        <% else %>
                          {render_slot(col, row)}
                        <% end %>
                      </div>
                    </div>
                  <% end %>
                <% end %>
              <% end %>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # Helper to convert column class to flex-compatible classes
  # Handles width classes and adds flex-shrink-0 for fixed columns
  defp simple_table_col_class(nil), do: "flex-1 min-w-0"

  defp simple_table_col_class(class) when is_binary(class) do
    # Check if class has a width specification
    has_width = String.contains?(class, "w-")

    if has_width do
      # Fixed width column - add flex-shrink-0 if not present
      if String.contains?(class, "flex-shrink-0") do
        class
      else
        "#{class} flex-shrink-0"
      end
    else
      # No width - make it flexible
      "#{class} flex-1 min-w-0"
    end
  end

  # Convert column label to a valid CSS/HTML ID
  defp slugify_col_id(label) when is_binary(label) do
    label
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # Sort indicator component for table headers
  defp sort_indicator(assigns) do
    ~H"""
    <span class="inline-flex items-center">
      <%= if @field == @sort_field do %>
        <%= if @sort_direction == :asc do %>
          <.icon
            name="hero-chevron-up"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% else %>
          <.icon
            name="hero-chevron-down"
            class="size-4 text-blue-600 dark:text-blue-400 group-hover:text-blue-700 dark:group-hover:text-blue-300"
          />
        <% end %>
      <% else %>
        <.icon
          name="hero-chevron-up-down"
          class="size-4 text-gray-400 group-hover:text-gray-600 dark:group-hover:text-gray-300"
        />
      <% end %>
    </span>
    """
  end

  # Helper to toggle sort direction
  defp toggle_sort_direction(current_field, current_direction, clicked_field) do
    if current_field == clicked_field do
      if current_direction == :asc, do: "desc", else: "asc"
    else
      "asc"
    end
  end

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  defp format_table_datetime(nil, _timezone), do: "-"

  defp format_table_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local_time} ->
        Calendar.strftime(local_time, "%b %d, %Y %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(datetime, "%b %d, %Y %H:%M:%S")
    end
  end

  @doc """
  Renders a detail list (key-value pairs) commonly used in detail views and expanded rows.

  ## Examples

      <.reactive_detail_list>
        <:item label="Request ID">{@exchange.id}</:item>
        <:item label="Method" class="font-mono">{@exchange.method}</:item>
        <:item label="URL" class="break-all">{@exchange.url}</:item>
      </.reactive_detail_list>
  """
  attr :class, :string, default: nil, doc: "additional CSS classes for the container"

  slot :item, required: true do
    attr :label, :string, required: true
    attr :class, :string
  end

  def reactive_detail_list(assigns) do
    ~H"""
    <dl class={["grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-3", @class]}>
      <div :for={item <- @item} class="sm:col-span-1">
        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
          {item.label}
        </dt>
        <dd class={[
          "mt-1 text-sm text-gray-900 dark:text-gray-100",
          item[:class]
        ]}>
          {render_slot(item)}
        </dd>
      </div>
    </dl>
    """
  end

  @doc """
  Renders a status badge with consistent styling and color variants.

  ## Examples

      <.reactive_badge color="green">Active</.reactive_badge>
      <.reactive_badge color="red">Disabled</.reactive_badge>
      <.reactive_badge color="blue" variant="pill">Confirmed</.reactive_badge>
      <.reactive_badge color="purple" variant="small">Admin</.reactive_badge>
  """
  attr :color, :string,
    default: "gray",
    values: ["green", "red", "blue", "purple", "yellow", "gray"],
    doc: "badge color variant"

  attr :variant, :string,
    default: "default",
    values: ["default", "pill", "small"],
    doc: "badge style variant"

  attr :class, :string, default: nil, doc: "additional CSS classes"

  slot :inner_block, required: true

  def reactive_badge(assigns) do
    ~H"""
    <span class={[
      badge_base_classes(@variant),
      badge_color_classes(@color),
      @class
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp badge_base_classes("default"), do: "px-2 py-1 text-xs rounded"
  defp badge_base_classes("pill"), do: "inline-flex px-2 py-1 text-xs font-semibold rounded-full"

  defp badge_base_classes("small"),
    do: "inline-flex items-center px-2 py-0.5 rounded text-xs font-medium"

  defp badge_color_classes("green"),
    do: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"

  defp badge_color_classes("red"),
    do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200"

  defp badge_color_classes("blue"),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200"

  defp badge_color_classes("purple"),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-800 dark:text-purple-200"

  defp badge_color_classes("yellow"),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-200"

  defp badge_color_classes("gray"),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-200"

  @doc """
  Renders a form input field with label, optional error display, and consistent styling.

  ## Examples

      <.reactive_input
        label="Email Address"
        type="email"
        name="user[email]"
        value={@user_form["email"]}
        required
      />

      <.reactive_input
        label="Description"
        type="textarea"
        name="item[description]"
        value={@form["description"]}
        rows={4}
        help="Brief description of the item"
      />

      <.reactive_input
        label="Password"
        type="password"
        name="user[password]"
        value=""
        error={@errors[:password]}
        required
      />
  """
  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: nil
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :readonly, :boolean, default: false
  attr :error, :string, default: nil
  attr :help, :string, default: nil, doc: "help text displayed below the input"
  attr :rows, :integer, default: 3, doc: "number of rows for textarea"
  attr :minlength, :integer, default: nil
  attr :maxlength, :integer, default: nil
  attr :min, :any, default: nil, doc: "minimum value for number inputs"
  attr :max, :any, default: nil, doc: "maximum value for number inputs"
  attr :class, :string, default: nil, doc: "additional CSS classes for the input"
  attr :rest, :global

  def reactive_input(assigns) do
    assigns = assign_new(assigns, :id, fn -> assigns.name |> String.replace(~r/\W/, "_") end)

    ~H"""
    <div>
      <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
        {@label}
        <%= if @required do %>
          <span class="text-red-500">*</span>
        <% end %>
      </label>

      <%= if @type == "textarea" do %>
        <textarea
          id={@id}
          name={@name}
          rows={@rows}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          class={[
            "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500",
            "dark:bg-gray-700 dark:border-gray-600 dark:text-white",
            @error && "border-red-500 dark:border-red-500",
            !@error && "border-gray-300",
            @class
          ]}
          {@rest}
        ><%= @value %></textarea>
      <% else %>
        <input
          type={@type}
          id={@id}
          name={@name}
          value={@value}
          placeholder={@placeholder}
          required={@required}
          disabled={@disabled}
          readonly={@readonly}
          minlength={@minlength}
          maxlength={@maxlength}
          min={@min}
          max={@max}
          class={[
            "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500",
            "dark:bg-gray-700 dark:border-gray-600 dark:text-white",
            @error && "border-red-500 dark:border-red-500",
            !@error && "border-gray-300",
            @class
          ]}
          {@rest}
        />
      <% end %>

      <%= if @help do %>
        <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
          {@help}
        </p>
      <% end %>

      <%= if @error do %>
        <p class="text-sm text-red-600 dark:text-red-400 mt-1">
          {@error}
        </p>
      <% end %>
    </div>
    """
  end

  @doc """
  Renders pagination controls with page numbers, prev/next buttons, and result info.

  Supports two patterns:
  1. Single event with page value (use `page_event` attribute)
  2. Separate events (use `prev_event`, `next_event`, `goto_event`)

  ## Examples

      # Single event pattern (most common)
      <.reactive_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        page_event="page_change"
      />

      # Separate events pattern
      <.reactive_pagination
        current_page={@current_page}
        total_pages={@total_pages}
        total_count={@total_count}
        per_page={@per_page}
        prev_event="prev_page"
        next_event="next_page"
        goto_event="goto_page"
      />
  """
  attr :current_page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :total_count, :integer, required: true
  attr :per_page, :integer, required: true

  attr :page_event, :string,
    default: nil,
    doc:
      "Single Phoenix event for all pagination actions (with phx-value-page). Takes precedence over separate events."

  attr :prev_event, :string,
    default: "prev_page",
    doc: "Phoenix event name for previous page (ignored if page_event is set)"

  attr :next_event, :string,
    default: "next_page",
    doc: "Phoenix event name for next page (ignored if page_event is set)"

  attr :goto_event, :string,
    default: "goto_page",
    doc: "Phoenix event name for going to specific page (ignored if page_event is set)"

  attr :target, :any,
    default: nil,
    doc: "Target for phx-click events (e.g., @myself for LiveComponents)"

  def reactive_pagination(assigns) do
    # Calculate event names and attributes based on pattern
    assigns =
      if assigns.page_event do
        assign(assigns,
          prev_event: assigns.page_event,
          prev_page: assigns.current_page - 1,
          next_event: assigns.page_event,
          next_page: assigns.current_page + 1,
          goto_event: assigns.page_event,
          use_page_value: true
        )
      else
        assign(assigns, use_page_value: false)
      end

    ~H"""
    <div
      :if={@total_count > 0 && @total_pages > 1}
      class="px-4 py-3 flex items-center justify-between border-t border-gray-200 dark:border-gray-700 sm:px-6 bg-white dark:bg-gray-800 rounded-b-lg"
    >
      <%!-- Mobile: Simple Previous/Next --%>
      <div class="flex-1 flex justify-between sm:hidden">
        <button
          type="button"
          phx-click={@prev_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @prev_page, else: nil}
          disabled={@current_page == 1}
          class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          Previous
        </button>
        <button
          type="button"
          phx-click={@next_event}
          phx-target={@target}
          phx-value-page={if @use_page_value, do: @next_page, else: nil}
          disabled={@current_page == @total_pages}
          class="ml-3 relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
        >
          Next
        </button>
      </div>
      <%!-- Desktop: Full Pagination --%>
      <div class="hidden sm:flex-1 sm:flex sm:items-center sm:justify-between">
        <div>
          <p class="text-sm text-gray-700 dark:text-gray-300">
            Showing page <span class="font-medium">{@current_page}</span>
            of <span class="font-medium">{@total_pages}</span>
            <span class="ml-2">
              ({(@current_page - 1) * @per_page + 1} - {min(@current_page * @per_page, @total_count)} of {@total_count} results)
            </span>
          </p>
        </div>
        <div>
          <nav
            class="relative z-0 inline-flex rounded-md shadow-sm -space-x-px"
            aria-label="Pagination"
          >
            <button
              type="button"
              phx-click={@prev_event}
              phx-target={@target}
              phx-value-page={if @use_page_value, do: @prev_page, else: nil}
              disabled={@current_page == 1}
              class="relative inline-flex items-center px-2 py-2 rounded-l-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
            >
              <span class="sr-only">Previous</span>
              <.icon name="hero-chevron-left" class="h-5 w-5" />
            </button>

            <%= for page <- pagination_links(@current_page, @total_pages) do %>
              <%= if page == "..." do %>
                <span class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-700 dark:text-gray-300">
                  ...
                </span>
              <% else %>
                <button
                  type="button"
                  phx-click={@goto_event}
                  phx-target={@target}
                  phx-value-page={page}
                  class={[
                    "relative inline-flex items-center px-4 py-2 border text-sm font-medium",
                    if(page == @current_page,
                      do:
                        "z-10 bg-blue-50 dark:bg-blue-900 border-blue-500 text-blue-600 dark:text-blue-300",
                      else:
                        "bg-white dark:bg-gray-800 border-gray-300 dark:border-gray-600 text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700"
                    )
                  ]}
                >
                  {page}
                </button>
              <% end %>
            <% end %>

            <button
              type="button"
              phx-click={@next_event}
              phx-target={@target}
              phx-value-page={if @use_page_value, do: @next_page, else: nil}
              disabled={@current_page == @total_pages}
              class="relative inline-flex items-center px-2 py-2 rounded-r-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
            >
              <span class="sr-only">Next</span>
              <.icon name="hero-chevron-right" class="h-5 w-5" />
            </button>
          </nav>
        </div>
      </div>
    </div>
    """
  end

  # Helper function for pagination links
  defp pagination_links(_current_page, total_pages) when total_pages <= 7 do
    1..total_pages |> Enum.to_list()
  end

  defp pagination_links(current_page, total_pages) do
    # Show first page, last page, current page, and 2 pages on each side
    pages = [1]

    # Add ellipsis if needed before current page range
    pages =
      if current_page > 4 do
        pages ++ ["..."]
      else
        pages
      end

    # Add pages around current page
    start_page = max(2, current_page - 2)
    end_page = min(total_pages - 1, current_page + 2)
    pages = pages ++ (start_page..end_page |> Enum.to_list())

    # Add ellipsis if needed after current page range
    pages =
      if current_page < total_pages - 3 do
        pages ++ ["..."]
      else
        pages
      end

    # Always show last page
    pages ++ [total_pages]
  end
end
