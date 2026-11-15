defmodule AlterneraProxy.Pipelines.Validations.BypassBodyLimit do
  @moduledoc """
  Refuses `over_limit: "bypass"` together with a `body_max_bytes` above the
  in-memory hold limit (`Defaults.in_memory_hold_max_bytes/0`, 16 MiB), or
  with a `body_max_bytes` of 0, which holds up to the instance's ceiling
  (`Proxy.HeldDiskBudget.body_max_bytes/0`), far above it.

  Bypassing sends on what was read of the body from memory, so a body the
  pipeline takes into the spool cannot be bypassed: it must refuse. Both
  values are read as they will be after the write, so an update that sets
  only one of the two is checked against the stored other one.
  """
  use Ash.Resource.Validation

  alias AlterneraProxy.Settings.Defaults

  @impl true
  def validate(changeset, _opts, _context) do
    limit = Defaults.in_memory_hold_max_bytes()

    with "bypass" <- Ash.Changeset.get_attribute(changeset, :over_limit),
         max when is_integer(max) and (max == 0 or max > limit) <-
           Ash.Changeset.get_attribute(changeset, :body_max_bytes) do
      {:error,
       field: :over_limit,
       message: "a body_max_bytes of 0 or above #{limit} bytes must refuse, not bypass"}
    else
      _ -> :ok
    end
  end
end
