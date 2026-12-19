defmodule PiDcBridge.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    case Application.get_env(:pi_dc_bridge, :config) do
      nil ->
        Supervisor.start_link(base_children(),
          strategy: :one_for_one,
          name: PiDcBridge.Supervisor
        )

      cfg ->
        children =
          base_children() ++
            metrics_children(cfg) ++
            [
              {PiDcBridge.DCClient, config: cfg, name: PiDcBridge.DCClient},
              {PiDcBridge.Router, config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.Router}
            ] ++
            send_control_children(cfg)

        Supervisor.start_link(children, strategy: :one_for_one, name: PiDcBridge.Supervisor)
    end
  end

  defp metrics_children(cfg) do
    port = Map.get(cfg, :metrics_port, 0)

    if is_integer(port) and port > 0 do
      [{PiDcBridge.Metrics, config: cfg, name: PiDcBridge.Metrics}]
    else
      []
    end
  end

  defp send_control_children(cfg) do
    if cfg.send_control_port > 0 do
      [
        {PiDcBridge.SendControl,
         config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.SendControl}
      ]
    else
      []
    end
  end

  defp base_children do
    [
      {PiDcBridge.Telemetry, []},
      {PiDcBridge.Inbox, name: PiDcBridge.Inbox},
      {Registry, keys: :unique, name: PiDcBridge.ChatRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: PiDcBridge.ChatSupervisor}
    ]
  end
end
