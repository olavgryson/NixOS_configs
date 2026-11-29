################################################################################
#  System configuration for dragonflyg4 (HP Dragonfly G4)
################################################################################
{ config, pkgs, lib, inputs, ... }:

let
  # One fixed, argument-less rebuild command. Deliberately a script rather than
  # a sudoers rule with loose arguments, for two reasons:
  #   1. A sudoers rule like `nixos-rebuild switch --flake /path#dragonflyg4`
  #      does not work: '#' starts a comment in sudoers, so the flake attribute
  #      would silently disappear and the rule would never match.
  #   2. With no arguments there is nothing to vary — no other flake path, no
  #      subcommand other than `switch`.
  nixosRebuildSwitch = pkgs.writeShellScript "nixos-rebuild-switch" ''
    exec /run/current-system/sw/bin/nixos-rebuild switch \
      --flake path:/home/ogryson/nixos-config#dragonflyg4
  '';

  # Brain auto-sync must run as ogryson (git/agy need the user's SSH key, home
  # dir and config). systemd sleep/shutdown hooks run as root, so the push
  # script is delegated via runuser. `--window` makes it a no-op unless the
  # clock is 16:00-19:59.
  brainPush =
    "/run/current-system/sw/bin/runuser -u ogryson -- /home/ogryson/.local/bin/push-brain.sh --window";
in

