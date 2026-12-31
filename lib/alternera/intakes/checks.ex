defmodule Alternera.Intakes.Checks do
  @moduledoc """
  What is looked at before a request is approved: the sections its builder
  is asked to check (`asked_sections/2`), whether the one who asked also
  builds it (`same_person?/2`), and the checklist (`checklist/3`) with
  where each open line is settled (`check_target/3`).

  The request's page draws it (`AlterneraWeb.RequestLive.Builder`), and
  the request's steps go by it (`Intakes.Steps`).
  """

  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Submissions

  @typedoc """
  What is read beside the request: `spec_marks` (`%{spec:, changes:}`, the
  spec it names and what its landscape changes there), `counts`
  (`%{documents:}`) and `requester_builds` (`requester_builds?/4`).
  """
  @type context :: map()

  @sections [
    {"request", "The request"},
    {"systems", "Landscape"},
    {"features", "Features"},
    {"technical", "Technical details"},
    # The key stays "files": saved checks are stored under it.
    {"files", "Documents and examples"}
  ]

  @doc "Every section a check can ask about, `{key, title}`, in the page's order."
  @spec sections() :: [{String.t(), String.t()}]
  def sections, do: @sections

  @doc """
  The sections Check request asks the builder about, `{key, title}`: those the
  request says something in.

  None when the requester builds it themselves (`same_person?/2`): nobody
  checks their own words. Otherwise:

    * `"request"`: always;
    * `"systems"` (Landscape): for a request that names a spec, when its
      landscape differs from the spec's (a system, flow or data row it
      adds, changes or removes there: `SpecMarks.read/1`, the comparison
      behind Landscape's own summary line), and also when that
      comparison could not be read; without a spec, when it has any
      system, flow or data row;
    * `"features"`: when it changes any scenario;
    * `"technical"`: when any field of Technical details has an answer;
    * `"files"`: when it has any document.
  """
  @spec asked_sections(map(), context()) :: [{String.t(), String.t()}]
  def asked_sections(request, context) do
    if same_person?(request, context),
      do: [],
      else: Enum.filter(@sections, fn {key, _title} -> asked?(key, request, context) end)
  end

  @doc """
  Whether the one who asked for the request also builds it. Then nobody
  checks anybody's words: Check request has no sections, and what was
  built needs no confirmation.

  It is read from the request, so everyone who opens it sees the same:
  its builder is its requester; or, while it has no builder, the
  requester is the only one who moved it on (approved it, started it,
  built it); or, while nobody moved it on yet, the requester is someone
  who builds (`context.requester_builds`, `requester_builds?/4`). A draft
  is nobody's to build yet.
  """
  @spec same_person?(map(), context()) :: boolean()
  def same_person?(%{requester_id: requester} = request, context) when is_binary(requester) do
    case request.assignee_id do
      nil -> unassigned_same?(request, requester, context)
      assignee -> assignee == requester
    end
  end

  def same_person?(_request, _context), do: false

  @doc """
  Whether the request's requester is someone who builds: the reader's own
  answer (`can_build`) when the reader asked for it, else the requester's
  role among the tenant's `members` (`Submissions.members/1`): a tenant
  admin or a developer.
  """
  @spec requester_builds?(map(), map() | nil, boolean(), [map()]) :: boolean()
  def requester_builds?(%{requester_id: id}, %{id: id}, can_build, _members) when is_binary(id),
    do: can_build

  def requester_builds?(%{requester_id: id}, _user, _can_build, members),
    do: Enum.any?(members, &(&1.id == id and &1.role in [:tenant_admin, :developer]))

  @doc "Whether an event is the word that what was built does not work, which builds nothing."
  @spec sent_back?(map()) :: boolean()
  def sent_back?(%{details: %{"sent_back" => _build}}), do: true
  def sent_back?(_event), do: false

  defp unassigned_same?(%{status: :draft}, _requester, _context), do: false

  defp unassigned_same?(request, requester, context) do
    movers =
      for %{kind: :status, to_status: to, actor_id: actor} = event <-
            List.wrap(Map.get(request, :events)),
          to in [:approved, :in_progress, :built],
          is_binary(actor),
          not sent_back?(event),
          do: actor

    case movers do
      [] ->
        Map.get(context, :requester_builds, false)

      movers ->
        Enum.all?(movers, &(&1 == requester))
    end
  end

  defp asked?("request", _request, _context), do: true

  defp asked?("systems", request, context) do
    case Map.get(context, :spec_marks) do
      %{spec: %{}, changes: %{} = changes} ->
        Enum.any?([:systems, :flows, :data_rows], &(Map.get(changes, &1, []) != []))

      %{spec: %{}} ->
        true

      _no_spec ->
        Enum.any?([request.systems, request.flows, request.data_rows], &(List.wrap(&1) != []))
    end
  end

  defp asked?("features", request, _context), do: List.wrap(request.scenario_changes) != []

  defp asked?("technical", request, _context),
    do: Enum.any?(tab_fields(request, "technical"), &(not empty_answer?(request, &1)))

  defp asked?("files", _request, context), do: documents(context) > 0

  @doc "Whether the request has no answer to `field`."
  def empty_answer?(request, field),
    do: Map.get(request.answers || %{}, field["key"]) in [nil, "", []]

  defp documents(context), do: context |> Map.get(:counts, %{}) |> Map.get(:documents, 0)

  @doc "A section's check: `%{\"state\" => …}` or nil."
  def section_check(request, key), do: Map.get(request.section_checks || %{}, key)

  @doc "How many of the sections `asked` (`asked_sections/2`) are checked."
  def checked_count(request, asked), do: Enum.count(asked, &checked?(request, elem(&1, 0)))

  defp checked?(request, key), do: match?(%{"state" => "checked"}, section_check(request, key))

  @doc "Whether a question on the section waits for an answer."
  def waiting?(request, key), do: match?(%{"state" => "asked"}, section_check(request, key))

  @doc """
  The checklist, `[{id, ok?, text}]`; `asked` is `asked_sections/2`. A
  question waiting on any section counts, asked about or not. With no
  section asked about (the requester builds it themselves) it has neither
  the sections line nor the questions line. The estimate is optional and
  has a line only when the requester asked for one before the build
  (`estimate_wanted`, and someone else builds it): that it is accepted as
  it stands.
  """
  def checklist(request, asks, asked) do
    check_lines(request, asked) ++
      [{"flows", request.flows != [], "Flows written down"}] ++
      estimate_lines(request, asked) ++
      for ask <- asks do
        {"yes-#{ask.system_id}", ask.yes != nil, "#{ask.decider} has said yes for #{ask.system}"}
      end
  end

  defp estimate_lines(%{estimate_wanted: true} = request, [_ | _]) do
    name = person_name(Map.get(request, :requester), "the requester")
    [{"estimate", Submissions.estimate_accepted(request) != nil, "Estimate accepted by #{name}"}]
  end

  defp estimate_lines(_request, _asked), do: []

  defp check_lines(_request, []), do: []

  defp check_lines(request, asked) do
    checked = checked_count(request, asked)
    of = length(asked)

    [
      {"sections", checked == of,
       cond do
         checked < of -> "#{checked} of #{of} sections checked"
         of == 1 -> "The section is checked"
         true -> "All sections checked"
       end},
      {"questions", waiting_section(request) == nil, "No question waiting for an answer"}
    ]
  end

  defp waiting_section(request), do: Enum.find(@sections, &waiting?(request, elem(&1, 0)))

  @doc """
  Where a checklist line that does not hold yet is settled, `{tab, dom_id}`
  (`tab` nil: the line's own card, on any tab): the first section asked
  about (`asked`) and not checked, the first one with a question waiting,
  the flows on Landscape, an estimate asked for and not given yet on
  Plan, or a system's missing yes.
  """
  def check_target("sections", request, asked) do
    case Enum.find(asked, &(not checked?(request, elem(&1, 0)))) do
      {key, _} -> {"check", "check-#{key}"}
      nil -> nil
    end
  end

  def check_target("questions", request, _asked) do
    case waiting_section(request) do
      {key, _} -> {"check", "check-#{key}"}
      nil -> nil
    end
  end

  def check_target("flows", _request, _asked), do: {"systems", "request-flows"}

  # An estimate the requester asked for: given on Plan; once given, it
  # waits for the requester, and the builder has nowhere to go.
  def check_target("estimate", request, _asked) do
    if Estimate.given?(request.estimate), do: nil, else: {"plan", "estimate-until"}
  end

  def check_target("yes-" <> system_id, _request, _asked), do: {nil, "owner-#{system_id}"}
  def check_target(_id, _request, _asked), do: nil

  @doc "Whether every line of the checklist holds: Approve waits for it."
  def ready?(request, asks, asked),
    do: Enum.all?(checklist(request, asks, asked), fn {_id, ok, _text} -> ok end)

  @doc "The required fields shown now and not answered, in order."
  @spec missing(map()) :: [map()]
  def missing(request) do
    for field <- shown(request), field["required"], empty_answer?(request, field), do: field
  end

  defp tab_fields(request, tab), do: Enum.filter(shown(request), &(Form.tab(&1) == tab))

  defp shown(%{intake_type_version: %{fields: fields}} = request) when is_list(fields),
    do: Enum.filter(fields, &Form.visible?(&1, request.answers))

  defp shown(_request), do: []

  defp person_name(nil, nobody), do: nobody
  defp person_name(user, _nobody), do: Submissions.user_name(user)
end
