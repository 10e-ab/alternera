defmodule AlterneraProxy.DomainBoundary do
  @moduledoc """
  `use Boundary` for a module that is also an Ash domain.

  `use Boundary` and `use Ash.Domain` both keep their options in `@opts` and
  both read it from a `before_compile` hook, so in one module the last `use`
  wins and the other library reads foreign options: the boundary silently
  loses its `deps` and `exports`. Hooks run in the order they were registered,
  so this one puts the boundary's options back for Boundary's hook and Ash's
  back after it. It goes above `use Ash.Domain`, and takes `use Boundary`'s
  options.
  """

  defmacro __using__(opts) do
    quote do
      @before_compile {unquote(__MODULE__), :show_boundary_opts}
      use Boundary, unquote(opts)
      @boundary_opts @opts
      @before_compile {unquote(__MODULE__), :show_domain_opts}
    end
  end

  defmacro show_boundary_opts(_env) do
    quote do
      @domain_opts @opts
      @opts @boundary_opts
    end
  end

  defmacro show_domain_opts(_env) do
    quote do
      @opts @domain_opts
    end
  end
end
