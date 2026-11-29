defmodule StandaloneOwner.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :standalone_owner,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [{:med_ex, "~> 0.5.0"}]
    ]

  def application, do: [extra_applications: [:logger, :crypto]]
end
