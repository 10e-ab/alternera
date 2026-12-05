defmodule Alternera.PipelineFactory do
  @moduledoc """
  Factory functions for creating pipeline test data.

  Builders accept the pre-pipeline attributes `request_transformations`,
  `response_transformations` and `metadata` (the three configuration
  override keys) and turn them into steps with `steps_from/1`, so a test
  written for pipelines keeps its intent. `steps` given directly wins.

  Steps given as one flat list, each with its `settings.direction`, the
  shape before sections, become `on_receive` and `on_send`
  (`Pipelines.Sections.split_flat/2`, `sections_from/1`), and those, with
  `continue`, the shape before the sections, become the pipeline's
  `before`, `implementation` and `after` with the migration's rule
  (`Pipelines.Flow.from_legacy/3`, an upstream as `Pipelines.SiteUpstream`
  tells it from the tenant's reverse sites): `continue: true` makes the
  Implementation a Continue, otherwise an Upstream, or on an answer-only
  site the `on_receive` steps themselves. A `flow` given as one list with
  a pivot step in it is cut into the sections (`Flow.from_list/1`).
  Sections given directly win; so do `on_error` and the old lists given
  directly over steps.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Sections
  alias Alternera.Pipelines.SiteUpstream

  @override_keys ~w(retry_policy timeout_ms protocol_preference)
  @section_keys [:on_receive, :on_send, :on_error]

  @doc """
  The steps a pipeline with these attributes becomes: for the request, a
  Rewrite step holding its head transformations and a Transform step
  holding its body ones as actions, without `type` (each only when it has
  some), then the same for the response, then a Configuration step when its metadata carries an
  override. The same rule the migrations apply.
  """
  def steps_from(attrs) do
    request = attrs[:request_transformations] || []
    response = attrs[:response_transformations] || []

    overrides =
      for {key, value} <- attrs[:metadata] || %{},
          to_string(key) in @override_keys,
          not is_nil(value),
          into: %{},
          do: {to_string(key), value}

    transform = side_steps("request", request) ++ side_steps("response", response)

    configuration =
      if overrides != %{},
        do: [%{"plugin" => "configuration", "settings" => overrides}],
        else: []

    transform ++ configuration
  end

  @doc """
  The sections a flat step list becomes: `%{on_receive:, on_send:}`,
  each step in the section of its `settings.direction` (a step without one
  in `on_receive`), the direction dropped.
  """
  def sections_from(steps) do
    sections = Sections.split_flat(steps)
    %{on_receive: sections["on_receive"], on_send: sections["on_send"]}
  end

  @doc """
  `attrs` with any `request_transformations`, `response_transformations`
  and `metadata` (atom or string keys), and any flat `steps`, replaced by
  the flow they become (`steps_from/1`, `sections_from/1`, `to_flow/1`),
  and `on_receive`, `on_send` and `continue` likewise. Attributes that
  already hold a flow pass through.
  """
  def with_steps(attrs) when is_map(attrs), do: attrs |> with_sections() |> to_flow()

  @doc """
  `attrs` with the sections (`before`, `implementation`, `after`, and
  `on_error`) in place of the older shapes: one `flow` list with a pivot
  step in it is cut at the pivot (`Flow.from_list/1`); `on_receive`,
  `on_send` and `continue` become sections by the migration's rule
  (`Flow.from_legacy/3`), the site's upstream read from the tenant's
  reverse sites when `tenant_id` and `host_pattern` are given, else
  assumed. Attributes with sections, or with none of the old keys, pass
  through.
  """
  def to_flow(attrs) when is_map(attrs) do
    string? = Enum.any?(Map.keys(attrs), &is_binary/1)
    fetch = fn key -> Map.get(attrs, key, Map.get(attrs, Atom.to_string(key))) end

    cond do
      Flow.sectioned?(attrs) ->
        Map.drop(attrs, [:flow, "flow"])

      is_list(fetch.(:flow)) ->
        attrs
        |> Map.drop([
          :flow,
          "flow",
          :on_receive,
          :on_send,
          :continue,
          "on_receive",
          "on_send",
          "continue"
        ])
        |> put_sections(Flow.from_list(fetch.(:flow)), string?)

      Flow.legacy?(attrs) ->
        upstream? = SiteUpstream.for_host(fetch.(:tenant_id), fetch.(:host_pattern))

        attrs
        |> Map.drop([:on_receive, :on_send, :continue, "on_receive", "on_send", "continue"])
        |> put_sections(Flow.from_legacy(attrs, upstream?), string?)

      true ->
        attrs
    end
  end

  @doc "`to_flow/1`: the sections a test's attributes stand for."
  def to_sections(attrs) when is_map(attrs), do: to_flow(attrs)

  defp put_sections(attrs, sections, string?) do
    Enum.reduce(sections, attrs, fn {key, nodes}, acc ->
      Map.put(acc, if(string?, do: key, else: String.to_existing_atom(key)), nodes)
    end)
  end

  defp with_sections(attrs) when is_map(attrs) do
    old_keys = [:request_transformations, :response_transformations, :metadata, :steps]
    string_keys = Enum.map(old_keys, &Atom.to_string/1)

    if Enum.any?(old_keys ++ string_keys, &Map.has_key?(attrs, &1)) do
      fetch = fn key -> Map.get(attrs, key, Map.get(attrs, Atom.to_string(key))) end

      steps =
        fetch.(:steps) ||
          steps_from(%{
            request_transformations: fetch.(:request_transformations),
            response_transformations: fetch.(:response_transformations),
            metadata: fetch.(:metadata)
          })

      string? = Enum.any?(Map.keys(attrs), &is_binary/1)

      steps
      |> sections_from()
      |> Enum.reduce(Map.drop(attrs, old_keys ++ string_keys), fn {key, nodes}, acc ->
        Map.put_new(acc, if(string?, do: Atom.to_string(key), else: key), nodes)
      end)
    else
      attrs
    end
  end

  @doc """
  A pipeline's steps as one flat list, each with its side's direction:
  Before and the Implementation's own steps as request steps, After as
  response steps (`on_receive` and `on_send` for a map in the old shape).
  The pivot is left out.
  """
  def flat_steps(pipeline) do
    {request, response} =
      cond do
        Flow.sectioned?(pipeline) ->
          split = Flow.split(pipeline)
          {split.request ++ split.own, split.response}

        is_list(Map.get(pipeline, :flow)) ->
          split = pipeline |> Map.get(:flow) |> Flow.from_list() |> Flow.split()
          {split.request ++ split.own, split.response}

        true ->
          {Map.get(pipeline, :on_receive) || [], Map.get(pipeline, :on_send) || []}
      end

    {steps, _dropped} = Sections.flatten(%{on_receive: request, on_send: response})
    steps
  end

  @doc """
  The transformations a pipeline's request Rewrite and Transform steps hold,
  in step order (`[]` without any); a Transform step's actions read back
  as `"type" => "body"` transformations, the form `steps_from/1` takes.
  """
  def request_transformations(pipeline), do: side_transformations(pipeline, "request")

  @doc """
  The transformations a pipeline's response Rewrite and Transform steps
  hold, in step order (`[]` without any).
  """
  def response_transformations(pipeline), do: side_transformations(pipeline, "response")

  @doc "The settings of a pipeline's Configuration step (`%{}` without one)."
  def configuration_settings(pipeline) do
    case Enum.find(flat_steps(pipeline), &(&1["plugin"] == "configuration")) do
      nil -> %{}
      step -> step["settings"] || %{}
    end
  end

  @doc """
  The Rewrite step and the Transform step one side's transformations
  become: head ones under `rewrites` in a `rewrite` step, body ones
  under `actions` without their `type` in a `transform` step, each with
  `direction` and only when it has some.
  """
  def side_steps(direction, transformations) do
    {body, head} = Enum.split_with(transformations, &body?/1)
    actions = Enum.map(body, &Map.drop(&1, ["type", :type]))

    step(direction, "rewrite", "rewrites", head) ++
      step(direction, "transform", "actions", actions)
  end

  defp body?(transformation) when is_map(transformation),
    do: (transformation["type"] || transformation[:type]) == "body"

  defp body?(_transformation), do: false

  defp step(_direction, _plugin, _key, []), do: []

  defp step(direction, plugin, key, entries),
    do: [%{"plugin" => plugin, "settings" => %{"direction" => direction, key => entries}}]

  defp side_transformations(pipeline, direction) do
    Enum.flat_map(flat_steps(pipeline), fn step ->
      settings = step["settings"] || %{}

      cond do
        settings["direction"] != direction ->
          []

        step["plugin"] == "rewrite" ->
          settings["rewrites"] || []

        step["plugin"] == "transform" ->
          Enum.map(settings["actions"] || [], &Map.put(&1, "type", "body"))

        true ->
          []
      end
    end)
  end

  @doc """
  Creates a basic pipeline map for testing.
  """
  def pipeline_attrs(attrs \\ %{}) do
    %{
      tenant_id: attrs[:tenant_id] || Ecto.UUID.generate(),
      name: attrs[:name] || "Test Pipeline #{System.unique_integer([:positive])}",
      description: attrs[:description] || "Test pipeline",
      host_pattern: attrs[:host_pattern] || "test.example.com",
      priority: attrs[:priority] || 100,
      enabled: Map.get(attrs, :enabled, true),
      # Without this, `continue: true` passed by a caller was silently dropped
      # and every factory pipeline terminated the cascade.
      continue: Map.get(attrs, :continue, false),
      conditions: attrs[:conditions] || []
    }
    |> Map.merge(sections_from(attrs[:steps] || steps_from(attrs)))
    |> Map.merge(
      Map.take(
        attrs,
        @section_keys ++
          [
            :deadline_ms,
            :body_max_bytes,
            :over_limit,
            :request_body_index,
            :response_body_index,
            :parameters,
            :context,
            :access_groups,
            :access_proxy_users,
            :access_scopes
          ]
      )
    )
    |> with_given_flow(attrs)
  end

  # Sections, or one `flow` list, given directly win over the old lists;
  # otherwise those become the sections.
  defp with_given_flow(built, attrs) do
    given = Map.take(attrs, [:flow, :before, :implementation, :after])

    if given != %{} do
      built
      |> Map.drop([:on_receive, :on_send, :continue])
      |> Map.merge(given)
      |> Map.put(:on_error, Map.get(attrs, :on_error, []))
      |> to_flow()
    else
      to_flow(built)
    end
  end

  @doc """
  Creates a pipeline with port redirection transformation.
  """
  def port_redirect_pipeline_attrs(attrs \\ %{}) do
    from_host = attrs[:from_host] || "localhost"
    to_host = attrs[:to_host] || "localhost:8089"

    pipeline_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Port redirect pipeline",
        host_pattern: from_host,
        # The Host field takes no port: the source port is a Port condition.
        conditions:
          attrs[:conditions] || [%{"type" => "port", "operator" => "equals", "value" => 8082}],
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => to_host
          }
        ]
      })
    )
  end

  @doc """
  Creates a pipeline with wildcard pattern.
  """
  def wildcard_pipeline_attrs(attrs \\ %{}) do
    pipeline_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Wildcard pipeline",
        host_pattern: attrs[:host_pattern] || "*.example.com",
        conditions: [
          %{
            "type" => "method",
            "value" => attrs[:method] || "GET"
          }
        ]
      })
    )
  end

  @doc """
  Creates a pipeline with header manipulation.
  """
  def header_manipulation_pipeline_attrs(attrs \\ %{}) do
    pipeline_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Header manipulation pipeline",
        request_transformations: [
          %{
            "type" => "headers",
            "add" => Map.get(attrs, :add_headers, %{"X-Custom-Header" => "value"}),
            "remove" => Map.get(attrs, :remove_headers, ["X-Remove-Me"])
          }
        ]
      })
    )
  end

  @doc """
  Creates a pipeline with path-based conditions.
  """
  def path_based_pipeline_attrs(attrs \\ %{}) do
    pipeline_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Path-based pipeline",
        conditions: [
          %{
            "type" => "path",
            "pattern" => attrs[:path_pattern] || "/api/v1/*",
            "operator" => "matches"
          }
        ]
      })
    )
  end

  @doc """
  Creates a pipeline execution record for testing.
  """
  def pipeline_execution_attrs(attrs \\ %{}) do
    %{
      pipeline_id: attrs[:pipeline_id] || Ecto.UUID.generate(),
      tenant_id: attrs[:tenant_id] || Ecto.UUID.generate(),
      # Without this an `exchange_id` passed by a caller was silently dropped,
      # and every execution was recorded without one.
      exchange_id: attrs[:exchange_id],
      request_id: attrs[:request_id] || "req-#{System.unique_integer([:positive])}",
      method: attrs[:method] || "GET",
      original_url: attrs[:original_url] || "http://test.example.com/path",
      transformed_url: attrs[:transformed_url] || "http://backend.example.com/path",
      conditions_matched: Map.get(attrs, :conditions_matched, true),
      summary: attrs[:summary] || %{},
      execution_time_us: attrs[:execution_time_us] || 1500,
      success: Map.get(attrs, :success, true),
      error_message: attrs[:error_message],
      pipeline_revision: attrs[:pipeline_revision],
      step_time_us: attrs[:step_time_us],
      response_time_us: attrs[:response_time_us],
      status_code: attrs[:status_code],
      reductions: attrs[:reductions],
      caller_key: attrs[:caller_key],
      caller_name: attrs[:caller_name],
      usage_plan_id: attrs[:usage_plan_id],
      environment_id: attrs[:environment_id]
    }
  end

  @doc """
  Inserts a pipeline directly into the database for testing.
  """
  def insert_pipeline(attrs \\ %{}) do
    attrs
    |> pipeline_attrs()
    |> then(fn create_attrs ->
      tenant_id = create_attrs.tenant_id

      Alternera.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, create_attrs, authorize?: false, tenant: tenant_id)
      |> Ash.create!(tenant: tenant_id)
    end)
  end

  @doc """
  Inserts a pipeline execution directly into the database for testing.
  """
  def insert_pipeline_execution(attrs \\ %{}) do
    attrs
    |> pipeline_execution_attrs()
    |> then(fn execution_attrs ->
      tenant_id = execution_attrs.tenant_id

      Alternera.Pipelines.PipelineExecution
      |> Ash.Changeset.for_create(:create, execution_attrs, authorize?: false, tenant: tenant_id)
      |> Ash.create!(tenant: tenant_id)
    end)
  end

  @doc """
  Creates multiple pipelines for priority testing.
  """
  def create_priority_test_pipelines(tenant_id) do
    [
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "High priority pipeline",
        priority: 10,
        host_pattern: "priority.example.com"
      }),
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Medium priority pipeline",
        priority: 50,
        host_pattern: "priority.example.com"
      }),
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Low priority pipeline",
        priority: 100,
        host_pattern: "priority.example.com"
      })
    ]
  end
end
