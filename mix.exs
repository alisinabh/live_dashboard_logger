defmodule LiveDashboardLogger.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/alisinabh/live_dashboard_logger"

  def project do
    [
      app: :live_dashboard_logger,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      source_url: @source_url,
      deps: deps(),
      aliases: aliases(),
      docs: docs(),
      package: package()
    ]
  end

  def application do
    [
      mod: {LiveDashboardLogger.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Colocated hooks, which the page uses, need Phoenix 1.8.
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_live_dashboard, live_dashboard_requirement()},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false},
      {:bandit, "~> 1.0", only: :dev},
      {:jason, "~> 1.0", only: [:dev, :test]},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end

  # CI sets LIVE_DASHBOARD_REQUIREMENT to test against each supported
  # Live Dashboard series. It is never set when publishing.
  defp live_dashboard_requirement do
    System.get_env("LIVE_DASHBOARD_REQUIREMENT") || "~> 0.8.6 or ~> 0.9"
  end

  defp aliases do
    [
      dev: "run --no-halt dev.exs"
    ]
  end

  def package do
    [
      description: "Real-time log viewing for Phoenix Live Dashboard",
      files: ["lib", "mix.exs", "README.md", "CHANGELOG.md", "LICENSE.md"],
      maintainers: ["Alisina Bahadori"],
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: [
        "README.md": [title: "Getting Started"],
        "CHANGELOG.md": [title: "Changelog"],
        "LICENSE.md": [title: "License"]
      ],
      source_url: @source_url,
      source_ref: "v#{@version}",
      assets: %{"assets" => "assets"}
    ]
  end
end
