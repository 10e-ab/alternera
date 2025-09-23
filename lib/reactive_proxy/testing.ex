defmodule ReactiveProxy.Testing do
  @moduledoc """
  Domain for testing functionality including mocks and assertions.
  """

  use Ash.Domain

  resources do
    resource ReactiveProxy.Testing.Test
    resource ReactiveProxy.Testing.TestExecution
  end
end
