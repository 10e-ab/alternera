defmodule AlterneraWeb.RequestLive.StartPipeline do
  @moduledoc """
  The **Start a pipeline** dialog of a request's Next step
  (`Intakes.StartPipeline`): a new pipeline or one that exists, for a flow
  that has none. `RequestLive.Show` holds what is in the form and handles its
  events.
  """

  use AlterneraWeb, :html

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.StartPipeline
  alias AlterneraWeb.LandscapeRows

  @fields ~w(flow name host pipeline)

  @doc "The form as it opens: a new pipeline for the first flow that has none; nil without one."
  @spec form(Intake.t(), [map()]) :: map() | nil
  def form(request, registry) do
    case StartPipeline.flows(request) do
      [{flow, at} | _rest] ->
        Map.merge(suggested(flow, registry), %{
          "how" => "new",
          "flow" => to_string(at),
          "row" => flow,
          "pipeline" => ""
        })

      [] ->
        nil
    end
  end

  @doc """
  The form after a change. Another flow brings its own name and host, unless
  the reader typed others.
  """
  @spec change(map(), map(), Intake.t(), [map()]) :: map()
  def change(form, params, request, registry) do
    typed = Map.merge(form, Map.take(params, @fields))

    with true <- typed["flow"] != form["flow"],
         {flow, _at} <-
           Enum.find(StartPipeline.flows(request), fn {_flow, at} ->
             to_string(at) == typed["flow"]
           end) do
      before = suggested(form["row"], registry)

      for {key, value} <- suggested(flow, registry),
          typed[key] == before[key],
          into: Map.put(typed, "row", flow),
          do: {key, value}
    else
      _same_or_gone -> Map.put(typed, "flow", form["flow"])
    end
  end

  @doc "What the form asks `Intakes.StartPipeline.run/4` for."
  @spec what(map(), [{String.t(), String.t()}]) ::
          {:ok, StartPipeline.what()} | {:error, String.t()}
  def what(%{"how" => "existing", "pipeline" => name}, pipelines) do
    case LandscapeRows.pipeline_id(name, pipelines) do
      {:ok, ""} -> {:error, "Pick the pipeline."}
      {:ok, id} -> {:ok, {:existing, id}}
      :unknown -> {:error, "No pipeline is named #{String.trim(name)}."}
    end
  end

  def what(form, _pipelines), do: {:ok, {:new, form["name"], form["host"]}}

  # The flow's name, and the host of the system it goes to when that is one
  # system with one host.
  defp suggested(flow, registry) do
    hosts =
      for id <- List.wrap(flow["to"]),
          %{endpoints: endpoints} when is_list(endpoints) <-
            [Enum.find(registry, &(to_string(&1.id) == id))],
          endpoint <- endpoints,
          uniq: true,
          do: endpoint.host_pattern

    %{"name" => flow["name"] || "", "host" => if(match?([_], hosts), do: hd(hosts), else: "")}
  end

  attr :form, :map, default: nil, doc: "`form/2`, or nil while the dialog is closed"
  attr :request, :map, required: true
  attr :pipelines, :list, required: true
  attr :error, :string, default: nil

  def dialog(assigns) do
    ~H"""
    <.alternera_modal
      :if={@form}
      id="start-pipeline"
      show
      title="Start a pipeline"
      on_cancel="close_start_pipeline"
    >
      <:body>
        <div class="space-y-4">
          <.callout :if={@error} id="start-pipeline-error" kind={:error}>{@error}</.callout>
          <div class="alternera-segmented" role="radiogroup" aria-label="Which pipeline">
            <button
              :for={{how, label} <- [{"new", "New pipeline"}, {"existing", "One that exists"}]}
              type="button"
              id={"start-pipeline-#{how}"}
              class="alternera-segment px-3"
              role="radio"
              aria-checked={to_string(@form["how"] == how)}
              phx-click="start_pipeline_how"
              phx-value-how={how}
            >
              {label}
            </button>
          </div>
          <form
            id="start-pipeline-form"
            phx-change="start_pipeline_change"
            phx-submit="start_pipeline"
            class="space-y-4"
          >
            <.input
              id="start-pipeline-flow"
              name="start[flow]"
              type="select"
              label="For the flow"
              value={@form["flow"]}
              options={
                for {flow, at} <- StartPipeline.flows(@request),
                    do: {flow["name"] || "Flow #{at + 1}", to_string(at)}
              }
            />
            <%= if @form["how"] == "new" do %>
              <.input
                id="start-pipeline-name"
                name="start[name]"
                label="Name"
                value={@form["name"]}
                required
              />
              <div>
                <.input
                  id="start-pipeline-host"
                  name="start[host]"
                  label="Host"
                  value={@form["host"]}
                  placeholder="api.example.com"
                  aria-describedby="start-pipeline-host-hint"
                />
                <p id="start-pipeline-host-hint" class="alternera-page-note mt-1">
                  May be empty. The pipeline is then private: it matches no traffic, and only other pipelines call it, until you turn Private off in its draft and give it a host.
                </p>
              </div>
            <% else %>
              <div>
                <label for="start-pipeline-pipeline" class="block text-sm font-semibold leading-6">
                  Pipeline
                </label>
                <.suggest_input
                  id="start-pipeline-pipeline"
                  name="start[pipeline]"
                  value={@form["pipeline"]}
                  suggestions={Enum.map(@pipelines, &elem(&1, 1))}
                  placeholder="Type part of its name"
                  class="alternera-input w-full"
                  wrapper_class="mt-2"
                />
              </div>
            <% end %>
          </form>
          <p class="alternera-page-note" id="start-pipeline-note">
            <%= if @form["how"] == "new" do %>
              The pipeline is created turned off, named on the flow, and opened as this request's draft. No traffic runs it. Making the draft live turns it on.
            <% else %>
              The pipeline is named on the flow, and a draft of it is opened for this request. The pipeline itself stays as it is.
            <% end %>
          </p>
        </div>
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_start_pipeline">
          Cancel
        </.alternera_button>
        <.alternera_button
          id="start-pipeline-save"
          type="submit"
          variant="primary"
          form="start-pipeline-form"
          phx-disable-with="Creating…"
        >
          Create and open the draft
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end
end
