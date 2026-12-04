{
  config,
  lib,
  pkgs,
  ...
}: {
  options.homelab.k3s-host = {
    enable = lib.mkEnableOption "Enable K3s host common configuration";

    hostname = lib.mkOption {
      type = lib.types.str;
      description = "Hostname for this K3s node";
    };

    upgradeTime = lib.mkOption {
      type = lib.types.str;
      default = "02:00";
      description = "Time for auto-upgrades (stagger across cluster)";
    };

    allowReboot = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow automatic reboots during upgrades";
    };

    cpuGovernor = lib.mkOption {
      type = lib.types.str;
      default = "ondemand";
      description = "CPU frequency governor (performance for masters, ondemand for workers)";
    };

    showBootMessages = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Show verbose boot messages (recommended for servers)";
    };

    extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [];
      description = "Additional packages specific to this node";
    };

    staticIPv4 = lib.mkOption {
      default = null;
      description = ''
        Static IPv4 configuration for this node. When null the node uses DHCP
        (dhcpcd). Prefer setting this on every cluster node: the gateway is
        also the DHCP server, and when it is down for longer than the lease
        (1800s) dhcpcd deletes the LAN route and default route. Nodes then lose
        every same-subnet peer (TrueNAS iSCSI/NFS, the API server, other
        nodes), kubelets hang on dead mounts and ext4 volumes go read-only.
        A static address keeps the LAN fully functional with the gateway down.
      '';
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          interface = lib.mkOption {
            type = lib.types.str;
            description = "Interface carrying the node's LAN address";
          };
          address = lib.mkOption {
            type = lib.types.str;
            description = "Node IPv4 address (must match the existing DHCP lease/reservation)";
          };
          prefixLength = lib.mkOption {
            type = lib.types.int;
            default = 24;
          };
          gateway = lib.mkOption {
            type = lib.types.str;
            default = "192.168.1.1";
          };
        };
      });
    };
  };

  config = lib.mkIf config.homelab.k3s-host.enable (let
    static = config.homelab.k3s-host.staticIPv4;
  in {
    # Hostname and network configuration - static IPv4 when staticIPv4 is set,
    # otherwise DHCP
    networking = {
      hostName = config.homelab.k3s-host.hostname;
      useDHCP = static == null;
      dhcpcd.enable = static == null;
      nameservers = ["192.168.1.1" "192.168.1.4"];
    } // lib.optionalAttrs (static != null) {
      interfaces.${static.interface} = {
        useDHCP = false;
        ipv4.addresses = [
          {
            address = static.address;
            prefixLength = static.prefixLength;
          }
        ];
      };
      defaultGateway = {
        address = static.gateway;
        interface = static.interface;
      };
    };

    # Boot configuration (already handled by boot-server.nix, but can override for verbose)
    boot = lib.mkMerge [
      (lib.mkIf config.homelab.k3s-host.showBootMessages {
        kernelParams = [
          "systemd.show_status=true"
          "rd.systemd.show_status=true"
          "rd.udev.log_level=info"
        ];
      })
      # dhcpcd used to handle router advertisements (SLAAC). With it disabled
      # the kernel must do it, and k3s turns on IPv6 forwarding, which makes
      # the kernel ignore RAs unless accept_ra=2.
      (lib.mkIf (static != null) {
        kernel.sysctl."net.ipv6.conf.${static.interface}.accept_ra" = 2;
      })
    ];

    # User configuration - use centralized user management
    homelab.users.serverUser = {
      enable = true;
      username = "dodwmd";
      description = "Michael Dodwell";
    };

    # SSH configuration
    services.openssh = {
      enable = true;
      settings = {
        PermitRootLogin = "prohibit-password";
        PasswordAuthentication = false;
      };
    };

    programs.ssh = {
      extraConfig = ''
        Host *
          ForwardAgent yes
          AddKeysToAgent yes
      '';
    };

    # Mosh for better remote shell
    programs.mosh.enable = true;

    # Performance tuning
    powerManagement.cpuFreqGovernor = config.homelab.k3s-host.cpuGovernor;

    # Containerd overlayfs optimization (if using containerd)
    virtualisation.containerd.settings.plugins."io.containerd.snapshotter.v1.overlayfs".root =
      "/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs";

    # Updates are handled by comin (system/core/comin.nix); system.autoUpgrade would conflict.

    # Disable nh cleanup to avoid conflict with manual nix.gc
    programs.nh.clean.enable = lib.mkForce false;

    # Garbage collection
    nix.gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };

    # Common K3s node packages
    environment.systemPackages =
      with pkgs;
      [
        vim
        git
        tmux
        wget
        curl
        htop
        jq
        yq
        dig
        traceroute
        iperf3
      ]
      ++ config.homelab.k3s-host.extraPackages;

    # Intel CPU microcode updates (common for NUCs)
    hardware.cpu.intel.updateMicrocode = lib.mkDefault true;
  });
}
