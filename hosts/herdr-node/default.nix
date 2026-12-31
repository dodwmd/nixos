{
  inputs,
  lib,
  pkgs,
  ...
}: let
  herdr = inputs.herdr-nix.packages.${pkgs.stdenv.hostPlatform.system}.default;

  # Pushes a foot window running herdr into exodus's Wayland session whenever
  # exodus has a graphical session up. exodus never connects here.
  # Receiving side: home/services/wayland/herdr-display-listener.nix on exodus.
  displayPush = pkgs.writeShellScript "herdr-display-push" ''
        set -u
        export PATH=${lib.makeBinPath [pkgs.bash pkgs.coreutils pkgs.socat pkgs.waypipe pkgs.foot herdr]}
        target=exodus
        port=6001
        sock="$XDG_RUNTIME_DIR/herdr-display.sock"

        # exodus only listens on $port while someone is logged in.
        session_up() {
          timeout 3 bash -c "exec 3<>/dev/tcp/$target/$port" 2>/dev/null
        }

        shown=0
        while true; do
          if session_up; then
            if [ "$shown" = 0 ]; then
              shown=1
              started=$(date +%s)
              rm -f "$sock"
              # local unix socket for waypipe -> exodus's TCP bridge
              # keepalives so a sleeping/vanished exodus is noticed instead of hanging forever
              socat UNIX-LISTEN:"$sock",fork TCP:"$target":"$port",keepalive,keepidle=10,keepintvl=5,keepcnt=3 &
              hop=$!
              sleep 1
              waypipe --socket "$sock" --oneshot server -- foot --app-id=herdr-node -e herdr &
              wp=$!
              # Watchdog: when exodus sleeps/locks out, the connection goes half-open and
              # waypipe never exits. Kill it after ~15s unreachable so we fall through
              # and re-arm; the loop then reconnects once exodus is back.
              fails=0
              while kill -0 "$wp" 2>/dev/null; do
                if session_up; then fails=0; else fails=$((fails + 1)); fi
                if [ "$fails" -ge 3 ]; then
                  kill "$wp" 2>/dev/null
                  pkill -u "$(id -u)" -f 'app-id=herdr-node' 2>/dev/null || true
                  break
                fi
                sleep 5
              done
              wait "$wp" 2>/dev/null || true
              kill "$hop" 2>/dev/null
              # unreachable at teardown: make sure we re-arm instead of treating it as a user close
              [ "$fails" -ge 3 ] && started=0
              # Died within seconds = connection/compositor error, not you closing the
              # window: retry instead of waiting for the next login.
              [ $(( $(date +%s) - started )) -lt 15 ] && shown=0
            fi
          else
            # logged out (or exodus away): re-arm for the next login
            shown=0
          fi
          sleep 10
        done
  '';
