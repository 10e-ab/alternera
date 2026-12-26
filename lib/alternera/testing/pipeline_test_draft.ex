defmodule Alternera.Testing.PipelineTestDraft do
  @moduledoc """
  A pipeline test as its editor holds it (spec 067, the pipeline test
  editor): the fields a person edits, in the plain string-keyed form a
  LiveView form posts and keeps. A draft comes from a stored test
  (`from_test/1`) or is new for a pipeline (`new/1`); it runs without
  being saved (`to_test/2`, which `PipelineTests.run/3` takes), and
  `save/5` creates or updates the test from it.

  The shape:

      %{
        "name" => "GET /parts/1",
        "enabled" => true,
        "labels" => [["host", "parts.example"]],
        "input" => %{"method" => "GET", "url" => "…", "headers" => [["accept", "*/*"]], "body" => ""},
        "stubs" => [%{"key" => "…", "id" => nil | "<stub id>", "kind" => "upstream" | "call",
                      "pipeline_id" => "…", "step_id" => "token", "ordinal" => 0,
                      "method" => "POST", "url" => "…", "status_code" => 200,
                      "response_headers" => [["content-type", "application/json"]],
                      "response_text_body" => "…", "binary" => false}],
        "store_seed" => [%{"store" => "…", "key" => "…", "value" => "<JSON>", "age_ms" => 0, "ttl_ms" => nil}],
        "expectations" => %{"combinator" => "and", "assertions" => […], "groups" => []},
        "ignored_headers" => ["date"],
        "ignored_header_sides" => %{"x-request-id" => "response_header"},
        "ignored_paths" => ["$.requestId"],
        "staleness" => %{"compare" => "structure", "headers" => %{"upstream" => ["etag"]}}
      }

  A call test's input (`TestRun.call?/1`) adds `"kind" => "call"`,
  `"inputs"` and `"context"`, each a list of `[name, text]` pairs; a new
  test of a private pipeline is one, with a row per parameter and no
  upstream answer.

  Headers and labels are lists of pairs, so the form keeps their order and
  an empty row while it is typed in. A stub whose answer was recorded as
  binary or into a file (`"binary" => true`) keeps that answer: the editor
  shows it and does not change it.

  A body that is only the start of the recorded one (the test was saved
  from an exchange that kept only part of it) carries a cut mark: the
  draft's `"input_body_cut"` for the input's body, a stub's
  `"response_cut"` for its answer, each `%{"size" => whole body's bytes,
  "sha256" => hex digest of the part kept}`, taken with CRLF read as LF and
  the ends trimmed, as a textarea gives the body back. The mark holds while
  the body is the part kept; a body edited into anything else is whole, and
  saving it clears the mark.
  """

  require Logger

  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.TestRun
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Testing.Assertions.StepSpyAssertion
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTestStub
  alias Ash.Resource.Info

  @type t :: map()

  @sections [:before, :implementation, :after, :on_error]

  @upstream_types ~w(request_method request_url request_header request_body)

  @doc """
  A new test's draft for `pipeline`: a GET of the pipeline's host, an
  upstream answer of 200 and one answer per Request step the pipeline
  makes, and no expectations yet (a run, then Take result as
  expectations, gives them).
  """
  @spec new(map()) :: t()
  def new(pipeline) do
    private? = Private.private?(pipeline)

    %{
      "name" => if(private?, do: "New call test", else: "New test"),
      "enabled" => true,
      "labels" => [],
      "input" =>
        Map.merge(
          %{
            "method" => "GET",
            "url" => "http://#{example_host(pipeline)}/",
            "headers" => [],
            "body" => ""
          },
          if(private?, do: new_call(pipeline), else: %{})
        ),
      # A call never reaches the upstream: a call test has no upstream answer.
      "stubs" =>
        if(private?, do: [], else: [upstream_stub()]) ++
          (pipeline |> request_steps() |> Enum.map(&call_stub(&1, 0))),
      "store_seed" => [],
      "expectations" => empty_expectations(),
      "ignored_headers" => [],
      "ignored_header_sides" => %{},
      "ignored_paths" => [],
      "staleness" => %{}
    }
  end

  # A private pipeline's new test is a call test, a row for each parameter
  # a caller passes, holding its default when it has one.
  defp new_call(pipeline) do
    inputs =
      for parameter <- Declarations.input_parameters(Map.get(pipeline, :parameters) || []) do
        default = Map.get(parameter, "default", Map.get(parameter, :default))
        name = Map.get(parameter, "name", Map.get(parameter, :name))
        [to_string(name), if(default == nil, do: "", else: PreviewInputs.text(default))]
      end

    %{"kind" => "call", "inputs" => inputs, "context" => []}
  end

  @doc "A stored test (its stubs loaded) as a draft."
  @spec from_test(PipelineTest.t()) :: t()
  def from_test(%PipelineTest{} = test) do
    ignored = test.ignored_diff_patterns || %{}

    %{
      "name" => test.name,
      "enabled" => test.enabled,
      "labels" => Enum.map(test.labels || %{}, fn {key, value} -> [key, to_string(value)] end),
      "input" => draft_input(test.input || %{}),
      "input_body_cut" =>
        test.input_body_is_truncated == true &&
          cut((test.input || %{})["body"], test.input_body_size),
      "stubs" => test.stubs |> List.wrap() |> Enum.sort_by(&stub_order/1) |> Enum.map(&stub/1),
      "store_seed" => Enum.map(test.store_seed || [], &seed/1),
      "expectations" => test.expectations || empty_expectations(),
      "ignored_headers" => ignored_header_names(ignored),
      "ignored_header_sides" => ignored_header_sides(ignored),
      "ignored_paths" => ignored_paths(ignored),
      "staleness" => test.staleness || %{}
    }
  end

  @doc """
  A new test's draft from what `PipelineTestFromExchange.parts/3` takes from
  an exchange: its name, the request as the client sent it, and an answer
  for the upstream and each recorded call. It is `from_test/1` of the test
  those parts make, unsaved, with each answer new (no stored id). A binary
  answer comes as `binary` without its body, which a draft does not hold.
  """
  @spec from_exchange_parts(map()) :: t()
  def from_exchange_parts(%{name: name, input: input, stubs: stubs} = parts) do
    %PipelineTest{
      name: name,
      enabled: true,
      input: input,
      input_body_is_truncated: Map.get(parts, :input_body_is_truncated, false),
      input_body_size: Map.get(parts, :input_body_size),
      stubs: Enum.map(stubs, &struct(PipelineTestStub, &1))
    }
    |> from_test()
    |> Map.update!("stubs", fn drafts ->
      Enum.map(drafts, &Map.merge(&1, %{"key" => Ecto.UUID.generate(), "id" => nil}))
    end)
  end

  defp draft_input(input) do
    %{
      "method" => input["method"] || "GET",
      "url" => input["url"] || "",
      "headers" => pairs(input["headers"]),
      "body" => input["body"] || ""
    }
    |> Map.merge(draft_call(input))
  end

  # A call test's inputs and context as rows of texts, a value that is not
  # text as the text a preview shows it in (`PreviewInputs.text/1`), which
  # the call reads back by the parameter's type.
  defp draft_call(%{"kind" => "call"} = input),
    do: %{
      "kind" => "call",
      "inputs" => text_pairs(input["inputs"]),
      "context" => text_pairs(input["context"])
    }

  defp draft_call(_input), do: %{}

  defp text_pairs(%{} = map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> [to_string(k), PreviewInputs.text(v)] end)

  defp text_pairs(other), do: pairs(other)

  @doc "Whether `draft` is a call test's (`TestRun.call?/1`)."
  @spec call?(t()) :: boolean()
  defdelegate call?(draft), to: TestRun

  @doc """
  The cut mark of `body`, kept from a recorded body of `size` bytes (see
  the moduledoc), or nil when there is no body.
  """
  @spec cut(binary() | nil, non_neg_integer() | nil) :: map() | nil
  def cut(body, size) when is_binary(body),
    do: %{"size" => size || byte_size(body), "sha256" => digest(body)}

  def cut(_body, _size), do: nil

  @doc "Whether `body` is still the part `cut` marks."
  @spec still_cut?(map() | nil | false, binary() | nil) :: boolean()
  def still_cut?(%{"sha256" => sha}, body) when is_binary(body), do: digest(body) == sha
  def still_cut?(_cut, _body), do: false

  # Of the body as a textarea gives it back: a browser turns CRLF into LF,
  # and a form posting the answer's other fields (status, headers) posts the
  # body too, which must not read as an edit that drops the mark.
  defp digest(body) do
    normalized = body |> String.replace("\r\n", "\n") |> String.trim()
    :sha256 |> :crypto.hash(normalized) |> Base.encode16(case: :lower)
  end

  defp ignored_header_names(ignored) do
    for entry <- get_in(ignored, ["headers", "ignored"]) || [],
        name = ignored_header_name(entry),
        do: name
  end

  # The header rules that cover one side only (an every-run rule a save
  # added, `PipelineTests`), by name: request_header or response_header.
  defp ignored_header_sides(ignored) do
    for %{"name" => name, "type" => type} <- get_in(ignored, ["headers", "ignored"]) || [],
        is_binary(name) and type in ["request_header", "response_header"],
        into: %{},
        do: {name, type}
  end

  defp ignored_paths(ignored) do
    for %{"path" => path} <- get_in(ignored, ["body", "ignored_field_patterns"]) || [], do: path
  end

  @doc """
  The Request steps of `pipeline` and below, as `%{pipeline_id, step_id,
  method, url}`: the calls a test may answer, offered by the editor's Add
  call answer.
  """
  @spec request_steps(map()) :: [map()]
  def request_steps(pipeline) do
    for section <- @sections,
        step <- Node.steps_in(List.wrap(Map.get(pipeline, section))),
        step["plugin"] == "request" do
      settings = step["settings"] || %{}

      %{
        "pipeline_id" => to_string(Map.get(pipeline, :id)),
        "step_id" => step["id"],
        "method" => String.upcase(settings["method"] || "GET"),
        "url" => settings["url"] || ""
      }
    end
  end

  @doc "A new answer for a call `step` (`request_steps/1`'s) made for the `ordinal`th time."
  @spec call_stub(map(), non_neg_integer()) :: map()
  def call_stub(step, ordinal) do
    %{
      "key" => Ecto.UUID.generate(),
      "id" => nil,
      "kind" => "call",
      "pipeline_id" => step["pipeline_id"],
      "step_id" => step["step_id"],
      "ordinal" => ordinal,
      "method" => step["method"],
      "url" => step["url"],
      "status_code" => 200,
      "response_headers" => [["content-type", "application/json"]],
      "response_text_body" => "{}",
      "binary" => false
    }
  end

  @doc """
  The draft as an unsaved `PipelineTest` of `owner_id` (its stubs as
  `PipelineTestStub`s): what `PipelineTests.run/3` runs. `original` is the
  stored test the draft edits, whose recorded stubs a stub keeps what the
  editor does not show of (a binary answer, the request it recorded).
  """
  @spec to_test(t(), String.t(), PipelineTest.t() | nil) ::
          {:ok, PipelineTest.t()} | {:error, String.t()}
  def to_test(draft, owner_id, original \\ nil) do
    with {:ok, attrs} <- attrs(draft, original) do
      stubs = Enum.map(draft["stubs"] || [], &stub_struct(&1, original))

      {:ok,
       struct(
         PipelineTest,
         Map.merge(attrs, %{pipeline_id: owner_id, stubs: stubs, id: original && original.id})
       )}
    end
  end

  @doc """
  Saves the draft: a new test of `owner_id` when `original` is nil, else
  `original` updated (its stubs replaced), refused when the test changed
  since it was read (`original.updated_at`). A test needs a name and at
  least one expectation. `{:ok, test}` (stubs loaded) or `{:error,
  message}`, logged. A new test belongs to the request's draft
  `request_draft_id` names (`Pipelines.RequestDraft`), when one does.
  """
  @spec save(t(), String.t(), PipelineTest.t() | nil, term(), String.t(), String.t() | nil) ::
          {:ok, PipelineTest.t()} | {:error, String.t()}
  def save(draft, owner_id, original, actor, tenant_id, request_draft_id \\ nil) do
    opts = [actor: actor, tenant: tenant_id]

    with {:ok, attrs} <- attrs(draft, original),
         :ok <- savable(attrs) do
      stubs =
        Enum.map(draft["stubs"] || [], &{stored_stub(&1, original), stub_attrs(&1, original)})

      result =
        case original do
          nil -> create(attrs, {owner_id, request_draft_id}, stubs, opts)
          %PipelineTest{} -> update(original, attrs, stubs, opts)
        end

      case result do
        {:ok, test} ->
          {:ok, test}

        {:error, error} ->
          Logger.error(
            "Pipeline test #{(original && original.id) || "(new)"} of pipeline #{owner_id}: " <>
              "could not be saved: #{inspect(error)}"
          )

          {:error, message(error)}
      end
    else
      {:error, message} = refused ->
        Logger.warning("Pipeline test of pipeline #{owner_id}: not saved: #{message}")
        refused
    end
  end

  @doc """
  The assertions that belong to a step's node: those naming it
  (`Compare.step_assertion?/1`), at the top of the expectations, where the
  flow's sidebar writes them. For an Upstream, what went upstream
  (`upstream_assertions/1`) is checked by the whole-test assertions on the
  request sent.
  """
  @spec step_assertions(t(), String.t(), String.t()) :: [map()]
  def step_assertions(draft, pipeline_id, step_id) do
    draft["expectations"]
    |> top_assertions()
    |> Enum.filter(fn assertion ->
      Compare.step_assertion?(assertion) and assertion["pipeline_id"] == pipeline_id and
        assertion["step_id"] == step_id
    end)
  end

  @doc "The whole-test assertions on the request as it went upstream."
  @spec upstream_assertions(t()) :: [map()]
  def upstream_assertions(draft) do
    draft["expectations"] |> top_assertions() |> Enum.filter(&upstream_assertion?/1)
  end

  @doc "Whether `assertion` checks the request as it went upstream."
  @spec upstream_assertion?(map()) :: boolean()
  def upstream_assertion?(%{"type" => type}), do: type in @upstream_types
  def upstream_assertion?(_assertion), do: false

  @doc "The assertions at the top of the expectations."
  @spec top_assertions(map()) :: [map()]
  def top_assertions(%{} = group), do: List.wrap(group["assertions"])
  def top_assertions(_other), do: []

  @doc """
  A new assertion of `type` (`step_called`, `step_summary`, a spy's
  `step_input` or `step_output`)
  on the step `step` names (`%{"pipeline_id", "step_id", "upstream"}`, the
  last true for an Upstream), or of a type checking the request sent
  (`upstream_assertions/1`).
  """
  @spec new_assertion(String.t(), map()) :: map()
  def new_assertion(type, step) do
    base = %{"id" => Ecto.UUID.generate(), "type" => type, "enabled" => true}

    named =
      Map.merge(base, Map.take(step, ["pipeline_id", "step_id"]))

    case type do
      "step_called" ->
        called = Map.merge(named, %{"operator" => "exactly", "value" => 1})
        if step["upstream"], do: Map.put(called, "upstream", true), else: called

      spy when spy in ["step_input", "step_output"] ->
        Map.merge(named, %{
          "operator" => "equals",
          "side" => "response",
          "part" => "body",
          "path" => "",
          "header_name" => "",
          "value" => ""
        })

      "step_summary" ->
        Map.merge(named, %{"operator" => "equals", "field" => "", "value" => ""})

      "request_header" ->
        Map.merge(base, %{"operator" => "equals", "header_name" => "", "value" => ""})

      "request_body" ->
        Map.merge(base, %{"operator" => "contains", "value" => ""})

      _request_method_or_url ->
        Map.merge(base, %{"operator" => "equals", "value" => ""})
    end
  end

  @doc "The draft with `assertion` at the end of its expectations."
  @spec add_assertion(t(), map()) :: t()
  def add_assertion(draft, assertion) do
    update_top(draft, &(&1 ++ [assertion]))
  end

  @doc "The draft without the assertion `id`, at the top of its expectations."
  @spec remove_assertion(t(), String.t()) :: t()
  def remove_assertion(draft, id) do
    update_top(draft, fn assertions -> Enum.reject(assertions, &(&1["id"] == id)) end)
  end

  @doc "The draft with `fields` set on the assertion `id`."
  @spec put_assertion(t(), String.t(), map()) :: t()
  def put_assertion(draft, id, fields) do
    update_top(draft, fn assertions ->
      Enum.map(assertions, &if(&1["id"] == id, do: put_fields(&1, fields), else: &1))
    end)
  end

  defp put_fields(%{"type" => "step_called"} = assertion, fields) do
    case to_int(fields["value"]) do
      count when is_integer(count) and count >= 0 ->
        Map.merge(assertion, Map.put(fields, "value", count))

      _none_or_negative ->
        Map.merge(assertion, Map.delete(fields, "value"))
    end
  end

  # A spy's side and part are one choice in the sidebar. A body takes checks
  # the other parts do not, so a choice that cannot keep its check starts over.
  defp put_fields(assertion, %{"target" => target} = fields) do
    case String.split(target, ":", parts: 2) do
      [side, part] ->
        fields = fields |> Map.delete("target") |> Map.merge(%{"side" => side, "part" => part})
        operator = fields["operator"] || assertion["operator"]

        put_fields(
          assertion,
          if(operator in StepSpyAssertion.operators(part),
            do: fields,
            else: Map.put(fields, "operator", "equals")
          )
        )

      _malformed ->
        put_fields(assertion, Map.delete(fields, "target"))
    end
  end

  defp put_fields(assertion, fields), do: Map.merge(assertion, fields)

  defp update_top(draft, fun) do
    expectations = draft["expectations"] || empty_expectations()
    assertions = fun.(List.wrap(expectations["assertions"]))
    Map.put(draft, "expectations", Map.put(expectations, "assertions", assertions))
  end

  @doc "Whether the draft's expectations hold at least one assertion."
  @spec expectations?(t()) :: boolean()
  def expectations?(draft), do: assertion_count(draft["expectations"]) > 0

  @doc "How many assertions `group` holds, its subgroups' too."
  @spec assertion_count(term()) :: non_neg_integer()
  def assertion_count(%{} = group) do
    length(List.wrap(group["assertions"])) +
      (group["groups"] |> List.wrap() |> Enum.map(&assertion_count/1) |> Enum.sum())
  end

  def assertion_count(_other), do: 0

  # -- building ----------------------------------------------------------------

  defp attrs(draft, original) do
    with {:ok, seed} <- store_seed(draft["store_seed"] || []) do
      input = input(draft["input"] || %{})
      cut = draft["input_body_cut"]
      cut? = still_cut?(cut, input["body"])

      {:ok,
       %{
         name: String.trim(draft["name"] || ""),
         enabled: draft["enabled"] in [true, "true"],
         labels: labels(draft["labels"] || []),
         input: input,
         input_body_is_truncated: cut?,
         input_body_size: if(cut?, do: cut["size"]),
         input_digest: PipelineTestFromExchange.digest(input),
         expectations: draft["expectations"] || empty_expectations(),
         ignored_diff_patterns: ignored(draft, original && original.ignored_diff_patterns),
         staleness: staleness(draft, original),
         store_seed: seed
       }}
    end
  end

  # A draft from before the setting keeps the stored one.
  defp staleness(draft, original) do
    case Map.fetch(draft, "staleness") do
      {:ok, %{} = setting} -> setting
      _none -> (original && original.staleness) || %{}
    end
  end

  defp savable(%{name: ""}), do: {:error, "A test needs a name"}

  defp savable(%{expectations: expectations}) do
    if assertion_count(expectations) > 0,
      do: :ok,
      else: {:error, "Run the test and take its result as expectations before saving"}
  end

  defp input(input) do
    %{
      "method" => String.upcase(String.trim(input["method"] || "GET")),
      "url" => String.trim(input["url"] || ""),
      "headers" => to_map(input["headers"]),
      "body" => blank_to_nil(input["body"])
    }
    |> Map.merge(
      if TestRun.call?(%{input: input}),
        do: %{
          "kind" => "call",
          "inputs" => to_map(input["inputs"] || []),
          "context" => to_map(input["context"] || [])
        },
        else: %{}
    )
  end

  defp labels(pairs) do
    for [key, value] <- pairs, key = String.trim(key || ""), key != "", into: %{} do
      {key, String.trim(value || "")}
    end
  end

  # The ignore rules the editor shows (header names and body paths) put
  # into the stored ones: every other rule (a header pattern, ignore all, a
  # status code rule) stays, and an entry the draft keeps keeps what it had
  # (its reason, its change types). A one-sided header rule keeps its side
  # while the draft's `ignored_header_sides` names it; **Both sides** in
  # the editor drops it there, and the rule then covers both. A draft
  # without the key (made before it) keeps every side as stored.
  defp ignored(draft, stored) do
    stored = stored || %{}
    headers = clean_list(draft["ignored_headers"])
    paths = clean_list(draft["ignored_paths"])
    sides = draft["ignored_header_sides"]

    header_entries =
      Enum.map(headers, fn name ->
        case Enum.find(
               get_in(stored, ["headers", "ignored"]) || [],
               &(ignored_header_name(&1) == name)
             ) do
          nil -> ignored_header(name)
          entry -> keep_side(entry, name, sides)
        end
      end)

    path_entries =
      Enum.map(paths, fn path ->
        Enum.find(get_in(stored, ["body", "ignored_field_patterns"]) || [], &(&1["path"] == path)) ||
          %{"path" => path}
      end)

    stored
    |> put_rules("headers", "ignored", header_entries)
    |> put_rules("body", "ignored_field_patterns", path_entries)
  end

  defp put_rules(stored, section, key, entries) do
    rules = stored |> Map.get(section, %{}) |> Map.put(key, entries)
    rules = if entries == [], do: Map.delete(rules, key), else: rules

    if rules == %{}, do: Map.delete(stored, section), else: Map.put(stored, section, rules)
  end

  defp keep_side(%{"type" => _} = entry, name, %{} = sides) when not is_map_key(sides, name),
    do: Map.delete(entry, "type")

  defp keep_side(entry, _name, _sides), do: entry

  # A header ignore rule as `IgnoreRuleMatcher` and `PipelineTests` read
  # it: a map naming the header.
  defp ignored_header(name),
    do: %{"name" => name, "change_types" => ["added", "removed", "changed"]}

  defp ignored_header_name(%{"name" => name}) when is_binary(name), do: name
  defp ignored_header_name(name) when is_binary(name), do: name
  defp ignored_header_name(_other), do: nil

  defp store_seed(rows) do
    rows
    |> Enum.reject(&blank_seed_row?/1)
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case seed_entry(row) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      refused -> refused
    end
  end

  defp blank_seed_row?(row),
    do: String.trim(row["store"] || "") == "" and String.trim(row["key"] || "") == ""

  # A value is JSON, `null` written out included: an empty one is refused
  # rather than taken as null.
  defp seed_entry(row) do
    case Jason.decode(row["value"] || "") do
      {:ok, value} ->
        {:ok,
         %{
           "store" => String.trim(row["store"] || ""),
           "key" => String.trim(row["key"] || ""),
           "value" => value,
           "age_ms" => to_int(row["age_ms"]) || 0,
           "ttl_ms" => to_int(row["ttl_ms"])
         }}

      {:error, _invalid} ->
        {:error, "The seed value of #{row["store"]}/#{row["key"]} is not JSON"}
    end
  end

  # What the editor changes of a stub; the rest of a stored stub (the
  # request it recorded, a binary answer) stays.
  defp edited(stub) do
    base = %{
      kind: if(stub["kind"] == "call", do: :call, else: :upstream),
      status_code: to_int(stub["status_code"]) || 200,
      response_headers: to_map(stub["response_headers"])
    }

    base =
      if stub["kind"] == "call",
        do:
          Map.merge(base, %{
            pipeline_id: stub["pipeline_id"],
            step_id: stub["step_id"],
            ordinal: to_int(stub["ordinal"]) || 0,
            method: stub["method"],
            url: stub["url"]
          }),
        else: Map.merge(base, %{pipeline_id: nil, step_id: nil, ordinal: 0})

    if stub["binary"] in [true, "true"] do
      base
    else
      body = stub["response_text_body"] || ""
      cut? = still_cut?(stub["response_cut"], body)

      Map.merge(base, %{
        response_text_body: body,
        response_storage_type: :inline_text,
        response_body_size: if(cut?, do: stub["response_cut"]["size"], else: byte_size(body)),
        response_is_truncated: cut?,
        response_content_type: header(base.response_headers, "content-type")
      })
    end
  end

  defp stub_struct(stub, original) do
    stored = stored_stub(stub, original) || %PipelineTestStub{}
    struct(stored, edited(stub))
  end

  defp stub_attrs(stub, original) do
    kept =
      case stored_stub(stub, original) do
        nil ->
          %{}

        stored ->
          stored
          |> Map.from_struct()
          |> Map.take(stub_fields())
      end

    Map.merge(kept, edited(stub))
  end

  # What a stored stub is created from again: its create action's inputs
  # but the test it belongs to.
  defp stub_fields do
    PipelineTestStub
    |> Info.action(:create)
    |> Map.fetch!(:accept)
    |> List.delete(:pipeline_test_id)
  end

  defp stored_stub(%{"id" => id}, %PipelineTest{stubs: stubs})
       when is_binary(id) and is_list(stubs),
       do: Enum.find(stubs, &(to_string(&1.id) == id))

  defp stored_stub(_stub, _original), do: nil

  # -- saving ----------------------------------------------------------------

  defp create(attrs, {owner_id, request_draft_id}, stubs, opts) do
    attrs
    |> Map.merge(%{
      pipeline_id: owner_id,
      request_draft_id: request_draft_id,
      stubs: Enum.map(stubs, &elem(&1, 1))
    })
    |> PipelineTest.create(Keyword.put(opts, :load, [:stubs]))
  end

  # The fields and the stubs change together or not at all.
  defp update(original, attrs, stubs, opts) do
    Alternera.Repo.transaction(fn ->
      with {:ok, test} <- Ash.load(original, :stubs, opts),
           {:ok, updated} <-
             PipelineTest.update(
               test,
               attrs
               |> Map.drop([:input_digest])
               |> Map.put(:expected_updated_at, original.updated_at),
               opts
             ),
           :ok <- sync_stubs(updated, test.stubs, stubs, opts),
           {:ok, loaded} <- Ash.load(updated, :stubs, Keyword.put(opts, :reuse_values?, false)) do
        loaded
      else
        {:error, error} -> Alternera.Repo.rollback(error)
      end
    end)
  end

  # A stub the draft keeps is updated in place, and only when it changed:
  # its id stays, and with it what refers to it (a pending update found by
  # the staleness check, `TestUpdateCandidate`). What is written is what
  # the person changed from the stub as they opened it (`stored`, the
  # original's), onto the stub as read now (`old`): a field changed
  # meanwhile (Update the saved answer) and not in the editor stays. A stub
  # the draft dropped goes, a new one is created.
  defp sync_stubs(test, old, new, opts) do
    kept = for {%PipelineTestStub{id: id}, _attrs} <- new, into: MapSet.new(), do: id
    current = Map.new(old, &{&1.id, &1})

    with :ok <- each_ok(Enum.reject(old, &MapSet.member?(kept, &1.id)), &Ash.destroy(&1, opts)) do
      each_ok(new, fn
        {nil, attrs} ->
          Ash.create(PipelineTestStub, Map.put(attrs, :pipeline_test_id, test.id), opts)

        {stored, attrs} ->
          changed =
            for {key, value} <- attrs, Map.get(stored, key) != value, into: %{}, do: {key, value}

          edit_stub(Map.get(current, stored.id), changed, opts)
      end)
    end
  end

  defp edit_stub(_current, changed, _opts) when changed == %{}, do: :ok

  defp edit_stub(nil, _changed, _opts), do: {:error, "a stub of the test was removed meanwhile"}

  defp edit_stub(current, changed, opts),
    do: current |> Ash.Changeset.for_update(:edit, changed, opts) |> Ash.update(opts)

  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:ok, _done} -> {:cont, :ok}
        {:error, _error} = failed -> {:halt, failed}
      end
    end)
  end

  defp message(%Ash.Error.Invalid{} = error),
    do: "The test could not be saved: " <> Exception.message(error)

  defp message(error) when is_exception(error),
    do: "The test could not be saved: " <> Exception.message(error)

  defp message(error), do: "The test could not be saved: #{inspect(error)}"

  # -- reading ---------------------------------------------------------------

  defp stub(%PipelineTestStub{} = stub) do
    binary? = stub.response_storage_type not in [nil, :inline_text]

    %{
      "key" => to_string(stub.id),
      "id" => to_string(stub.id),
      "kind" => to_string(stub.kind),
      "pipeline_id" => stub.pipeline_id && to_string(stub.pipeline_id),
      "step_id" => stub.step_id,
      "ordinal" => stub.ordinal,
      "method" => stub.method,
      "url" => stub.url,
      "status_code" => stub.status_code,
      "response_headers" => pairs(stub.response_headers),
      "response_text_body" => if(binary?, do: nil, else: stub.response_text_body || ""),
      "response_cut" =>
        stub.response_is_truncated == true &&
          cut(stub.response_text_body || stub.response_binary_body, stub.response_body_size),
      "binary" => binary?
    }
  end

  defp stub_order(%PipelineTestStub{kind: :upstream}), do: {0, "", "", 0}

  defp stub_order(stub),
    do: {1, to_string(stub.pipeline_id), to_string(stub.step_id), stub.ordinal || 0}

  defp seed(entry) do
    %{
      "store" => entry["store"],
      "key" => entry["key"],
      "value" => Jason.encode!(entry["value"], pretty: true),
      "age_ms" => entry["age_ms"] || 0,
      "ttl_ms" => entry["ttl_ms"]
    }
  end

  @doc "A new answer of the upstream."
  @spec upstream_stub() :: map()
  def upstream_stub do
    %{
      "key" => Ecto.UUID.generate(),
      "id" => nil,
      "kind" => "upstream",
      "pipeline_id" => nil,
      "step_id" => nil,
      "ordinal" => 0,
      "method" => nil,
      "url" => nil,
      "status_code" => 200,
      "response_headers" => [["content-type", "application/json"]],
      "response_text_body" => "{}",
      "binary" => false
    }
  end

  defp empty_expectations,
    do: %{"combinator" => "and", "enabled" => true, "assertions" => [], "groups" => []}

  defp example_host(pipeline) do
    pipeline
    |> Map.get(:host_pattern)
    |> to_string()
    |> String.split(",")
    |> List.first()
    |> String.trim()
    |> String.replace("*.", "www.")
    |> String.replace("*", "example")
    |> case do
      "" -> "example.com"
      host -> host
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp pairs(nil), do: []

  defp pairs(%{} = map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> [to_string(k), to_string(v)] end)

  defp pairs(list) when is_list(list), do: list

  defp to_map(pairs) when is_list(pairs) do
    for [name, value] <- pairs, name = String.trim(name || ""), name != "", into: %{} do
      {name, value || ""}
    end
  end

  defp to_map(%{} = map), do: map
  defp to_map(_other), do: %{}

  defp header(headers, name) do
    Enum.find_value(headers, fn {key, value} -> if String.downcase(key) == name, do: value end)
  end

  defp clean_list(list),
    do: list |> List.wrap() |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp to_int(nil), do: nil
  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _other -> nil
    end
  end

  defp to_int(_other), do: nil
end
