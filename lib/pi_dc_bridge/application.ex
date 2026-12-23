defmodule PiDcBridge.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    case Application.get_env(:pi_dc_bridge, :config) do
      nil ->
        Supervisor.start_link(base_children(nil),
          strategy: :one_for_one,
          name: PiDcBridge.Supervisor
        )

      cfg ->
        children =
          base_children(cfg) ++
            metrics_children(cfg) ++
            [
              {PiDcBridge.DCClient, config: cfg, name: PiDcBridge.DCClient},
              {PiDcBridge.Bootstrap,
               config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.Bootstrap},
              {PiDcBridge.Router, config: cfg, dc: PiDcBridge.DCClient, name: PiDcBridge.Router},
              {PiDcBridge.ProvisionedGroups,
               config: cfg,
               dc: PiDcBridge.DCClient,
               inbox: PiDcBridge.Inbox,
               name: PiDcBridge.ProvisionedGroups}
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
         config: cfg,
         dc: PiDcBridge.DCClient,
         provisioned_groups: PiDcBridge.ProvisionedGroups,
         name: PiDcBridge.SendControl}
      ]
    else
      []
    end
  end

  defp base_children(cfg) do
    inbox_opts =
      case cfg do
        nil ->
          [name: PiDcBridge.Inbox]

        cfg ->
          [
            name: PiDcBridge.Inbox,
            storage_path: Path.join(cfg.data_dir, "external_registrations.json")
          ]
      end

    [
      {PiDcBridge.Telemetry, []},
      {PiDcBridge.Inbox, inbox_opts},
      {Registry, keys: :unique, name: PiDcBridge.ChatRegistry},
      {DynamicSupervisor, strategy: :one_for_one, name: PiDcBridge.ChatSupervisor}
    ]
  end
end
