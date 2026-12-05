defmodule AlterneraSparkFormatter.MixProject do
  use Mix.Project

  # A dependency rather than a module of the proxy so that `mix format`
  # loads it without compiling the project: a formatter plugin defined in
  # the project makes `mix format` compile it first, which fails on the
  # very code a developer is about to format.
  def project do
    [
      app: :alternera_spark_formatter,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: []
    ]
  end

  def application, do: []
end
