# Helios: desktop that also runs a single-node k3s cluster.
{ config, lib, pkgs, currentSystemName, currentSystemUser, ... }:

{
  imports = [
    ./hardware/helios.nix
    ./ups.nix
  ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking.hostName = currentSystemName;
  networking.networkmanager.enable = true;
  networking.firewall.enable = true;

  # Nothing is published to the internet. Public HTTP(S) arrives
  # through a Cloudflare Tunnel (outbound).
  # Only the SSH port is filtered here. k3s DNATs 53, 80, 443 and 1883
  # (Blocky, Traefik, MQTT) and its NodePorts in nat PREROUTING. The
  # packets are forwarded to pods and never reach this INPUT chain, so
  # these rules do not limit those ports to the LAN.
  # Pods also use these ports: Blocky maps the *.luisbeu.de names to
  # the node's LAN address.
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -s 192.168.1.0/24 -p tcp -m multiport --dports 22,53,80,443,1883 -j nixos-fw-accept
    iptables -A nixos-fw -s 192.168.1.0/24 -p udp --dport 53 -j nixos-fw-accept
  '';
  networking.firewall.extraStopCommands = ''
    iptables -D nixos-fw -s 192.168.1.0/24 -p tcp -m multiport --dports 22,53,80,443,1883 -j nixos-fw-accept || true
    iptables -D nixos-fw -s 192.168.1.0/24 -p udp --dport 53 -j nixos-fw-accept || true
  '';
  networking.firewall.trustedInterfaces = [
    "cni+"
    "flannel.1"
  ];

  time.timeZone = "Europe/Berlin";
  i18n.defaultLocale = "en_US.UTF-8";

  # English UI, German formats (dates, currency, paper).
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "de_DE.UTF-8";
    LC_IDENTIFICATION = "de_DE.UTF-8";
    LC_MEASUREMENT = "de_DE.UTF-8";
    LC_MONETARY = "de_DE.UTF-8";
    LC_NAME = "de_DE.UTF-8";
    LC_NUMERIC = "de_DE.UTF-8";
    LC_PAPER = "de_DE.UTF-8";
    LC_TELEPHONE = "de_DE.UTF-8";
    LC_TIME = "de_DE.UTF-8";
  };

  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;
  programs.firefox.enable = true;

  # Always-on host: ignore sleep and the lid switch.
  systemd.sleep.settings.Sleep = {
    AllowSuspend = "no";
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };

  services.logind.settings.Login = {
    HandleSuspendKey = "ignore";
    HandleHibernateKey = "ignore";
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };

  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.graphics.enable = true;

  # Open NVIDIA kernel module, required for container GPU access.
  hardware.nvidia = {
    open = true;
    modesetting.enable = true;
  };

  hardware.nvidia-container-toolkit.enable = true;

  # Prometheus in the cluster scrapes these. The firewall admits pods, not the LAN.
  services.prometheus.exporters = {
    smartctl = {
      enable = true;
      maxInterval = "5m";
    };
    nvidia-gpu.enable = true;
  };

  # CDI spec for the Zigbee coordinator. The generic CDI plugin in the
  # cluster advertises it, so Zigbee2MQTT gets the stick without a
  # privileged pod. CDI needs the device node itself, not the by-id
  # symlink, and the tty number can change on replug. So udev writes
  # the spec with the current node whenever the ConBee appears, into
  # the runtime CDI directory containerd already watches.
  services.udev.extraRules =
    let
      template = pkgs.writeText "zigbee-cdi.json" (builtins.toJSON {
        cdiVersion = "0.5.0";
        kind = "luisbeu.de/zigbee";
        devices = [
          {
            name = "conbee";
            containerEdits.deviceNodes = [
              {
                path = "/dev/zigbee";
                hostPath = "@devnode@";
                permissions = "rw";
                # 0660 for the dialout group, which the pod joins.
                fileMode = 432;
                gid = 27;
              }
            ];
          }
        ];
      });
      # Written beside the spec and renamed, so containerd never reads a
      # half-written file. The dot name is not a spec extension.
      writeSpec = pkgs.writeShellScript "zigbee-cdi-spec" ''
        set -eu
        ${pkgs.coreutils}/bin/mkdir -p /run/cdi
        ${pkgs.gnused}/bin/sed "s|@devnode@|$1|" ${template} > /run/cdi/.zigbee.json.tmp
        ${pkgs.coreutils}/bin/chmod 0444 /run/cdi/.zigbee.json.tmp
        ${pkgs.coreutils}/bin/mv /run/cdi/.zigbee.json.tmp /run/cdi/zigbee.json
      '';
    in
    ''
      ACTION=="add", SUBSYSTEM=="tty", ENV{ID_VENDOR_ID}=="1cf1", ENV{ID_SERIAL_SHORT}=="DE2491368", RUN+="${writeSpec} $devnode"
    '';

  programs.coolercontrol.enable = true;

  # Sensors and fan headers.
  # nct6775 drives the board's Super I/O fan headers (an NCT6799 here).
  # drivetemp shows the SATA disk temperatures as hwmon sensors.
  boot.kernelModules = [ "nct6775" "drivetemp" ];

  # Data pool "mnemosyne": raidz2
  # over the four 18 TB disks, so any two can fail. Created once by hand
  # (README, "Data pool"). NixOS imports it at boot and ZFS mounts its
  # datasets. mnemosyne/k8s at /mnemosyne/k8s backs the `raid`
  # StorageClass in the helios repo.
  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.extraPools = [ "mnemosyne" ];
  # Root is ext4. Never force-import a pool another host may hold.
  boot.zfs.forceImportRoot = false;
  # ZFS will not import a pool last used under another host ID. From
  # /etc/machine-id. Keep it across reinstalls.
  networking.hostId = "47c9833a";
  # Cap the read cache (ARC) at 12 GiB, so k3s and Ollama keep their RAM.
  boot.kernelParams = [ "zfs.zfs_arc_max=12884901888" ];
  # Reads every block monthly and repairs bad ones from parity.
  services.zfs.autoScrub.enable = true;

  # CDI so containers can see the GPU.
  virtualisation.docker = {
    enable = true;
    daemon.settings.features.cdi = true;
  };

  # Single-node cluster. 644 so the logged-in user can read the kubeconfig.
  services.k3s = {
    enable = true;
    role = "server";
    extraFlags = [ "--write-kubeconfig-mode=644" ];
  };

  # Volumes on /mnemosyne/k8s are host paths. Start after ZFS has mounted
  # them, or a pod would get a fresh empty directory on the root disk.
  systemd.services.k3s = {
    wants = [ "zfs-mount.service" ];
    after = [ "zfs-mount.service" ];
  };

  # Lets VS Code Remote-SSH work: patches the downloaded server for NixOS.
  services.vscode-server.enable = true;

  # Runs prebuilt generic-Linux binaries, such as the claude binary bundled
  # with the Claude Code VS Code extension.
  programs.nix-ld.enable = true;

  # Default editor for every account. SOPS reads EDITOR.
  programs.vim = {
    enable = true;
    defaultEditor = true;
  };

  environment.sessionVariables = {
    KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
    HELM_PLUGINS = "${pkgs.kubernetes-helmPlugins.helm-diff}";
    VISUAL = "vim";
  };

  # Key-only SSH, limited to the configured user. Port 22 is opened
  # for the LAN in the firewall rules above, not by this module.
  services.openssh = {
    enable = true;
    openFirewall = false;
    ports = [ 22 ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AllowUsers = [ currentSystemUser ];
      PermitRootLogin = "no";
    };
  };

  services.pulseaudio.enable = false;
  security.rtkit.enable = true;

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  services.printing.enable = true;

  environment.systemPackages = with pkgs; [
    docker-compose
    btop
    tmux
    nvtopPackages.nvidia
    nodejs_24
    wget
    kubectl
    kubernetes-helm
    helmfile
    kustomize
    k9s
    sofka
    fluxcd
    velero
    sops
    git
    go-task
  ];

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # Do not change after the first install.
  system.stateVersion = "26.05";
}