in {
  imports = [
    ./hardware-configuration.nix
    ./disko.nix
  ];

  networking = {
    hostName = "herdr-node";
    useDHCP = true;
    nameservers = ["192.168.1.1" "192.168.1.4"];
    # DNS returns the wrong address for "exodus" (public IP / nothing), and the
    # display push must reach exodus's LAN address. Keep exodus on a DHCP reservation.
    hosts."192.168.1.153" = ["exodus"];
  };

  homelab.users.serverUser = {
    enable = true;
    username = "dodwmd";
    description = "Michael Dodwell";
  };

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      # `ssh -X/-Y` from exodus; sshd runs xauth to set up the forwarded display cookie.
      X11Forwarding = true;
    };
  };

  # Prebuilt herdr binary; use their cachix to avoid rebuilding from source.
  nix.settings = {
    extra-substituters = ["https://herdr.cachix.org"];
    extra-trusted-public-keys = ["herdr.cachix.org-1:3nH7IStRsS0ASfdonA0DCRR2ZrSCeWitZ7Kwew0cR4I="];
  };

  # Keep dodwmd's user manager (and so herdr and the display push) alive without
  # a login, so sessions survive exodus logging out/rebooting.
  users.users.dodwmd.linger = true;

  # Mesa for the AMD iGPU (Radeon 610M): waypipe's dmabuf path (without a Vulkan
  # driver it aborts with "Failed to create Vulkan instance"), Chromium WebGL,
  # Blender EEVEE, the Android emulator and VA-API video. Cycles can't use it.
  hardware.graphics.enable = true;
  # open /dev/dri/renderD128 from the lingering user session (no seat to grant it)
  users.users.dodwmd.extraGroups = ["render" "video"];

  # Many agents build, test and render at once, and /tmp is a tmpfs, so compressed
  # swap earns more than the 25% default in system/core. With swap in RAM, prefer
  # swapping idle anonymous pages over dropping file cache, and skip readahead.
  zramSwap.memoryPercent = lib.mkForce 50;
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
  };

  # The default (32 jobs, each free to use 32 cores) oversubscribes a machine that
  # is already loaded. Builds also yield the CPU to agents and interactive work.
  nix.settings = {
    max-jobs = 4;
    cores = 8;
  };
  nix.daemonCPUSchedPolicy = "batch";

  systemd.user.services.herdr-server = {
    description = "herdr persistent session server";
    # A restart kills every terminal and agent; restart by hand when convenient.
    restartIfChanged = false;
    wantedBy = ["default.target"];
    # herdr spawns shells and agents; the user-unit default PATH has no git, node, claude...
    path = ["/run/current-system/sw"];
    serviceConfig = {
      ExecStart = "${herdr}/bin/herdr server";
      Restart = "always";
      RestartSec = 2;
      # All terminals/agents live in this cgroup. By default (OOMPolicy=stop) one OOM-killed
      # child (chromium, qemu...) stops the whole unit and every session dies with it.
      OOMPolicy = "continue";
      # Don't make the server the preferred OOM victim (children inherit +200 otherwise).
      OOMScoreAdjust = -500;
      # Hard ceiling only. MemoryHigh stalled every session in reclaim as soon as
      # normal load crossed it; above MemoryMax one child is OOM-killed instead.
      MemoryMax = "84G";
    };
  };

  systemd.user.services.herdr-display = {
    description = "push a herdr foot window to exodus's Wayland session";
    wantedBy = ["default.target"];
    after = ["herdr-server.service"];
    wants = ["herdr-server.service"];
    serviceConfig = {
      ExecStart = "${displayPush}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # foot renders on this node, so fonts and config live here (not on exodus).
  fonts.packages = [pkgs.nerd-fonts.jetbrains-mono];
  environment.etc."xdg/foot/foot.ini".text = ''
    [main]
    font=JetBrainsMono Nerd Font:size=14
    term=xterm-256color

    # Solarized dark (herdr's theme = "terminal" follows this ANSI palette)
    [colors-dark]
    background=002b36
    foreground=839496
    selection-background=073642
    selection-foreground=93a1a1
    regular0=073642
    regular1=dc322f
    regular2=859900
    regular3=b58900
    regular4=268bd2
    regular5=d33682
    regular6=2aa198
    regular7=eee8d5
    bright0=002b36
    bright1=cb4b16
    bright2=586e75
    bright3=657b83
    bright4=839496
    bright5=6c71c4
    bright6=93a1a1
    bright7=fdf6e3
  '';

  # herdr follows foot's ANSI palette instead of its built-in catppuccin. `f` creates the
  # file only if missing: herdr rewrites config.toml itself, so don't clobber it each boot.
  systemd.tmpfiles.rules = [
    "d /home/dodwmd/.config 0755 dodwmd users -"
    "d /home/dodwmd/.config/herdr 0755 dodwmd users -"
    "f /home/dodwmd/.config/herdr/config.toml 0644 dodwmd users - onboarding = false\\n[theme]\\nname = \"terminal\"\\n"
  ];

  # Containers: rootless podman for dodwmd (subuid/subgid come with isNormalUser).
  # Enables podman + docker compat + podman-compose via system/core/podman.nix.
  homelab.podman.enable = true;

  # checkov pulls in python-ecdsa (CVE-2024-23342, a timing side-channel in ECDSA
  # signing). checkov only scans files and never signs with it. Pinned to the exact
  # version so a bump fails the build and gets re-reviewed.
  nixpkgs.config.permittedInsecurePackages = ["python3.14-ecdsa-0.19.2"];

  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };

  environment.systemPackages = with pkgs; [
    herdr
    foot
    waypipe
    xauth # required by sshd for X11 forwarding
    inputs.claude-code-nix.packages.${stdenv.hostPlatform.system}.default

    # Languages / runtimes
    nodejs # ships npm, npx, corepack
    yarn
    pnpm
    (python3.withPackages (ps: [ps.pip ps.virtualenv]))
    uv
    go

    # Infra
    opentofu
    terramate

    # Cloud providers + cluster access (AWS, GCP, Cloudflare, k3s)
    awscli2
    google-cloud-sdk
    wrangler
    cloudflared
    kubectl
    kubernetes-helm
    k9s
    kubectx
    kustomize
    tflint

    # Secrets
    sops
    age
    ssh-to-age

    # Git + forge CLIs
    git
    gh
    tea

    # Build + everyday tooling
    gnumake
    gcc
    tmux
    htop
    ripgrep
    fd
    jq
    yq-go
    curl
    wget
    unzip
    rsync
    dig
    openssl
    shellcheck

    # Editors
    vim
    helix
    nano

    # Navigation / viewing
    bat
    eza
    fzf
    zoxide
    tree
    less
    ncdu
    tokei

    # Git helpers
    delta
    lazygit
    pre-commit

    # Nix development (this repo is a flake)
    alejandra
    nixd
    nix-tree
    nvd

    # Shell / scripting
    shfmt
    just
    hyperfine
    gnupg
    gnutar
    gzip
    xz
    zip
    file
    which

    # Debugging / networking / system
    btop
    lsof
    strace
    tcpdump
    mtr
    nmap
    iproute2
    netcat-openbsd
    pciutils
    usbutils

    # GPU
    nvtop
    libva-utils
    vulkan-tools

    # IaC / container security scanning
    trivy
    checkov
  ];

  system.stateVersion = "25.11";
}
