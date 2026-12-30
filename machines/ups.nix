{ config, pkgs, currentSystemUser, ... }:

let
  graceSeconds = 120;

  schedCmd = pkgs.writeShellScript "upssched-cmd" ''
    [ "$1" = onbatt ] && exec ${pkgs.nut}/bin/upsmon -c fsd
  '';
in
{
  # Decrypted to /run/secrets at activation, readable by root only.
  sops = {
    defaultSopsFile = ../secrets/ups.enc.yaml;
    age.keyFile = "/home/${currentSystemUser}/.config/sops/age/keys.txt";
    age.sshKeyPaths = [ ];
    gnupg.sshKeyPaths = [ ];
    secrets.upsmon_password = { };
  };

  power.ups = {
    enable = true;
    mode = "standalone";

    ups.cyberpower = {
      driver = "usbhid-ups";
      port = "auto";
      directives = [
        "vendorid = 0764"
        # This brand counts in whole minutes. Outlets off 2 min after the command.
        # A positive ondelay turns them back on without mains, so -1 disables that timer.
        "offdelay = 120"
        "ondelay = -1"
      ];
    };

    users.upsmon = {
      passwordFile = config.sops.secrets.upsmon_password.path;
      upsmon = "primary";
    };

    upsmon = {
      monitor.cyberpower.user = "upsmon";
      settings = {
        # Through logind, so the kubelet can stop pods first.
        SHUTDOWNCMD = "${pkgs.systemd}/bin/systemctl poweroff -i";
        NOTIFYCMD = "${pkgs.nut}/bin/upssched";
        NOTIFYFLAG = [
          [ "ONBATT" "SYSLOG+EXEC" ]
          [ "ONLINE" "SYSLOG+EXEC" ]
        ];
      };
    };

    schedulerRules = "${pkgs.writeText "upssched.conf" ''
      CMDSCRIPT ${schedCmd}
      PIPEFN /run/upssched/upssched.pipe
      LOCKFN /run/upssched/upssched.lock
      AT ONBATT * START-TIMER onbatt ${toString graceSeconds}
      AT ONLINE * CANCEL-TIMER onbatt
    ''}";
  };

  # Prometheus in the cluster scrapes this. The firewall admits pods, not the LAN.
  # The exporter leaves out runtime and watts unless they are listed.
  services.prometheus.exporters.nut = {
    enable = true;
    nutVariables = [
      "battery.charge"
      "battery.runtime"
      "input.voltage"
      "ups.load"
      "ups.realpower"
      "ups.status"
    ];
  };

  systemd.tmpfiles.rules = [
    "d /run/upssched 0750 nutmon nutmon -"
  ];

  # Stop pods cleanly before k3s and ZFS go down.
  services.k3s.gracefulNodeShutdown = {
    enable = true;
    # Total. Normal pods get this minus the critical share, so 240s. Postgres may
    # wait 180s for clients to disconnect. Ends early once all pods have stopped.
    shutdownGracePeriod = "300s";
    shutdownGracePeriodCriticalPods = "60s";
  };
  services.logind.settings.Login.InhibitDelayMaxSec = 300;
}
