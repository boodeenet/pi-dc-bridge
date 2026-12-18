import Config

config :logger, level: :info

if config_env() != :test do
  config :logger, :default_formatter,
    format: "$dateT$time [$level] $message\n",
    metadata: []
end
