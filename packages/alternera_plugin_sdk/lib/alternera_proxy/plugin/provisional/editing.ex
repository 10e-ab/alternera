defmodule AlterneraProxy.Plugin.Provisional.Editing do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  What a plugin tells the pipeline editor about its steps, beyond its own step
  editor. Every callback is optional. A plugin that exports none starts with
  empty settings, has no starter, and its steps get the editor's plain treatment.
  """

  @typedoc "The side of the exchange a step works on."
  @type side :: :request | :response

  @typedoc """
  A step's starter: `:settings`, string keys, are merged into the step's
  settings, and `:source` is the text they hold, which the step editor gets back
  as its `starter` prop, to tell a generated source from an edited one.
  """
  @type starter :: %{required(:settings) => map(), required(:source) => String.t()}

  @doc "The settings a step of this plugin starts with when added on `side`."
  @callback initial_settings(side()) :: map()

  @doc """
  The starter of a step on `side` whose input is `body`, or `:error` when there
  is nothing to build one from. `mode` is what the plugin's own editor passed to
  `AlterneraProxy.Plugin.Editor.request_step_input/3`, `:full_body` for a step
  just added.

  A plugin that exports this has its step's input offered to its editor (the
  `step_input?` prop), and a step just added gets its starter in place of the
  initial settings when there is a body.
  """
  @callback starter(body :: binary() | nil, side(), mode :: atom()) :: {:ok, starter()} | :error

  @doc """
  Whether the plugin's step editor draws a Configuration toggle
  (`AlterneraProxy.Plugin.Editor.section_toggle/1`), so that a section's ⋮ menu
  offers to fold it.
  """
  @callback configuration_toggle?() :: boolean()

  @doc """
  Whether a step chooses between streaming and holding its body. The pipeline
  editor then always cues which it does, even on a side that nothing streams.
  """
  @callback chooses_streaming?() :: boolean()

  @optional_callbacks initial_settings: 1,
                      starter: 3,
                      configuration_toggle?: 0,
                      chooses_streaming?: 0
end
