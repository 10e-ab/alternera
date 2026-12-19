defmodule Alternera.Intakes.Readiness do
  @moduledoc """
  What a request's review must show before it is approved (plan 072): all
  four sections checked, no question waiting for an answer, flows written
  down and an estimate set. The owners' yes is the other condition
  (`Intakes.Owners`).

  The request page lists these lines under "Before you approve"
  (`RequestLive.Builder.checklist/2`), and the move to approved refuses
  while one is missing (`Validations.Reviewed`), so a client approving
  over MCP or the API meets the same rule as the page.
  """

  @sections ["request", "systems", "technical", "files"]

  @doc "The review's sections, by key."
  @spec sections() :: [String.t()]
  def sections, do: @sections

  @doc "How many of the four sections are checked."
  @spec checked_count(map()) :: non_neg_integer()
  def checked_count(request),
    do: Enum.count(@sections, &match?(%{"state" => "checked"}, review(request, &1)))

  @doc "The review lines, `[{id, ok?, text}]`, in the page's order."
  @spec lines(map()) :: [{String.t(), boolean(), String.t()}]
  def lines(request) do
    checked = checked_count(request)
    asked = Enum.any?(@sections, &match?(%{"state" => "asked"}, review(request, &1)))

    [
      {"sections", checked == length(@sections),
       if(checked == length(@sections),
         do: "All four sections checked",
         else: "#{checked} of 4 sections checked"
       )},
      {"questions", not asked and request.status != :needs_information,
       "No question waiting for an answer"},
      {"flows", (request.flows || []) != [], "Flows written down"},
      {"estimate", is_integer((request.estimate || %{})["agent"]), "Estimate set"}
    ]
  end

  @doc "`:ok`, or `{:error, sentence}` naming what the review still lacks."
  @spec reviewed(map()) :: :ok | {:error, String.t()}
  def reviewed(request) do
    case for({_id, false, text} <- lines(request), do: text) do
      [] -> :ok
      missing -> {:error, "Before it is approved: " <> Enum.join(missing, "; ")}
    end
  end

  defp review(request, key), do: Map.get(request.review || %{}, key)
end
