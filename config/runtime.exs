import Config

if config_env() == :test do
  config :pi_dc_bridge, :config, nil
else
  argv = System.argv()

  case PiDcBridge.Config.load(argv, System.get_env()) do
    {:ok, cfg} ->
      config :pi_dc_bridge, :config, cfg

      log_file =
        System.get_env("LOG_FILE") ||
          if(config_env() == :prod, do: "bridge.log", else: nil)

      if log_file && log_file != "" do
        config :logger, :default_handler,
          config: PiDcBridge.Config.logger_handler_config(cfg, log_file)
      end

      config :logger, level: PiDcBridge.Config.log_level(cfg)

    {:error, message} ->
      raise "pi_dc_bridge configuration error: #{message}"
  end
end
