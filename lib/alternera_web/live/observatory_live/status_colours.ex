defmodule AlterneraWeb.ObservatoryLive.StatusColours do
  @moduledoc """
  The colours the Observatory gives a run's or a case's outcome, in one
  place: the run list, the run page, a conformance report and Compare used
  to pick their own, and disagreed (sky and amber in one, green and red in
  another).

  The set is safe for red-green colour blindness: a pass is sky blue and a
  failure orange, the pair that stays apart for every common colour-vision
  deficiency, and an error a reddish purple (fuchsia) that differs from
  both by hue and lightness. Every pill still says its outcome in words, so
  no reading depends on colour alone. A regression is coloured as a
  failure and a fix as a pass.

  Values are `alternera-pill-<colour>` classes (`assets/css/app.css`) for a pill,
  or plain text colour utilities for a word in running text.
  """

  @doc "The pill colour class of a run's or a case's status."
  @spec status_pill(atom()) :: String.t()
  def status_pill(status) when status in [:passed, :pass], do: "alternera-pill-sky"
  def status_pill(status) when status in [:failed, :fail], do: "alternera-pill-orange"
  def status_pill(:error), do: "alternera-pill-fuchsia"
  def status_pill(:running), do: "alternera-pill-yellow"
  def status_pill(_pending_skip_or_cancelled), do: "alternera-pill-gray"

  @doc "The pill colour class of how a case changed between two runs."
  @spec change_pill(atom()) :: String.t()
  def change_pill(:regression), do: status_pill(:failed)
  def change_pill(:fixed), do: status_pill(:passed)
  def change_pill(:changed), do: "alternera-pill-yellow"
  def change_pill(:added), do: "alternera-pill-purple"
  def change_pill(_removed_or_unchanged), do: "alternera-pill-gray"

  @doc "A faint row tint for a regressed or fixed case, else none."
  @spec change_row(atom()) :: String.t()
  def change_row(:regression), do: "bg-orange-50/50 dark:bg-orange-900/10"
  def change_row(:fixed), do: "bg-sky-50/50 dark:bg-sky-900/10"
  def change_row(_), do: ""

  @doc "The text colour of a word saying a metric got worse or better."
  @spec direction_text(atom()) :: String.t()
  def direction_text(:improved), do: "text-sky-600 dark:text-sky-400"
  def direction_text(:regressed), do: "text-orange-600 dark:text-orange-400"
  def direction_text(_), do: "text-gray-500"

  @doc "The text colour of a word saying that something could not run at all."
  @spec error_text() :: String.t()
  def error_text, do: "text-fuchsia-600 dark:text-fuchsia-400"

  @doc "The heading and item text colours of a list of failing or fixed cases."
  @spec list_text(:failing | :fixed) :: {String.t(), String.t()}
  def list_text(:failing),
    do: {"text-orange-600 dark:text-orange-400", "text-orange-700 dark:text-orange-300"}

  def list_text(:fixed),
    do: {"text-sky-600 dark:text-sky-400", "text-sky-700 dark:text-sky-300"}
end
