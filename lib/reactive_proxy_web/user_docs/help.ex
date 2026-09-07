defmodule ReactiveProxyWeb.UserDocs.Help do
  @moduledoc """
  Contextual-help topics: the places in the UI that link into the user guide.

  A topic is an atom that resolves to a page (and optionally a heading) of
  `ReactiveProxyWeb.UserDocs`. Templates reference the topic, never the
  slug or anchor, through `ReactiveProxyWeb.Components.HelpLink`:

      <.help_link topic={:masking} />

  Every topic is checked while this module compiles: a slug that matches no
  page, or an anchor that matches no `h2`/`h3` of that page, fails the build.
  Renaming a heading in `docs/user/` therefore breaks here, at compile time,
  instead of producing a link that scrolls nowhere.
  """

  alias ReactiveProxyWeb.UserDocs

  # topic => {page slug, heading id | nil}
  @topics %{
    exchange_filters: {"recording", "filtering-exchanges"},
    masking: {"recording", "masking"},
    redaction: {"recording", "redaction"},
    retention: {"recording", "retention"},
    rules: {"writing-rules", nil}
  }

  for {topic, {slug, anchor}} <- @topics do
    page =
      case UserDocs.fetch(slug) do
        {:ok, page} ->
          page

        :error ->
          raise ArgumentError, "help topic #{inspect(topic)}: no docs page #{inspect(slug)}"
      end

    if anchor && not Enum.any?(page.toc, fn {_level, id, _text} -> id == anchor end) do
      raise ArgumentError,
            "help topic #{inspect(topic)}: docs page #{inspect(slug)} has no heading " <>
              "#{inspect(anchor)} (has: #{inspect(Enum.map(page.toc, &elem(&1, 1)))})"
    end
  end

  @doc "Every registered topic."
  @spec topics() :: [atom()]
  def topics, do: Map.keys(@topics)

  @doc "The in-app path a topic links to, e.g. `/docs/recording#masking`."
  @spec path(atom()) :: String.t()
  def path(topic) do
    case Map.fetch!(@topics, topic) do
      {slug, nil} -> "/docs/#{slug}"
      {slug, anchor} -> "/docs/#{slug}##{anchor}"
    end
  end

  @doc "The heading (or page title) a topic points at, for link titles."
  @spec title(atom()) :: String.t()
  def title(topic) do
    {slug, anchor} = Map.fetch!(@topics, topic)
    {:ok, page} = UserDocs.fetch(slug)

    case anchor && Enum.find(page.toc, fn {_level, id, _text} -> id == anchor end) do
      {_level, _id, text} -> text
      _ -> page.title
    end
  end
end
