defmodule ReactiveProxyWeb.Components.ExchangeChanges do
  @moduledoc """
  What the pipelines changed on a recorded exchange, for the Pipeline
  Executions modal: the request and the response before and after, drawn
  with the pipeline editor's preview components (`BeforeAfterComponents`).

  It is the net effect of every pipeline that ran on the exchange, read from
  what was recorded, never re-run:

    * **request head** — the head as the client sent it
      (`http_exchanges.original_request`, kept only when a pipeline changed
      it) against the head as forwarded (`method`, `url`,
      `request_headers`). Without an original head, the executions'
      `original_url` / `transformed_url` still give the URL;
    * **response headers** — the headers as the upstream sent them
      (`http_exchanges.original_response`, kept only when a response step
      changed them) against the headers as returned (`response_headers`).
      An exchange recorded before that column has only the returned head;
      its rows then come from the header transformations the steps'
      response phase applied (`summary.steps[].response`), with the value
      as returned;
    * **bodies** — the body as sent (the exchange's own body columns)
      against the body after the pipelines (`rewritten_bodies`,
      `Proxy.RewrittenBodies`). A body the pipelines rewrote but whose
      before or after was not kept (recorded in part, stored compressed, a
      storage failure, an exchange recorded before bodies were kept) is
      reported as such.

  Every value is masked by the tenant's lists before it is diffed, for
  every viewer: the monitor and the search page keep a row only in its
  masked form, and a viewer `ReactiveProxy.MaskingAccess.unmasked?/2`
  allows reveals one value at a time with a peek
  (`ReactiveProxyWeb.Live.Shared.MaskingReveal`), which this panel does not
  offer. The answer is cached with the row, so an unmasked one would
  outlive the viewer's permission. A value masked on both sides shows as
  unchanged even when a pipeline changed it.
  """
  use Phoenix.Component

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.OriginalRequest
  alias ReactiveProxy.Proxy.OriginalResponse
  alias ReactiveProxy.Proxy.RewrittenBodies
  alias ReactiveProxyWeb.Components.BeforeAfterComponents

  @type body_change ::
          nil
          | :unchanged
          | {:diff, %{before: binary(), after: binary(), content_type: String.t() | nil}}
          | {:after_only, binary(), String.t() | nil, String.t()}
          | {:not_shown, String.t()}
          | {:failed, String.t() | nil}
          | {:skipped, [String.t()]}

  @type t :: %{
          required(:state) => :ok | :gone | :error,
          required(:pipeline_count) => non_neg_integer(),
          optional(:request) => map(),
          optional(:response) => map(),
          optional(:provisional?) => boolean()
        }

  @doc """
  Reads exchange `exchange_id` as `user` in `tenant_id` and answers its
  changes (`build/3`), masked by the tenant's lists, or `%{state: :gone}` / `%{state: :error}` when it is
  no longer stored or cannot be read.
  """
  @spec load(String.t() | nil, [map()], term(), String.t()) :: t()
  def load(nil, executions, _user, _tenant_id),
    do: %{state: :gone, pipeline_count: length(executions)}

  def load(exchange_id, executions, user, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: user, tenant: tenant_id) do
      {:ok, exchange} ->
        build(exchange, executions, tenant_id)

      {:error, error} ->
        if not_found?(error) do
          Logger.info("Pipeline changes: exchange #{exchange_id} is no longer stored")
          %{state: :gone, pipeline_count: length(executions)}
        else
          Logger.error(
            "Pipeline changes: failed to read exchange #{exchange_id}: #{inspect(error)}"
          )

          %{state: :error, pipeline_count: length(executions)}
        end
    end
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  @doc """
  The changes on `exchange` from its pipeline `executions`, masked under
  `scope` (a `t:ReactiveProxy.DataMasker.scope/0`). The monitor, the search
  page and the Executions tab always pass the tenant id, never `:unmasked`
  (see the moduledoc).

  `executions` may be empty: the request head, the response headers and the
  bodies come from the exchange itself (`original_request`,
  `original_response`, `rewritten_bodies`); the executions add the steps'
  outcomes, the URL of an exchange without `original_request` and the
  response-header rows of one without `original_response`.
  """
  @spec build(map(), [map()], :unmasked | String.t() | nil) :: t()
  def build(exchange, executions, scope) do
    executions = Enum.sort_by(executions, &pipeline_order/1)

    %{
      state: :ok,
      pipeline_count: length(executions),
      request: request_changes(exchange, executions, scope),
      response: response_changes(exchange, executions, scope)
    }
  end

  # -- the request ------------------------------------------------------------

  defp request_changes(exchange, executions, scope) do
    forwarded = %{
      method: upcase(Map.get(exchange, :method)),
      url: Map.get(exchange, :url),
      headers: Map.get(exchange, :request_headers) || %{}
    }

    head =
      case OriginalRequest.of_exchange(exchange) do
        %{} = original ->
          {:diff, mask_head(%{original | method: upcase(original.method)}, scope),
           mask_head(forwarded, scope)}

        nil ->
          case url_change(executions) do
            {before, after_url} ->
              {:url_only, DataMasker.mask_url_query(before, scope),
               DataMasker.mask_url_query(after_url, scope)}

            nil ->
              :unchanged
          end
      end

    %{
      head: head,
      head_step_applied?: request_head_step_applied?(executions),
      body: body_change(exchange, :request, executions, scope)
    }
  end

  defp upcase(nil), do: nil
  defp upcase(method), do: method |> to_string() |> String.upcase()

  defp mask_head(head, scope) do
    %{
      head
      | headers: DataMasker.mask_headers(head.headers || %{}, scope),
        url: DataMasker.mask_url_query(head.url, scope)
    }
  end

  # The executions' URLs are the cascade's input and output, the same on
  # every execution of the exchange.
  defp url_change(executions) do
    Enum.find_value(executions, fn execution ->
      before = Map.get(execution, :original_url)
      after_url = Map.get(execution, :transformed_url)

      if is_binary(before) and is_binary(after_url) and before != after_url,
        do: {before, after_url}
    end)
  end

  # A request Rewrite step that applied a transformation. A response Rewrite
  # step does not run in the request phase, so its request outcome is
  # never `applied`.
  defp request_head_step_applied?(executions) do
    executions
    |> Enum.flat_map(&steps/1)
    |> Enum.any?(fn step ->
      to_string(detail(step, :plugin)) == "rewrite" and
        to_string(detail(step, :outcome)) == "applied" and
        step |> detail(:summary) |> transformations() |> Enum.any?()
    end)
  end

  # -- the response -------------------------------------------------------------

  defp response_changes(exchange, executions, scope) do
    case Map.get(exchange, :status_code) do
      nil ->
        %{recorded?: false}

      _status ->
        returned = DataMasker.mask_headers(Map.get(exchange, :response_headers) || %{}, scope)

        {header_rows, original_kept?} =
          case OriginalResponse.headers_of_exchange(exchange) do
            %{} = original ->
              rows =
                original
                |> DataMasker.mask_headers(scope)
                |> BeforeAfterComponents.header_rows(returned)

              {if(Enum.all?(rows, &(&1.status == :same)), do: [], else: rows), true}

            nil ->
              {response_header_rows(returned, executions), false}
          end

        %{
          recorded?: true,
          header_rows: header_rows,
          original_kept?: original_kept?,
          body: body_change(exchange, :response, executions, scope)
        }
    end
  end

  # What the steps' response phase did to each header, last step wins, as
  # rows for `BeforeAfterComponents.header_diff/1`. The value is the one
  # returned; the one before is not recorded (`old: nil`). A transformation
  # the returned head does not bear out (a modify of a header that was not
  # there, a removal a later step undid) has no row.
  defp response_header_rows(returned, executions) do
    returned_by_name =
      Map.new(returned, fn {name, value} -> {String.downcase(to_string(name)), {name, value}} end)

    executions
    |> Enum.flat_map(&steps/1)
    |> Enum.flat_map(fn step ->
      response = detail(step, :response)

      if is_map(response) and to_string(detail(response, :outcome)) == "applied",
        do: response |> detail(:summary) |> transformations() |> Enum.filter(&headers?/1),
        else: []
    end)
    |> Enum.reduce(%{}, &fold_header_ops/2)
    |> Enum.sort_by(fn {name, _op} -> name end)
    |> Enum.flat_map(fn {name, op} ->
      case {op, Map.get(returned_by_name, name)} do
        {{:set, _}, {recorded, value}} ->
          [%{name: to_string(recorded), status: :set, old: nil, new: format(value)}]

        {{:modify, _}, {recorded, value}} ->
          [%{name: to_string(recorded), status: :changed, old: nil, new: format(value)}]

        {{:removed, original}, nil} ->
          [%{name: original, status: :removed, old: nil, new: nil}]

        _ ->
          []
      end
    end)
  end

  defp fold_header_ops(transformation, acc) do
    acc =
      Enum.reduce(header_map(transformation, :add) ++ header_map(transformation, :set), acc, fn
        name, acc -> Map.put(acc, String.downcase(name), {:set, name})
      end)

    acc =
      Enum.reduce(header_list(transformation, :remove), acc, fn name, acc ->
        Map.put(acc, String.downcase(name), {:removed, name})
      end)

    Enum.reduce(header_map(transformation, :modify), acc, fn name, acc ->
      Map.update(acc, String.downcase(name), {:modify, name}, fn
        {:set, _} = set -> set
        _ -> {:modify, name}
      end)
    end)
  end

  defp header_map(transformation, key) do
    case detail(transformation, key) do
      %{} = map -> map |> Map.keys() |> Enum.map(&to_string/1)
      _ -> []
    end
  end

  defp header_list(transformation, key) do
    case detail(transformation, key) do
      names when is_list(names) -> Enum.map(names, &to_string/1)
      name when is_binary(name) -> [name]
      _ -> []
    end
  end

  defp format(value), do: BeforeAfterComponents.format_value(value)

  # -- bodies -------------------------------------------------------------------

  defp body_change(exchange, side, executions, scope) do
    case RewrittenBodies.read(exchange, side) do
      {:ok, after_body, content_type} ->
        content_type = content_type || Map.get(exchange, field(side, :content_type))

        case recorded_body(exchange, side) do
          {:ok, before} ->
            {:diff,
             %{
               before: mask_body(before, scope),
               after: mask_body(after_body, scope),
               content_type: content_type
             }}

          {:error, reason} ->
            {:after_only, mask_body(after_body, scope), content_type, reason}
        end

      {:error, reason} ->
        {:not_shown, "the body after the pipelines could not be read (#{error_text(reason)})"}

      :none ->
        body_outcome_change(body_outcomes(executions, side))
    end
  end

  # Nothing kept as rewritten: what the body phases recorded says why.
  defp body_outcome_change([]), do: nil

  defp body_outcome_change(outcomes) do
    statuses = Enum.map(outcomes, & &1.status)

    cond do
      "failed" in statuses ->
        {:failed, outcomes |> Enum.find(&(&1.status == "failed")) |> Map.get(:error)}

      "applied" in statuses ->
        {:not_shown,
         "a pipeline rewrote this body, but the body after the pipelines was not kept with this exchange"}

      "skipped" in statuses ->
        {:skipped,
         outcomes
         |> Enum.filter(&(&1.status == "skipped"))
         |> Enum.map(& &1.reason)
         |> Enum.reject(&is_nil/1)
         |> Enum.uniq()}

      true ->
        :unchanged
    end
  end

  # What the body phases recorded for `side` on each execution: the
  # pipeline's `summary.body.<side>`, or a step's own body outcome.
  defp body_outcomes(executions, side) do
    Enum.flat_map(executions, fn execution ->
      pipeline_level =
        case execution |> summary_value(:body) |> side_value(side) do
          %{} = outcome -> [outcome]
          _ -> []
        end

      step_level =
        execution
        |> steps()
        |> Enum.map(&step_body_outcome(&1, side))
        |> Enum.reject(&is_nil/1)

      Enum.map(pipeline_level ++ step_level, fn outcome ->
        %{
          status: to_string(detail(outcome, :status) || detail(outcome, :outcome)),
          reason: detail(outcome, :reason),
          error: detail(outcome, :error)
        }
      end)
    end)
  end

  @doc false
  # A step's own body outcome on `side`, when the recording keeps one: the
  # `<side>_body` phase entry, or `body.<side>`.
  def step_body_outcome(step, side) when is_map(step) do
    case detail(step, :"#{side}_body") do
      %{} = outcome -> outcome
      _ -> step |> detail(:body) |> side_value(side)
    end
  end

  def step_body_outcome(_step, _side), do: nil

  defp side_value(%{} = map, side) do
    case detail(map, side) do
      %{} = value -> value
      _ -> nil
    end
  end

  defp side_value(_value, _side), do: nil

  # The body as the client or the upstream sent it, in full, or why not.
  defp recorded_body(exchange, side) do
    storage = to_string(Map.get(exchange, field(side, :storage_type)) || "")
    size = Map.get(exchange, field(side, :body_size)) || 0

    if storage == "" or size == 0 do
      {:ok, ""}
    else
      case unreadable_reason(exchange, side, storage) do
        nil -> stored_body(exchange, side, storage)
        reason -> {:error, reason}
      end
    end
  end

  defp unreadable_reason(exchange, side, storage) do
    cond do
      storage == "capture_failed" ->
        "the body before the pipelines could not be stored when it was recorded"

      Map.get(exchange, field(side, :is_truncated)) == true ->
        "the body before the pipelines was recorded only in part (over the recording limit)"

      encoded?(Map.get(exchange, field(side, :headers))) and
          Map.get(exchange, field(side, :decompressed)) != true ->
        "the body before the pipelines is stored compressed"

      true ->
        nil
    end
  end

  defp stored_body(exchange, side, "file"),
    do: read_file(exchange, Map.get(exchange, field(side, :file_path)))

  defp stored_body(exchange, side, "inline_binary"),
    do: {:ok, Map.get(exchange, field(side, :binary_body)) || ""}

  defp stored_body(exchange, side, _storage),
    do: {:ok, Map.get(exchange, field(side, :text_body)) || ""}

  defp read_file(exchange, path) do
    # SECURITY: the path comes from a database row; read only inside the
    # exchange's tenant storage.
    if is_binary(path) and BodyStorage.within_tenant_storage?(path, Map.get(exchange, :tenant_id)) do
      case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
        {:ok, body} ->
          {:ok, body}

        {:error, reason} ->
          Logger.warning("Pipeline changes: body file #{path} cannot be read: #{inspect(reason)}")
          {:error, "the body before the pipelines could not be read"}
      end
    else
      Logger.error("Pipeline changes: body path outside the tenant's storage refused: #{path}")
      {:error, "the body before the pipelines could not be read"}
    end
  end

  defp field(side, name), do: :"#{side}_#{field_suffix(name)}"

  defp field_suffix(:headers), do: "headers"
  defp field_suffix(:decompressed), do: "body_decompressed"
  defp field_suffix(:file_path), do: "body_file_path"
  defp field_suffix(:body_size), do: "body_size"
  defp field_suffix(name), do: Atom.to_string(name)

  defp encoded?(headers) when is_map(headers) do
    Enum.any?(headers, fn {name, value} ->
      String.downcase(to_string(name)) == "content-encoding" and
        String.downcase(String.trim(format(value))) not in ["", "identity"]
    end)
  end

  defp encoded?(_headers), do: false

  # Text is masked as the monitor masks it; bytes that are not UTF-8 are not
  # text a masking pattern applies to.
  defp mask_body(body, scope) when is_binary(body) do
    if String.valid?(body), do: DataMasker.mask_body(body, scope), else: body
  end

  defp error_text(:capture_failed), do: "it could not be stored when the exchange was recorded"
  defp error_text(:enoent), do: "its file is gone"
  defp error_text(:outside_storage), do: "its file is outside the tenant's storage"

  defp error_text(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp error_text(reason), do: inspect(reason)

  # -- execution data -------------------------------------------------------------

  defp pipeline_order(execution) do
    case summary_value(execution, :pipeline_order) do
      order when is_integer(order) -> order
      _ -> 0
    end
  end

  defp steps(execution) do
    case summary_value(execution, :steps) do
      steps when is_list(steps) -> Enum.filter(steps, &is_map/1)
      _ -> []
    end
  end

  defp summary_value(execution, key) do
    case Map.get(execution, :summary) do
      %{} = summary -> detail(summary, key)
      _ -> nil
    end
  end

  # A Rewrite step records its `rewrites`; an execution recorded before the
  # Rewrite plugin holds `transformations`.
  defp transformations(%{} = summary) do
    case detail(summary, :rewrites) || detail(summary, :transformations) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp transformations(_summary), do: []

  defp headers?(transformation), do: to_string(detail(transformation, :type)) == "headers"

  defp detail(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp detail(_map, _key), do: nil

  # -- rendering ------------------------------------------------------------------

  @doc """
  The Changes view: a heading naming how many pipelines it covers, then the
  request and the response (side by side from `lg`, stacked again from `xl`
  where the modal puts the view in a column of its own). `stacked` keeps
  them one above the other at every width, for a view drawn in half a row
  (an expanded exchange's Response column).

  `heading` sets how the view is titled: `:section` (the default) is the
  underlined section heading of the modal and the Executions tab; `:plain`
  is a field label ("Changes:"), for a view drawn inside a collapsible
  group of an expanded exchange, whose group header is the section title.
  """
  attr :id, :string, default: "pipeline-changes"
  attr :changes, :map, required: true
  attr :stacked, :boolean, default: false
  attr :heading, :atom, default: :section, values: [:section, :plain]

  def changes(assigns) do
    ~H"""
    <section id={@id} data-state={@changes.state} class="space-y-4">
      <div>
        <h2
          :if={@heading == :section}
          class="inline-block font-semibold text-gray-900 dark:text-white border-b pb-2"
        >
          Changes on this exchange<span
            :if={@changes.pipeline_count > 1}
            id={"#{@id}-scope"}
            class="ml-1 font-normal text-gray-600 dark:text-gray-300"
          >(all {@changes.pipeline_count} pipelines)</span>
        </h2>
        <span
          :if={@heading == :plain}
          id={"#{@id}-label"}
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Changes<span
            :if={@changes.pipeline_count > 1}
            id={"#{@id}-scope"}
            class="ml-1 font-normal text-gray-600 dark:text-gray-300"
          >(all {@changes.pipeline_count} pipelines)</span>:
        </span>
        <p class={[
          "text-xs text-gray-500 dark:text-gray-300",
          if(@heading == :section, do: "mt-2", else: "mt-1")
        ]}>
          <%= if @changes.pipeline_count > 1 do %>
            The net effect of every pipeline that ran, as recorded. Each pipeline's steps are listed with it.
          <% else %>
            What the pipeline changed, as recorded.
          <% end %>
        </p>
      </div>

      <p
        :if={@changes.state == :gone}
        id={"#{@id}-gone"}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        The exchange is no longer stored, so its changes cannot be shown.
      </p>
      <p
        :if={@changes.state == :error}
        id={"#{@id}-error"}
        role="alert"
        class="text-sm text-red-600 dark:text-red-400"
      >
        Could not read the exchange.
      </p>

      <div
        :if={@changes.state == :ok}
        class={["grid grid-cols-1 gap-4", !@stacked && "lg:grid-cols-2 xl:grid-cols-1"]}
      >
        <.request_changes id={"#{@id}-request"} request={@changes.request} />
        <.response_changes id={"#{@id}-response"} response={@changes.response} />
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :request, :map, required: true

  defp request_changes(assigns) do
    {head_changed?, before, after_head} =
      case assigns.request.head do
        {:diff, before, after_head} -> {before != after_head, before, after_head}
        {:url_only, before, after_url} -> {before != after_url, before, after_url}
        :unchanged -> {false, nil, nil}
      end

    assigns =
      assigns
      |> assign(:head_changed?, head_changed?)
      |> assign(:before, before)
      |> assign(:after_head, after_head)
      |> assign(:changed?, head_changed? or body_changed?(assigns.request.body))

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Request</h5>

      <%= cond do %>
        <% @head_changed? and match?({:diff, _, _}, @request.head) -> %>
          <BeforeAfterComponents.line_diff
            :if={@before.method != @after_head.method}
            id={"#{@id}-method"}
            label="Method"
            old={@before.method}
            new={@after_head.method}
          />
          <.url_diff
            :if={@before.url != @after_head.url}
            id={"#{@id}-url"}
            old={@before.url}
            new={@after_head.url}
          />
          <BeforeAfterComponents.header_diff
            id={"#{@id}-headers"}
            old={@before.headers}
            new={@after_head.headers}
            only_changed
          />
        <% match?({:url_only, _, _}, @request.head) -> %>
          <.url_diff id={"#{@id}-url"} old={@before} new={@after_head} />
          <p id={"#{@id}-headers-not-kept"} class="text-xs text-gray-500 dark:text-gray-300">
            The request headers before the pipelines are not recorded for this exchange.
          </p>
        <% true -> %>
          <p
            :if={@request.head_step_applied?}
            id={"#{@id}-head-not-kept"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No change to the request head is recorded: the head before the pipelines is kept only when one changes it.
          </p>
      <% end %>

      <.body_section id={"#{@id}-body"} side={:request} label="Request body" body={@request.body} />

      <p :if={not @changed?} id={"#{@id}-none"} class="text-xs text-gray-500 dark:text-gray-300">
        No changes
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :response, :map, required: true

  defp response_changes(%{response: %{recorded?: false}} = assigns) do
    ~H"""
    <div id={@id} data-changed="false" class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Response</h5>
      <p id={"#{@id}-not-recorded"} class="text-xs text-gray-500 dark:text-gray-300">
        The exchange has no recorded response.
      </p>
    </div>
    """
  end

  defp response_changes(assigns) do
    assigns =
      assign(
        assigns,
        :changed?,
        assigns.response.header_rows != [] or body_changed?(assigns.response.body)
      )

    ~H"""
    <div id={@id} data-changed={to_string(@changed?)} class={panel_class()}>
      <h5 class={BeforeAfterComponents.heading_class()}>Response</h5>

      <div :if={@response.header_rows != []}>
        <BeforeAfterComponents.header_diff
          id={"#{@id}-headers"}
          rows={@response.header_rows}
          only_changed={@response.original_kept?}
        />
        <p
          :if={not @response.original_kept?}
          id={"#{@id}-headers-not-kept"}
          class="mt-1 text-xs text-gray-500 dark:text-gray-300"
        >
          This exchange was recorded as returned to the client; header values from before the pipelines are not kept.
        </p>
      </div>

      <.body_section
        id={"#{@id}-body"}
        side={:response}
        label="Response body"
        body={@response.body}
      />

      <p :if={not @changed?} id={"#{@id}-none"} class="text-xs text-gray-500 dark:text-gray-300">
        No changes
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :old, :string, required: true
  attr :new, :string, required: true

  # The URL, and under it the parts that changed.
  defp url_diff(assigns) do
    assigns = assign(assigns, :parts, url_parts(assigns.old, assigns.new))

    ~H"""
    <div class="space-y-1">
      <BeforeAfterComponents.line_diff id={@id} label="URL" old={@old} new={@new} />
      <div :if={@parts != []} class="ml-3 space-y-1">
        <BeforeAfterComponents.line_diff
          :for={{label, old, new} <- @parts}
          id={"#{@id}-#{String.downcase(label)}"}
          label={label}
          old={old}
          new={new}
        />
      </div>
    </div>
    """
  end

  defp url_parts(old, new) do
    {old_uri, new_uri} = {URI.parse(old || ""), URI.parse(new || "")}

    [
      {"Scheme", old_uri.scheme, new_uri.scheme},
      {"Host", host_port(old_uri), host_port(new_uri)},
      {"Path", old_uri.path || "/", new_uri.path || "/"},
      {"Query", old_uri.query || "", new_uri.query || ""}
    ]
    |> Enum.reject(fn {_label, old, new} -> old == new end)
  end

  defp host_port(%URI{host: host, port: port, scheme: scheme}) do
    if port in [nil, URI.default_port(scheme || "http")],
      do: host,
      else: "#{host}:#{port}"
  end

  attr :id, :string, required: true
  attr :side, :atom, required: true
  attr :label, :string, required: true
  attr :body, :any, required: true

  defp body_section(%{body: nil} = assigns), do: ~H""

  defp body_section(%{body: {:diff, _}} = assigns) do
    ~H"""
    <BeforeAfterComponents.body_change
      id={@id}
      side={@side}
      label={@label}
      body={elem(@body, 1)}
    />
    """
  end

  defp body_section(%{body: {:after_only, _, _, _}} = assigns) do
    {_, after_body, content_type, reason} = assigns.body

    assigns =
      assign(assigns, after_body: after_body, content_type: content_type, reason: reason)

    ~H"""
    <div id={@id} data-changed="true" class="space-y-1 text-xs">
      <h5 class={BeforeAfterComponents.heading_class()}>{@label}</h5>
      <p id={"#{@id}-no-diff"} class="text-amber-700 dark:text-amber-400">
        Rewritten. No diff: {@reason}.
      </p>
      <BeforeAfterComponents.body_pane
        id={"#{@id}-after"}
        side={@side}
        caption="After pipelines"
        body={@after_body}
        content_type={@content_type}
      />
    </div>
    """
  end

  defp body_section(assigns) do
    ~H"""
    <div id={@id} data-changed={to_string(body_changed?(@body))} class="space-y-1 text-xs">
      <h5 class={BeforeAfterComponents.heading_class()}>{@label}</h5>
      <%= case @body do %>
        <% :unchanged -> %>
          <p id={"#{@id}-unchanged"} class="text-gray-500 dark:text-gray-300">Unchanged</p>
        <% {:not_shown, reason} -> %>
          <p id={"#{@id}-not-shown"} class="text-amber-700 dark:text-amber-400">
            Not shown: {reason}.
          </p>
        <% {:failed, error} -> %>
          <p id={"#{@id}-failed"} class="text-red-700 dark:text-red-400 break-all">
            A body step failed{if error, do: ": #{error}"}.
          </p>
        <% {:skipped, reasons} -> %>
          <p id={"#{@id}-skipped"} class="text-amber-700 dark:text-amber-400">
            Not rewritten{if reasons != [], do: ": #{Enum.join(reasons, "; ")}"}.
          </p>
      <% end %>
    </div>
    """
  end

  defp body_changed?({:diff, %{before: before, after: after_body}}), do: before != after_body
  defp body_changed?({:after_only, _, _, _}), do: true
  defp body_changed?({:not_shown, _}), do: true
  defp body_changed?(_body), do: false

  defp panel_class,
    do:
      "p-3 space-y-2 rounded-md border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-900/40 min-w-0"
end