{
  imports = [
    ./greeter.nix   # login screen: greetd + ReGreet inside Hyprland
  ];

  # Package overrides, e.g. the Upscayl onboarding patch in overlays/upscayl.nix
  nixpkgs.overlays = [
    (import ./overlays/upscayl.nix)
    # Tolerate external kernel modules (such as VMware) that lack .ko.cer
    # signing certificates. Without this, aggregateModules aborts on missing
    # certificate files when concatenating entries from modules.dep.
    (final: prev: {
      # Pull Codex CLI from nixpkgs-unstable to follow rapid upstream bumps.
      codex = inputs.nixpkgs-unstable.legacyPackages.${prev.stdenv.hostPlatform.system}.codex;

      aggregateModules = modules:
        (prev.aggregateModules modules).overrideAttrs (old: {
          postBuild = builtins.replaceStrings
            [ "xargs -d'\\n' cat >> modules.cer" ]
            [ "while IFS= read -r cer; do [ -f \"$cer\" ] && cat \"$cer\" >> modules.cer; done || true" ]
            old.postBuild;
        });
      # Disable test_is_valid which fails in the build sandbox due to keyutils
      # keyring buffer alignment issues.
      udiskie = prev.udiskie.overridePythonAttrs (old: {
        disabledTests = (old.disabledTests or [ ]) ++ [ "test_is_valid" ];
      });
      # patchelf corrupts vmnet-natd's program headers when rewriting RPATH.
      # Preserve the unpatched binary across autoPatchelf, set only its interpreter,
      # and wrap it with LD_LIBRARY_PATH so it can load libssl/libcrypto.
      vmware-workstation = prev.vmware-workstation.overrideAttrs (old: {
        postInstall = (old.postInstall or "") + ''
          cp $NIX_BUILD_TOP/unpacked/vmware-vmx/bin/vmnet-natd $NIX_BUILD_TOP/vmnet-natd.pristine
        '';
        preFixup = (old.preFixup or "") + ''
          fixVmnetNatd() {
            local interp
            interp=$(patchelf --print-interpreter $out/bin/vmware-networks)
            cp $NIX_BUILD_TOP/vmnet-natd.pristine $out/bin/.vmnet-natd-wrapped
            chmod +x $out/bin/.vmnet-natd-wrapped
            patchelf --set-interpreter "$interp" $out/bin/.vmnet-natd-wrapped
            rm -f $out/bin/vmnet-natd
            makeWrapper $out/bin/.vmnet-natd-wrapped $out/bin/vmnet-natd \
              --prefix LD_LIBRARY_PATH : "$out/lib/vmware-ovftool"
          }
          postFixupHooks+=(fixVmnetNatd)
        '';
      });
    })
  ];

  #### Boot / firmware ########################################################
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 10;   # keep ESP from overflowing
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;     # Linux 7.3, good Raptor Lake support
  # fwupd (LVFS): `fwupdmgr refresh && fwupdmgr update` for BIOS/SSD/Thunderbolt
  # firmware. HP ships this machine's BIOS as a signed UEFI capsule, so updates
  # install straight from Linux — no Windows or bootable USB needed.
  services.fwupd.enable = true;

  #### Nix #####################################################################
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.settings.auto-optimise-store = true;
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 7d"; };
  # The store shares the btrfs volume with / and /home. When free space drops
  # below min-free during a build, Nix garbage-collects until max-free is free,
  # so a large build cannot fill the disk between weekly GC runs.
  nix.settings.min-free = 10 * 1024 * 1024 * 1024;
  nix.settings.max-free = 30 * 1024 * 1024 * 1024;
  nixpkgs.config.allowUnfree = true;   # spotify, vscode, discord, steam, obsidian...

  #### Identity / locale ######################################################
  networking.hostName = "dragonflyg4";
  time.timeZone = "Europe/Brussels";
  i18n.defaultLocale = "en_GB.UTF-8";
  i18n.extraLocaleSettings = {
    LC_TIME = "nl_BE.UTF-8";
    LC_MONETARY = "nl_BE.UTF-8";
    LC_PAPER = "nl_BE.UTF-8";
  };
  console.keyMap = "be-latin1";
  services.xserver.xkb = { layout = "be"; model = "pc105"; options = "caps:digits_row"; };

  #### Networking #############################################################
  networking.networkmanager.enable = true;
  # Captive portals (guest Wi-Fi with a browser login page). NixOS ships no
  # connectivity URI, so NetworkManager never notices a portal; enable the
  # check, and when it reports PORTAL open a plain-HTTP page in the user's
  # browser so the network can redirect it to its login page. Hyprland has
  # no desktop shell that would do this.
  networking.networkmanager.settings.connectivity = {
    uri = "http://nmcheck.gnome.org/check_network_status.txt";
    interval = 60;
  };
  networking.networkmanager.dispatcherScripts = [{
    type = "basic";
    source = pkgs.writeShellScript "captive-portal" ''
      [ "$2" = connectivity-change ] && [ "$CONNECTIVITY_STATE" = PORTAL ] || exit 0
      ${pkgs.systemd}/bin/systemd-run --user --machine=ogryson@ --collect \
        ${pkgs.xdg-utils}/bin/xdg-open http://nmcheck.gnome.org/
    '';
  }];
  services.netbird.enable = true;
  # Without resolved, NetBird takes over /etc/resolv.conf and forwards to the
  # upstream it saw at startup; after switching networks (e.g. to a hotspot)
  # that upstream is unreachable and all DNS fails. With resolved, NetBird only
  # registers its own domain on wt0 and NetworkManager's DNS follows the network.
  services.resolved.enable = true;
  programs.localsend = {
    enable = true;
    openFirewall = true;
  };

  #### Graphics (Intel Iris Xe / Raptor Lake) #################################
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver   # iHD — Raptor Lake VAAPI
      vpl-gpu-rt           # QSV / oneVPL
      libvdpau-va-gl
    ];
  };
  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";

  #### Audio (PipeWire) #######################################################
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;

    # Bluetooth headsets that support HFP drop to headset profile (mSBC, mono,
    # telephony-quality audio) whenever any app opens the headset microphone.
    # While that profile is active, ALL playback — not just the app that grabbed
    # the mic — sounds terrible. Disable the auto-switch so headsets stay on
    # A2DP and music quality is never degraded. Trade-off: the headset mic no
    # longer engages automatically for calls; use the laptop mic instead.
    wireplumber.configPackages = [
      (pkgs.writeTextDir "share/wireplumber/wireplumber.conf.d/50-bluetooth-a2dp-only.conf" ''
        wireplumber.settings = {
          bluetooth.autoswitch-to-headset-profile = false
        }
      '')
    ];
  };

  #### Bluetooth ##############################################################
  hardware.bluetooth.enable = true;
  hardware.bluetooth.powerOnBoot = true;

  # blueman in home.packages alone gives you the GUI but not the system side:
  # blueman-mechanism (the D-Bus system service) and its polkit rules. Without
  # those two, blueman-manager may not power the adapter on, may not
  # rfkill-unblock and cannot start a scan — the "no devices found" symptom.
  services.blueman.enable = true;

  # systemd-rfkill persists the block state in /var/lib/systemd/rfkill/ and
  # restores it on every boot. So one press of the airplane-mode key blocks
  # bluetooth permanently; powerOnBoot above cannot undo that, since it only
  # powers the adapter on and does not lift the rfkill block.
  systemd.services.bluetooth-rfkill-unblock = {
    description = "Lift the bluetooth rfkill block after boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-rfkill.service" "bluetooth.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.util-linux}/bin/rfkill unblock bluetooth";
    };
  };

  #### Printing + scanning (Brother MFCL2800DW, Ricoh SP325) ###################
  services.printing = {
    enable = true;
    drivers = with pkgs; [ brlaser brgenml1lpr gutenprint cups-filters ];
  };
  services.avahi = { enable = true; nssmdns4 = true; openFirewall = true; };  # network printer discovery
  hardware.sane.enable = true;   # scanner; Brother USB scan may need brscan5

  #### Fingerprint reader (Synaptics 06cb:0104) ###############################
  # fprintd + libfprint's synaptics driver. Enabling the service is enough:
  # `security.pam.services.*.fprintAuth` defaults to services.fprintd.enable,
  # so every PAM consumer (login screen, sudo, polkit, hyprlock) gets the
  # reader as a `sufficient` step with the password still as fallback.
  # Enrol per user, once: `fprintd-enroll` (repeat with -f for more fingers),
  # check with `fprintd-list $USER`.
  services.fprintd.enable = true;

  #### Desktop: Hyprland (Wayland) ############################################
  programs.hyprland.enable = true;          # sets up portals + session
  programs.hyprland.xwayland.enable = true; # X11 app compatibility
  # The login screen lives in ./greeter.nix (greetd + ReGreet).
  # LEAVE withUWSM OFF unless you adapt ./greeter.nix too — see the note there.

  xdg.portal = {
    enable = true;
    extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
  };

  # Polkit + keyring + dconf needed by a bare WM
  security.polkit.enable = true;
  services.gnome.gnome-keyring.enable = true;
  programs.dconf.enable = true;

  # SwayOSD (the volume/brightness popup, see home/desktop.nix) writes
  # brightness straight to /sys/class/backlight — root-only until this udev
  # rule chgrps the knob to `video`. brightnessctl did not need this because it
  # goes through logind over D-Bus; swayosd does not.
  # `video` is already in extraGroups below.
  services.udev.packages = [ pkgs.swayosd pkgs.ccid ];

  # Belgian eID: pcscd drives USB smart-card readers (CCID), eid-mw is the
  # card middleware. The browser side (NSS module) is in home/eid.nix.
  services.pcscd.enable = true;
  # pcscd runs as the unprivileged `pcscd` user; the CCID udev rules (pkgs.ccid
  # in services.udev.packages above) give it access to the reader's USB device.
  # USB autosuspend makes the VASCO DP905 reader time out on its first
  # transfer (LIBUSB_ERROR_TIMEOUT, "init failed"); keep it powered.
  services.udev.extraRules = ''
    ACTION!="remove", SUBSYSTEM=="usb", ATTR{idVendor}=="1a44", ATTR{idProduct}=="0001", ATTR{power/control}="on"
  '';
  # pcsc-lite asks polkit before serving a client. The Hyprland session is not
  # always seen as an "active" seat session, so allow wheel users explicitly.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if ((action.id == "org.debian.pcsc-lite.access_pcsc" ||
           action.id == "org.debian.pcsc-lite.access_card") &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';

  # Brightness on the EXTERNAL screen travels a completely different path than the
  # laptop panel's. /sys/class/backlight exists only for the internal panel, where
  # the GPU drives the LED driver directly. A monitor on DisplayPort has its own
  # electronics and only listens to DDC/CI: commands over the little i2c channel
  # that rides along in the DP cable, the same bus the EDID is read over.
  #
  # This enables the i2c-dev module, creates /dev/i2c-* and grants group `i2c`
  # access to them (ogryson is already in that group, see extraGroups below).
  # Without this, /dev/i2c-* does not exist and ddcutil says "No displays found".
  #
  # NOTE: this is necessary but not sufficient on the current setup — the dock
  # speaks DP-MST and never exposes a bus for the connector the monitor lands on.
  # See the long note at brightnessExternal in home/desktop.nix.
  hardware.i2c.enable = true;

  #### Virtualisation / containers / local LLM ################################
  virtualisation.docker.enable = true;
  virtualisation.libvirtd = {
    enable = true;
    qemu.swtpm.enable = true;
  };
  virtualisation.vmware.host.enable = true;
  programs.virt-manager.enable = true;
  services.ollama.enable = true;   # no models auto-pulled; pull manually when needed
  programs.nix-ld.enable = true;   # run non-Nix dynamically-linked binaries (npm-installed CLIs etc.)

  #### Gaming #################################################################
  programs.steam.enable = true;   # pulls 32-bit stack
  programs.steam.remotePlay.openFirewall = true;
  services.flatpak.enable = true; # enables Flathub for games/apps with proprietary FHS runtimes (e.g. official Minecraft launcher)

  #### Swap, memory & hibernate ################################################
  # zram compressed RAM swap for daily use. Sized at 100% of RAM (16 GB virtual
  # swap device). zstd achieves ~2.7:1 compression, consuming ~6 GB physical RAM
  # when fully saturated.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };

  # Tune memory subsystem for zram:
  # - swappiness = 150: aggressively swap anonymous pages into zram to preserve
  #   page cache for disk I/O and builds.
  # - page-cluster = 0: disables swap readahead clustering (reads 1 page at a time),
  #   eliminating read-amplification latency on non-rotational swap.
  boot.kernel.sysctl = {
    "vm.swappiness" = 150;
    "vm.page-cluster" = 0;
  };

  # Kernel Samepage Merging (KSM): deduplicates identical memory pages (e.g. across VMs).
  hardware.ksm.enable = true;

  # The on-disk SWAP partition (>= RAM, see README) is the hibernate image
  # target.
  boot.resumeDevice = "/dev/disk/by-label/SWAP";
  # swapDevices for the SWAP partition is normally written by
  # nixos-generate-config (run `swapon /dev/disk/by-label/SWAP` before
  # generating). If it isn't, uncomment:
  #   swapDevices = [ { device = "/dev/disk/by-label/SWAP"; } ];
  # The IPU6 MIPI camera stack is kept out of the kernel entirely, because it is
  # what breaks hibernation. After the memory snapshot the driver has to
  # re-authenticate its firmware with the CSE, times out, and takes the whole
  # hibernation attempt down with it:
  #     intel-ipu6 0000:00:05.0: Unexpected magic number 0xffffffeb
  #     intel-ipu6 0000:00:05.0: FW authentication failed(-110)
  #     PM: hibernation: hibernation exit      <- image discarded, 0B written
  #
  # Nothing is lost by removing it: the camera does not work on this host anyway.
  # The kernel side loads and binds the hi556 sensor, but that only produces ~32
  # raw ISYS /dev/video* nodes that no application can open. A usable camera
  # needs `hardware.ipu6.enable = true` (v4l2-relayd + icamerasrc), which is not
  # set here -- and enabling it would not help hibernation, since a working
  # pipeline still has to survive that same firmware re-authentication.
  #
  # If the webcam is ever wanted back, the trade is explicit: either give up
  # hibernation again, or try unloading these modules from
  # powerManagement.powerDownCommands instead of blacklisting them (note
  # intel_ipu6_isys currently sits at refcount 3, so `modprobe -r` may refuse).
  boot.blacklistedKernelModules = [
    "intel_ipu6_isys"
    "intel_ipu6"
    "ipu_bridge"
    "hi556" # camera sensor driver, useless without the IPU6 above
  ];

  powerManagement.enable = true;

  # Log the battery level on either side of every sleep. With hibernation
  # unavailable (see below), how much plain s2idle suspend actually costs per
  # hour is what decides whether the laptop survives a night unplugged, and
  # that was never measured -- every previous overnight drain was the failed
  # hibernate sitting there powered, not suspend itself. sleep.target pulls the
  # unit in before sleeping (ExecStart); StopWhenUnneeded stops it once
  # sleep.target is left on resume (ExecStop). Read the pairs back with:
  #   journalctl -u battery-sleep-log
  systemd.services.battery-sleep-log =
    let
      battery = phase: pkgs.writeShellScript "battery-${phase}" ''
        echo "battery ${phase}: $(${pkgs.coreutils}/bin/cat /sys/class/power_supply/BAT0/capacity)% ($(${pkgs.coreutils}/bin/cat /sys/class/power_supply/BAT0/status))"
      '';
    in {
      description = "Log battery level around sleep";
      wantedBy = [ "sleep.target" ];
      before = [ "sleep.target" ];
      unitConfig.StopWhenUnneeded = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${battery "before-sleep"}";
        ExecStop = "${battery "after-resume"}";
      };
    };
  services.power-profiles-daemon.enable = true;
  # Intel thermal daemon: keeps the CPU out of thermal throttle zones and
  # parks cores in deeper C-states when idle. Standard on every Intel laptop
  # distro; without it Raptor Lake runs hotter and burns more wattage.
  services.thermald.enable = true;

  # Radio power saving for Wi-Fi while associated. Negligible latency cost,
  # meaningful idle draw reduction on battery.
  networking.networkmanager.wifi.powersave = true;

  # Let the HDA codec drop into D3 when no stream is open (~0.5 W saved).
  # PipeWire releases devices when idle, so this engages between sounds.
  boot.extraModprobeConfig = ''
    options snd_hda_intel power_save=1
  '';

  #### Power Management & UPower Daemon #######################################
  services.upower = {
    enable = true;
    percentageLow = 20;
    percentageCritical = 10;
    percentageAction = 5;
    criticalPowerAction = "Suspend";
    allowRiskyCriticalPowerAction = true;
  };

  # NB: `services.logind.lidSwitch` and `.lidSwitchDocked` still exist as aliases
  # but emit an evaluation warning as of 26.11; these are the current names.
  # Plain suspend on lid close. This was "suspend-then-hibernate", which is what
  # killed the battery every night: 30 min after the lid closed the machine tried
  # to hibernate, the attempt aborted in the driver layer without ever writing an
  # image (see the long note at the hypridle listener in home/desktop.nix), and
  # it then sat frozen and powered until morning. Do not put it back until
  # `systemctl hibernate` is verified to actually power the machine off.
  services.logind.settings.Login.HandleLidSwitch = "suspend";
  # Lid closed on AC power: do not sleep, keep working even without an external monitor.
  services.logind.settings.Login.HandleLidSwitchExternalPower = "ignore";
  # Lid closed WITH an external screen attached: do not sleep, keep working.
  # logind calls that "docked" and counts "more than one display connected" as
  # docked too, so this covers the ultrawide with or without a docking station.
  # "ignore" is already the upstream default, but it is spelled out here because
  # the line above otherwise reads as "lid closed = always sleep", which is exactly
  # the behaviour we do not want.
  services.logind.settings.Login.HandleLidSwitchDocked = "ignore";

  # Sleep tuning. Both settings below work around firmware behaviour on this
  # machine that was killing the battery overnight; see the diagnosis in each.
  systemd.sleep.settings.Sleep = {
    # After 30 min of plain suspend, move the session to disk and power off.
    HibernateDelaySec = "30min";

    # HibernateMode is the value systemd writes to /sys/power/disk. The default
    # is "platform", which hands the S4 transition to the ACPI firmware -- and
    # this firmware botches it. The kernel takes the memory snapshot fine, then:
    #     ACPI: PM: Preparing to enter system sleep state S4
    #     ACPI: PM: Waking up from system sleep state S4
    #     PM: hibernation: Basic memory bitmaps freed
    #     PM: hibernation: hibernation exit
    # It wakes straight back out of S4, so the image is NEVER written to the
    # resume device and hibernation aborts. Worse, the machine does not come
    # back either: it sits in a shallow, power-hungry state with all tasks
    # frozen until the lid is opened, by which time the battery is flat and the
    # session is unusable (stale lockscreen clock, dead input, needs a forced
    # power-off). No hibernate image has ever been written on this host.
    #
    # "shutdown" skips ACPI S4 completely: the kernel writes the image to
    # boot.resumeDevice itself and then does an ordinary poweroff.
    HibernateMode = "shutdown";

    # DO NOT set MemorySleepMode = "deep" here. The firmware advertises real S3
    # (ACPI: PM: (supports S0 S3 S4 S5), and `deep` is listed in
    # /sys/power/mem_sleep), and s2idle is a battery hog by comparison, so S3
    # looks like an easy win -- but it does not wake up on this machine. Tested
    # 2026-07-30: the kernel logged
    #     PM: suspend entry (deep)
    # and that was the last line ever written. The fans spin back up on a power
    # button press, the panel stays black, input is dead and only a forced
    # power-off recovers it. Leave suspend on the kernel default (s2idle) and
    # rely on HibernateDelaySec above to get off the battery overnight.
  };

  #### Removable media (USB drives, SD cards) #################################
  # Hyprland is a bare compositor with no session daemon watching udisks2, so
  # without this, plugging in a USB drive creates the block device but nothing
  # mounts it — udisksd wasn't even running (`systemctl status udisks2` showed
  # "could not be found"). udisks2 is the daemon that actually claims and
  # mounts removable media; gvfs is what lets Nautilus/Thunar (home/desktop.nix)
  # show and browse those mounts via GIO. udiskie (home/desktop.nix) is the
  # piece that watches udisks2 and triggers the automount on plug-in itself.
  services.udisks2.enable = true;
  services.gvfs.enable = true;
  # usbmuxd multiplexes USB connections to iOS devices for AFC (gvfs-afc) and ifuse.
  services.usbmuxd.enable = true;

  #### btrfs snapshots (snapper) ###############################################
  # Hourly timeline snapshots of / and /home, pruned by age. Rollback of / is
  # not configured: with a separate @nix subvolume, booting an old snapshot
  # means mixing an old system with the current /nix store. Use boot menu
  # generations for system rollback and snapper for /home data.
  #
  # Snapshots share the btrfs volume with /nix, and a snapshot keeps every
  # file deleted after it was taken. snapper's default limits keep monthly and
  # yearly snapshots for years, which eventually fills the disk; on a full
  # btrfs nscd, logind and logins fail, and the machine is unusable until
  # snapshots are deleted from a root shell. So keep at most one week of
  # history, and with the ranges ("0-N") let the daily cleanup delete down to
  # zero whenever less than 20% of the volume is free.
  services.snapper.configs =
    let
      timeline = {
        TIMELINE_CREATE = true;
        TIMELINE_CLEANUP = true;
        TIMELINE_LIMIT_HOURLY = "0-10";
        TIMELINE_LIMIT_DAILY = "0-7";
        TIMELINE_LIMIT_WEEKLY = 0;
        TIMELINE_LIMIT_MONTHLY = 0;
        TIMELINE_LIMIT_QUARTERLY = 0;
        TIMELINE_LIMIT_YEARLY = 0;
        FREE_LIMIT = "0.2";
      };
    in {
      root = timeline // { SUBVOLUME = "/"; };
      home = timeline // { SUBVOLUME = "/home"; };
    };

  #### btrfs maintenance ######################################################
  # btrfs hands out space in chunks and does not return emptied chunks on its
  # own. Once every chunk is allocated, metadata cannot grow and writes fail
  # with ENOSPC while df still reports free space. A monthly balance of data
  # chunks under 50% full returns that space to the unallocated pool.
  # The subvolumes share one filesystem, so scrubbing and balancing / covers all.
  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
    fileSystems = [ "/" ];
  };
  systemd.services.btrfs-balance = {
    description = "Compact half-empty btrfs data chunks";
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = "${pkgs.btrfs-progs}/bin/btrfs balance start -dusage=50 /";
    };
  };
  systemd.timers.btrfs-balance = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # Desktop warning when / has less than 15% free, checked every 15 minutes, so
  # a large copy (VM disk, migration) is noticed before the volume fills.
  systemd.user.services.low-disk-warning = {
    description = "Warn when the root filesystem is low on space";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.coreutils pkgs.libnotify ];
    script = ''
      read -r size avail < <(df --output=size,avail / | tail -1)
      free=$(( avail * 100 / size ))
      if [ "$free" -lt 15 ]; then
        notify-send -u critical -a "Disk" "Low disk space" \
          "Only $free% free on / ($(( avail / 1024 / 1024 )) GiB). Clean up before it fills."
      fi
    '';
  };
  systemd.user.timers.low-disk-warning = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "15min";
    };
  };

  #### External backup disk ###################################################
  # Kingston SV300S37A240G, 240G, ext4, label `backup`.
  #
  # Mounted on demand instead of at boot. With a plain `nofail` +
  # device-timeout, every boot without the disk plugged in still waited for it
  # and then printed four red lines on the console:
  #     Timed out waiting for device /dev/disk/by-uuid/8b16bf94-...
  #     Dependency failed for File System Check on /dev/disk/by-uuid/8b16bf94-...
  #     Dependency failed for /mnt/backup.
  # `noauto` + `x-systemd.automount` moves the mount to first access: nothing
  # happens at boot, and touching /mnt/backup mounts the disk if it is there.
  fileSystems."/mnt/backup" = {
    device = "/dev/disk/by-uuid/8b16bf94-9d1d-4923-8b0d-75f4921ea144";
    fsType = "ext4";
    options = [
      "nofail"
      "noauto"
      "x-systemd.automount"
      "x-systemd.idle-timeout=600"
      "x-systemd.device-timeout=5s"
      "noatime"
    ];
  };

  #### Fonts #################################################################
  fonts.packages = with pkgs; [
    noto-fonts noto-fonts-color-emoji noto-fonts-cjk-sans
    liberation_ttf dejavu_fonts
    nerd-fonts.jetbrains-mono nerd-fonts.fira-code
  ];

  #### Users #################################################################
  users.users.ogryson = {
    isNormalUser = true;
    description = "Olav Gryson";
    shell = pkgs.bash;
    # TEMPORARY — change on first boot with `passwd`. Root stays locked
    # (install with --no-root-passwd); administration goes through sudo (wheel).
    initialPassword = "changeme";
    extraGroups = [
      "wheel"          # sudo
      "networkmanager"
      "audio" "video" "render"
      "docker" "libvirtd" "kvm"
      "lp" "scanner"   # printing / scanning
      "dialout" "plugdev" "i2c"
      "ollama"
    ];
  };

  # Passwordless sudo for exactly one command: the rebuild script above.
  # Everything else still asks for a password (wheel).
  # WARNING: that script builds from /home/ogryson/nixos-config, a directory the
  # user can write to. Anyone who can write there can therefore run arbitrary
  # code as root through this rule. In practice this is not a "rebuild only"
  # privilege but full passwordless root.
  security.sudo.extraRules = [
    {
      users = [ "ogryson" ];
      commands = [
        {
          command = "${nixosRebuildSwitch}";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # NFC: the NXP NCI controller (ACPI NXP1002, on I2C) is driven by the kernel
  # nxp_nci_i2c module and shows up as nfc0. neard is the userspace daemon that
  # polls it and reads/writes NDEF tags over D-Bus. ConstantPoll re-arms the
  # poll loop after a tag leaves the field.
  services.neard = {
    enable = true;
    settings.General.ConstantPoll = true;
  };
  # neard.service ships without D-Bus activation; start it at boot.
  systemd.services.neard.wantedBy = [ "multi-user.target" ];
  # The upstream policy only lets at_console users talk to neard, which modern
  # dbus no longer honours; allow wheel users explicitly.
  services.dbus.packages = [
    (pkgs.writeTextDir "share/dbus-1/system.d/neard-wheel.conf" ''
      <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
       "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
      <busconfig>
        <policy group="wheel">
          <allow send_destination="org.neard"/>
        </policy>
      </busconfig>
    '')
  ];

  # SSH server. openFirewall (the default) opens TCP 22 on every interface.
  # Root login is off; admin goes through sudo.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      # TEMPORARY: password login until a client key is in authorizedKeys below,
      # then set both to false.
      PasswordAuthentication = true;
      KbdInteractiveAuthentication = true;
    };
  };
  users.users.ogryson.openssh.authorizedKeys.keys = [ ];

  #### System-level packages (the rest live in home.nix) ######################
  environment.systemPackages = with pkgs; [
    git vim wget curl
    pciutils usbutils
    libimobiledevice ifuse     # iOS USB communication and filesystem mounting
    eid-mw                     # Belgian eID middleware + eid-viewer
    sbctl                      # secure boot helper (if needed later)
    networkmanagerapplet
    netbird-ui
    f3d                        # fast 3D model viewer (glTF/glb, obj, stl)
    # `nfc read` / `nfc write <type> <args>`: wait for a tag on nfc0, then dump
    # or write it through neard's test-tag (run `nfc write` without args for types).
    (writeShellScriptBin "nfc" ''
      set -eu
      # The test scripts carry a /usr/bin/python3 shebang; run them with a
      # Python that has their D-Bus/GLib bindings instead.
      py="${python3.withPackages (p: [ p.dbus-python p.pygobject3 ])}/bin/python3"
      export GI_TYPELIB_PATH=${glib.out}/lib/girepository-1.0:${gobject-introspection}/lib/girepository-1.0
      t() { s=$1; shift; "$py" ${neard}/lib/neard/test/.$s-wrapped "$@"; }
      adapter=/org/neard/nfc0
      wait_tag() {
        busctl set-property org.neard $adapter org.neard.Adapter Powered b true
        busctl call org.neard $adapter org.neard.Adapter StartPollLoop s Initiator 2>/dev/null || true
        echo "Hold a tag against the reader..." >&2
        for _ in $(seq 60); do
          tag=$(busctl tree --list org.neard 2>/dev/null | grep -m1 "^$adapter/tag[0-9]*$" || true)
          [ -n "$tag" ] && { echo "$tag"; return; }
          sleep 0.5
        done
        echo "No tag found." >&2; exit 1
      }
      case "''${1:-}" in
        read)  t test-tag dump "$(wait_tag)" ;;
        write) shift; [ $# -ge 2 ] || { t test-tag; exit 1; }; t test-tag write "$(wait_tag)" "$@" ;;
        list)  t test-adapter list; t test-tag list ;;
        monitor) t monitor-near ;;
        *) echo "usage: nfc read | write <type> <args> | list | monitor" >&2; exit 1 ;;
      esac
    '')
    # Short name for the passwordless rebuild command above.
    (writeShellScriptBin "rebuild" ''
      exec sudo ${nixosRebuildSwitch}
    '')
  ];

  #### Brain auto-sync (agyd = Google AI agent) ################################
  # ~/.local/bin/push-brain.sh commits + pushes ~/brain/{gryve,personal} with
  # AI-generated commit messages. Coverage:
  #   - 20:00 daily timer (Persistent -> catches up after a missed day, PC off)
  #   - sleep/suspend/hibernate hooks (16:00-19:59 only): lid close or
  #     suspend-then-hibernate between those hours still gets a push first
  #   - best-effort pre-shutdown hook (network may already be down; the 20:00
  #     timer is the real fallback then)
  systemd.timers.brain-push = {
    description = "Push Obsidian brain repos at 20:00";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 20:00:00";
      Persistent = true;
    };
  };

  systemd.services.brain-push = {
    description = "Push Obsidian brain repos with AI commit messages";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = "ogryson";
      ExecStart = "/home/ogryson/.local/bin/push-brain.sh";
    };
  };

  # sleep-actions.service is NixOS's own sleep target hook; ExecStartPre there
  # runs before systemd-suspend / systemd-hibernate / suspend-then-hibernate.
  systemd.services.sleep-actions.serviceConfig.ExecStartPre = [ brainPush ];

  # Shutdown hook: RemainAfterExit oneshot under shutdown.target -> ExecStop
  # fires while the network may still be up. Best-effort.
  systemd.services.brain-push-shutdown = {
    description = "Push brain repos before shutdown (16:00-19:59 only)";
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "/run/current-system/sw/bin/true";
      ExecStop = brainPush;
    };
    wantedBy = [ "shutdown.target" ];
  };

  #### State version — DO NOT change after first install ######################
  system.stateVersion = "25.11";
}
