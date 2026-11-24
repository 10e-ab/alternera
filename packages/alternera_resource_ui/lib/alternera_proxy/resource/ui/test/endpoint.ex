defmodule AlterneraProxy.Resource.UI.Test.Endpoint do
  @moduledoc """
  The endpoint a package's UI tests mount components under, with no proxy
  around. `AlterneraProxy.Resource.UI.Test.start!/0` configures and starts
  it.
  """

  use Phoenix.Endpoint, otp_app: :alternera_resource_ui
end
