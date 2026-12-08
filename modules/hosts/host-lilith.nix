# This is your system's configuration file.
# Use this to configure your system environment (it replaces /etc/nixos/configuration.nix)
{ inputs, ... }@top:
{
  flake.modules.nixos.host-lilith =
    {
      inputs,
      config,
      pkgs,
      ...
    }:
    {
      # You can import other NixOS modules here
      imports = [
        inputs.nixos-hardware.nixosModules.lenovo-thinkpad-p1
        inputs.catppuccin.nixosModules.catppuccin
        inputs.nixos-hardware.nixosModules.common-gpu-nvidia

        top.config.flake.modules.nixos.services-swap
        top.config.flake.modules.nixos.services-auto-upgrade
        top.config.flake.modules.nixos.services-networking
        top.config.flake.modules.nixos.services-wifi-diagnostics

        ../../hosts/lilith/open-learning
        ../../hosts/lilith/hardware-configuration.nix
      ];

      # Plymouth and SDDM are themed by hand below; no catppuccin ports here.
      catppuccin = {
        enable = true;
        autoEnable = false;
      };

      i18n.inputMethod = {
        enable = true;
        type = "fcitx5";
        fcitx5 = {
          waylandFrontend = true;
        };
      };

      services.dbus = {
        packages = with pkgs; [ blueman ];
      };

      boot.plymouth = {
        enable = true;
        themePackages = [ (pkgs.catppuccin-plymouth.override { variant = "mocha"; }) ];
        theme = "catppuccin-mocha";
      };

      programs.xwayland.enable = true;

      services.flatpak.enable = true;

      programs.nix-ld = {
        enable = true;
        libraries = with pkgs; [ stdenv.cc.cc ];
      };

      programs.niri.enable = true;

      xdg.portal = {
        enable = true;
        extraPortals = with pkgs; [
          kdePackages.xdg-desktop-portal-kde
          xdg-desktop-portal-gtk
        ];
        wlr.enable = true;
      };

      # file manager
      programs.thunar = {
        enable = true;
        plugins = with pkgs; [
          thunar-archive-plugin
          thunar-dropbox-plugin
          thunar-media-tags-plugin
          thunar-volman
        ];
      };
      services.gvfs.enable = true; # Mount, trash, and other functionalities
      services.tumbler.enable = true; # Thumbnail support for images

      programs.wireshark.enable = true;
      programs.steam.enable = true;

      environment.sessionVariables = {
        NIXOS_OZONE_WL = "1";
        LIBVA_DRIVER_NAME = "nvidia";
        XDG_SESSION_TYPE = "wayland";
        GBM_BACKEND = "nvidia-drm";
        __GLX_VENDOR_LIBRARY_NAME = "nvidia";
      };

      environment.systemPackages = with pkgs; [
        libxcrypt
        openssl
        vulkan-tools
        wireplumber
        # pw-jack: runs a JACK client against pipewire without a global
        # LD_LIBRARY_PATH, which is why `services.pipewire.jack` is off.
        pipewire.jack
        mesa-demos

        wineWow64Packages.stable

        lshw
        nvtopPackages.full

        dig
        iw

        # Theme
        (catppuccin-kde.override {
          flavour = [ "mocha" ];
          accents = [ "lavender" ];
        })

        # Cursor
        catppuccin-cursors

        # SDDM theme
        catppuccin-sddm-corners
      ];

      networking = {
        hostName = "lilith";
        networkmanager = {
          enable = true;
          # WARN records nothing but unrelated p2p-dev noise, which left
          # wpa_supplicant as the only usable source during wifi outages.
          logLevel = "INFO";
          # DHCP-provided resolvers win; these are only a fallback for
          # networks that hand out nothing usable. MIT's split-horizon names
          # need MIT's resolvers, and MIT GUEST's captive portal needs its
          # DNS interception.
          appendNameservers = [
            "8.8.8.8"
            "8.8.4.4"
          ];
        };
      };

      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;

      # enable audio
      services.pipewire = {
        enable = true;
        alsa.enable = true;
        alsa.support32Bit = true;
        pulse.enable = true;
        wireplumber.enable = true;
      };

      services.displayManager = {
        defaultSession = "plasma";
        sddm = {
          enable = true;
          wayland.enable = true;
          theme = "catppuccin-mocha";
        };
      };
      services.desktopManager.plasma6.enable = true;

      hardware.bluetooth.enable = true;
      services.blueman.enable = true;

      users = {
        defaultUserShell = pkgs.zsh;
        users = {
          nathan = {
            # If you do, you can skip setting a root password by passing '--no-root-passwd' to nixos-install.
            # Be sure to change it (using passwd) after rebooting!
            initialPassword = "correcthorsebatterystaple";
            isNormalUser = true;
            extraGroups = [
              "docker"
              "wheel"
              "input"
              "audio"
              "networkmanager"
            ];
          };
          rhysyngsun = {
            # If you do, you can skip setting a root password by passing '--no-root-passwd' to nixos-install.
            # Be sure to change it (using passwd) after rebooting!
            initialPassword = "correcthorsebatterystaple";
            isNormalUser = true;
            extraGroups = [
              "docker"
              "wheel"
              "input"
              "audio"
              "networkmanager"
            ];
          };
        };
      };

      fonts = {
        fontconfig.enable = true;
        fontDir.enable = true;
        packages = (map (f: f.package) (builtins.attrValues pkgs.rice.font)) ++ [
          pkgs.nerd-fonts.fira-code
          pkgs.nerd-fonts.fira-mono
          # Iosevka's default release is quasi-proportional: arrows and
          # geometric symbols are drawn at a 2-cell advance (U+2191/U+2193
          # measure 1000/1000 em against 500 for letters). The Term spacing
          # variant designs them at 1 cell. wezterm uses this - see
          # programs-wezterm/conf/wezterm.lua.
          pkgs.nerd-fonts.iosevka-term
          (pkgs.google-fonts.override {
            fonts = [
              "Expletus Sans"
            ];
          })
        ];
      };

      nix.settings.download-buffer-size = 524288000;

      security = {
        rtkit.enable = true;
      };

      virtualisation = {
        docker = {
          enable = true;
          # Generated bridges default to 172.17/12 plus 192.168/16; the
          # latter collides with ordinary home and hotel routers. 172.16/12
          # at /24 leaves 4096 networks and touches neither 192.168/16 nor
          # the 10/8 MIT hands out.
          daemon.settings.default-address-pools = [
            {
              base = "172.16.0.0/12";
              size = 24;
            }
          ];
        };
      };

      programs.dconf.enable = true;

      # Shells
      programs.zsh.enable = true;
      environment.shells = with pkgs; [
        zsh
        bash
      ];

      # Enable CUPS to print documents
      services.printing.enable = true;
      services.printing.browsing = true;
      services.printing.browsedConf = ''
        BrowseDNSSDSubTypes _cups,_print
        BrowseLocalProtocols all
        BrowseRemoteProtocols all
        CreateIPPPrinterQueues All

        BrowseProtocols all
      '';
      services.avahi.enable = true;
      services.avahi.nssmdns4 = true;
      services.avahi.openFirewall = true;

      # timezone
      services.localtimed.enable = true;
      services.automatic-timezoned.enable = true;
      location.provider = "geoclue2";

      # Video support
      hardware = {
        graphics = {
          enable = true;
          enable32Bit = true;
          extraPackages = with pkgs; [
            nvidia-vaapi-driver
            intel-media-driver
            libva-vdpau-driver
          ];
        };
        nvidia = {
          modesetting.enable = true;
          open = false;
          powerManagement.enable = true;
          powerManagement.finegrained = false;
          prime = {
            intelBusId = "PCI:0:2:0";
            nvidiaBusId = "PCI:1:0:0";
            offload.enable = false;
            sync.enable = true;
          };
        };
      };

      services.gnome.at-spi2-core.enable = true;

      services.devmon.enable = true;

      services.journald.settings.Journal = {
        # 3 days
        MaxRetentionSec = 259200;
      };

      # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
      system.stateVersion = "24.11";
    };
}
