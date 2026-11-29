defmodule AlterneraProxyWeb.PipelinesLive.ResponsesList do
  @moduledoc """
  The list of what the pipeline may answer the client with, its outer
  pipelines' and the proxy's answers included, at the pipeline's level in
  both layouts that draw the steps: the Parallel cards (`Editor.Sections`,
  above the sections) and the canvas (`FlowComponents`, a box in a column
  of its own right of Triggers and API). It is On error's errors list's
  sibling (`OnErrorRaises`) and reads like it, without buttons: nothing is
  added from it.

  Three groups (`Pipelines.Responses`), the pipeline's own first:

    * **This pipeline**: the statuses its steps answer with, the pivot's
      (the upstream's, or the pipelines' inside a Continue), the steps
      whose status is set when they run, and the statuses of the errors
      nothing answers;
    * **Outer pipelines**: each pipeline that can wrap this one, outermost
      first, with what its own steps answer and its errors' statuses;
      "may wrap" marks one that takes only some of this one's requests;
    * **The proxy**: what the proxy answers itself before the pipeline's
      steps run, from the settings that turn each answer on (`proxy/2`).

  The own group comes from the draft as it stands; the other two from
  the stored pipelines and settings, read when the editor reads the
  tenant's pipelines.
  """

  use Phoenix.Component

  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_badge: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [fold_row: 1]

  alias AlterneraProxy.Pipelines.Responses
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @type summary :: %{
          own: Responses.t(),
          around: [map()],
          proxy: [Responses.proxy_answer()]
        }

  @section_labels %{
    "before" => "Before",
    "implementation" => "Implementation",
    "after" => "After",
    "on_error" => "On error"
  }

  @doc """
  What the list shows: `pipeline`'s own answers (section keys holding node
  lists, as `Pipelines.Responses.of/1` takes them), and the outer
  pipelines' and the proxy's as read (`Responses.around/2`, `proxy/2`).
  `raises` is `Raises.of(pipeline)` when the caller has it already;
  `tenant_id` is the tenant a draft's steps read from (`Responses.of/3`).
  """
  @spec summary(map(), [map()], [Responses.proxy_answer()], map() | nil, String.t() | nil) ::
          summary()
  def summary(pipeline, around, proxy, raises \\ nil, tenant_id \\ nil) when is_map(pipeline) do
    %{
      own: Responses.of(pipeline, raises, tenant_id),
      around: around || [],
      proxy: proxy || []
    }
  end

  @doc """
  The list. `source_attrs` turns one of this pipeline's steps (`%{id,
  path, plugin, section}`) into the attributes of the button that brings
  it into view, or nil to show it as text; an outer pipeline's steps are
  text.
  """
  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil, doc: "fn source -> attribute list | nil"
  attr :open, :boolean, default: false, doc: "whether the list starts open"
  attr :class, :any, default: nil

  def responses_list(assigns) do
    ~H"""
    <div
      id={@id}
      class={["text-left", @class]}
      data-statuses={Enum.join(statuses(@summary), " ")}
    >
      <.fold_row
        id={@id <> "-fold"}
        open={@open}
        label="Possible responses"
        detail={detail(@summary)}
      >
        <.groups id={@id} summary={@summary} source_attrs={@source_attrs} />
      </.fold_row>
    </div>
    """
  end

  @doc """
  The list's groups without the fold, for a box that carries its own
  heading (the canvas's Possible responses box beside the Pipeline card).
  The element with `id` holds `data-statuses`, as `responses_list/1`'s does.
  """
  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil, doc: "fn source -> attribute list | nil"
  attr :class, :any, default: nil

  def responses_groups(assigns) do
    ~H"""
    <div
      id={@id}
      class={["text-left", @class]}
      data-statuses={Enum.join(statuses(@summary), " ")}
    >
      <.groups id={@id} summary={@summary} source_attrs={@source_attrs} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :source_attrs, :any, default: nil

  defp groups(assigns) do
    ~H"""
    <div class="space-y-2 text-xs text-gray-700 dark:text-gray-200">
      <div id={@id <> "-own"}>
        <p
          :if={@summary.proxy != [] or @summary.around != []}
          class="font-medium text-gray-500 dark:text-gray-400"
        >
          This pipeline
        </p>
        <.rows
          id={@id <> "-own"}
          responses={@summary.own}
          source_attrs={@source_attrs}
          pivot?={true}
        />
      </div>
      <div
        :for={{wrapper, index} <- Enum.with_index(@summary.around)}
        id={"#{@id}-outer-#{index}"}
        data-pipeline-id={wrapper.id}
      >
        <p class="flex items-center gap-x-1.5 font-medium text-gray-500 dark:text-gray-400">
          <span>Outer pipeline {wrapper.name}</span>
          <.alternera_badge
            :if={wrapper.class == :may_match}
            id={"#{@id}-outer-#{index}-may"}
            color="gray"
            variant="small"
            title="It takes only some of this pipeline's requests: a header, query or pattern condition decides"
          >
            may wrap
          </.alternera_badge>
        </p>
        <.rows
          id={"#{@id}-outer-#{index}"}
          responses={wrapper.responses}
          source_attrs={nil}
          pivot?={false}
        />
      </div>

      <div :if={@summary.proxy != []} id={@id <> "-proxy"}>
        <p class="font-medium text-gray-500 dark:text-gray-400">
          The proxy, before any step
        </p>
        <ul class="space-y-0.5">
          <li
            :for={{answer, index} <- Enum.with_index(@summary.proxy)}
            id={"#{@id}-proxy-#{index}"}
            class="flex items-baseline gap-x-1.5"
          >
            <code class="font-mono font-medium shrink-0">{answer.status}</code>
            <span>when {answer.reason}</span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :responses, :map, required: true
  attr :source_attrs, :any, default: nil
  attr :pivot?, :boolean, default: true

  defp rows(assigns) do
    ~H"""
    <ul class="space-y-0.5">
      <li
        :for={answer <- @responses.answers}
        id={"#{@id}-status-#{answer.status}"}
        class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5"
      >
        <code class="font-mono font-medium">{answer.status}</code>
        <span class="text-gray-500 dark:text-gray-400">from</span>
        <.source
          :for={source <- answer.from}
          id={"#{@id}-status-#{answer.status}-from-#{EditorTree.dom(source.path)}"}
          source={source}
          attrs={@source_attrs && @source_attrs.(source)}
        />
      </li>
      <li
        :if={@pivot? and @responses.pivot == :upstream}
        id={@id <> "-pivot"}
        class="flex items-baseline gap-x-1.5"
      >
        <code class="font-mono font-medium">any</code>
        <span>the upstream's own status</span>
      </li>
      <li
        :if={@pivot? and @responses.pivot == :continue}
        id={@id <> "-pivot"}
        class="flex items-baseline gap-x-1.5"
      >
        <code class="font-mono font-medium">any</code>
        <span>what the pipelines inside its Continue answer</span>
      </li>
      <li
        :if={@responses.run_time != []}
        id={@id <> "-run-time"}
        class="flex flex-wrap items-baseline gap-x-1.5 gap-y-0.5"
      >
        <span>Status set when it runs:</span>
        <.source
          :for={source <- @responses.run_time}
          id={"#{@id}-run-time-#{EditorTree.dom(source.path)}"}
          source={source}
          attrs={@source_attrs && @source_attrs.(source)}
        />
      </li>
      <li
        :if={@responses.errors != []}
        id={@id <> "-errors"}
        class="pt-0.5"
      >
        <span class="text-gray-500 dark:text-gray-400">
          {errors_label(@responses)}
        </span>
        <ul class="ml-3 space-y-0.5">
          <li
            :for={{error, index} <- Enum.with_index(@responses.errors)}
            id={"#{@id}-errors-#{index}"}
            class="flex flex-wrap items-baseline gap-x-1.5"
          >
            <code class="font-mono font-medium">{error.status}</code>
            <span class="font-mono text-gray-500 dark:text-gray-400">
              {Enum.join(error.types, ", ")}
            </span>
          </li>
        </ul>
      </li>
    </ul>
    """
  end

  attr :id, :string, required: true
  attr :source, :map, required: true
  attr :attrs, :list, default: nil

  defp source(%{attrs: nil} = assigns) do
    ~H"""
    <span id={@id}>
      <code class="font-mono">{label(@source)}</code>
      <span class="text-gray-500 dark:text-gray-400">in {section_label(@source)}</span>
    </span>
    """
  end

  defp source(assigns) do
    ~H"""
    <span id={@id}>
      <button
        type="button"
        class="font-mono text-blue-600 hover:underline dark:text-blue-400"
        title={"Go to #{label(@source)}"}
        data-palette-label={"Go to #{label(@source)}"}
        {@attrs}
      >
        {label(@source)}
      </button>
      <span class="text-gray-500 dark:text-gray-400">in {section_label(@source)}</span>
    </span>
    """
  end

  defp errors_label(%{on_error_answers?: true}), do: "An error On error does not answer:"
  defp errors_label(_responses), do: "An error nothing answers:"

  defp label(%{id: id}) when is_binary(id) and id != "", do: id
  defp label(%{path: path}), do: path

  defp section_label(%{section: section}), do: Map.get(@section_labels, section, section)

  # Every three-digit status the list names, once, in order.
  defp statuses(summary) do
    own = summary.own
    around = Enum.map(summary.around, & &1.responses)

    [own | around]
    |> Enum.flat_map(fn responses ->
      Enum.map(responses.answers, & &1.status) ++ Enum.map(responses.errors, & &1.status)
    end)
    |> Kernel.++(Enum.map(summary.proxy, & &1.status))
    |> Enum.flat_map(&Regex.scan(~r/\b[1-5]\d\d\b/, &1))
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "The count line beside the list's name: \"7 statuses and the upstream's\"."
  @spec detail(summary()) :: String.t()
  def detail(summary) do
    count =
      case statuses(summary) do
        [_one] -> "1 status"
        list -> "#{length(list)} statuses"
      end

    if summary.own.pivot, do: count <> " and the #{pivot_word(summary.own.pivot)}", else: count
  end

  defp pivot_word(:upstream), do: "upstream's"
  defp pivot_word(:continue), do: "inner pipelines'"
end
