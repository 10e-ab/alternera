defmodule AlterneraProxy.Editing do
  @moduledoc """
  Live shared editing (feature 055): the working copies of documents being
  edited (`Editing.Draft`) and who is in them (`Editing.Client`).

  The reducer is `Editing.Document`; the per-document process is
  `Editing.Session`.
  """

  use Ash.Domain,
    validate_config_inclusion?: false

  resources do
    resource AlterneraProxy.Editing.Draft
    resource AlterneraProxy.Editing.Client
  end
end
