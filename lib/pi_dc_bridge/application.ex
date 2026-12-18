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
            [
              {PiDcBridge.DCClient, config: cfg, name: PiDcBridge.DCClient},
              {PiDcBridge.Router, config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.Router}
            ] ++
            if cfg.send_control_port > 0 do
              [
                {PiDcBridge.SendControl,
                 config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.SendControl}
              ]
            else
              []
            end

        Supervisor.start_link(children, strategy: :one_for_one, name: PiDcBridge.Supervisor)
    end
  end

  defp base_children do
    [
      {PiDcBridge.Telemetry, []},
      {Registry, keys: :unique, name: PiDcBridge.ChatRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: PiDcBridge.ChatSupervisor}
    ]
  end
end
