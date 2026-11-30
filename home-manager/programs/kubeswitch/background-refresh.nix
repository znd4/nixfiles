{
  config,
  lib,
  pkgs,
  ...
}:
let
  ks = config.programs.kubeswitch;
  cfg = ks.backgroundRefresh;
  home = config.home.homeDirectory;
  logFile = "${home}/Library/Logs/kubeswitch-refresh.log";
  yamlFormat = pkgs.formats.yaml { };

  allStores = ks.settings.kubeconfigStores or [ ];
  storeId = s: "${s.kind}.${s.id or "default"}";
  refreshStores = lib.filter (s: !(lib.elem s.kind cfg.excludeKinds)) allStores;
  warnHours = s: cfg.warnAfterHoursByKind.${s.kind} or cfg.warnAfterHours;

  manifest = pkgs.writeText "kubeswitch-refresh-stores.json" (
    builtins.toJSON {
      hints = cfg.hints;
      stores = map (s: {
        id = storeId s;
        inherit (s) kind;
        config = yamlFormat.generate "kubeswitch-${storeId s}.yaml" (
          ks.settings // { kubeconfigStores = [ s ]; }
        );
        warnAfterHours = warnHours s;
      }) refreshStores;
    }
  );

  tmuxPackage = if config.programs.tmux.enable then config.programs.tmux.package else pkgs.tmux;

  kubeswitchRefresh = pkgs.writeShellApplication {
    name = "kubeswitch-refresh";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gawk
      pkgs.jq
      tmuxPackage
    ]
    ++ cfg.runtimePackages;
    text = ''
      SWITCHER=${ks.package}/bin/switcher
      DEFAULT_MANIFEST=${manifest}
      DEFAULT_TMUX_NOTIFY=${if cfg.tmuxNotify then "1" else "0"}
    ''
    + builtins.readFile ./kubeswitch-refresh.sh;
  };

  fishList = l: lib.concatMapStringsSep " " lib.escapeShellArg l;
  fishCheck = ''
    function __kubeswitch_stale_check --description 'Warn when a kubeswitch store index is too old'
        set -l live $HOME/.kube/switch-state
        set -q KUBESWITCH_REFRESH_LIVE_DIR; and set live $KUBESWITCH_REFRESH_LIVE_DIR
        set -l state $HOME/.local/state/kubeswitch-refresh
        set -q KUBESWITCH_REFRESH_STATE_DIR; and set state $KUBESWITCH_REFRESH_STATE_DIR
        set -l ids ${fishList (map storeId refreshStores)}
        set -l kinds ${fishList (map (s: s.kind) refreshStores)}
        set -l limits ${fishList (map (s: toString (warnHours s)) refreshStores)}
        set -l stale_kinds
        set -l i 0
        while test $i -lt (count $ids)
            set i (math $i + 1)
            set -l ages (path mtime --relative $live/switch.$ids[$i].index.state $state/$ids[$i].ok 2>/dev/null)
            set -l fresh 0
            for a in $ages
                test $a -le (math "$limits[$i] * 3600"); and set fresh 1
            end
            test $fresh -eq 1; or set -a stale_kinds $kinds[$i]
        end
        set -l seen
        for k in $stale_kinds
            contains -- $k $seen; and continue
            set -a seen $k
            set -l n (count (string match -- $k $stale_kinds))
            set -l idx (contains -i -- $k $kinds)
            set -l hint
            switch $k
    ${lib.concatStrings (
      lib.mapAttrsToList (k: h: ''
        case ${lib.escapeShellArg k}
            set hint ${lib.escapeShellArg " Fix: ${h}."}
      '') cfg.hints
    )}
            end
            printf 'kubeswitch: %s %s stores have no successful refresh in the last %sh.%s Details: kubeswitch-refresh --status\n' $n $k $limits[$idx] "$hint" >&2
        end
    end

    functions --copy ${ks.commandName} __kubeswitch_unwrapped
    function ${ks.commandName} --wraps switcher
        __kubeswitch_stale_check
        __kubeswitch_unwrapped $argv
    end
  '';

  goDuration = "([0-9]+([.][0-9]+)?(ns|us|µs|ms|s|m|h))+";
  badDurations = lib.filter (s: s ? refreshIndexAfter && builtins.match goDuration s.refreshIndexAfter == null) (
    allStores ++ [ ks.settings ]
  );
in
{
  options.programs.kubeswitch.backgroundRefresh = {
    enable = lib.mkEnableOption ''
      a background job that refreshes the kubeswitch search index of each cloud store.
      The job also adds a fish warning that shows when the last successful refresh of a store is too old'';

    everyHours = lib.mkOption {
      type = lib.types.ints.between 1 24;
      default = 3;
      description = "The time between two runs of the job, in hours. The value must divide 24.";
    };

    runAtLoad = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Also run the job when launchd loads it: at login and at each Home Manager switch.";
    };

    warnAfterHours = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24;
      description = "Show a warning when the last successful refresh of a store is older than this number of hours.";
    };

    warnAfterHoursByKind = lib.mkOption {
      type = lib.types.attrsOf lib.types.ints.positive;
      default = { };
      example = {
        eks = 72;
      };
      description = "The warning limit, in hours, for each store kind. A kind that is not in this set uses `warnAfterHours`.";
    };

    hints = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        gke = "run gcloud auth application-default login, then kubeswitch-refresh";
      };
      description = "The fix for each store kind. The warning shows this text after \"Fix:\".";
    };

    tmuxNotify = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Show the warning in each client of the default tmux server, at most one time a day for each store kind.
      '';
    };

    runtimePackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.google-cloud-sdk ]";
      description = "Packages on the job's PATH. A GKE store needs `gcloud`.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "More environment variables for the launchd job.";
    };

    excludeKinds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "filesystem" ];
      description = "Store kinds that the job does not refresh.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = badDurations == [ ];
          message = ''
            programs.kubeswitch.settings: refreshIndexAfter must be a Go duration, for example "168h". Bad values: ${
              lib.concatMapStringsSep ", " (v: "\"${v}\"") (lib.unique (map (s: s.refreshIndexAfter) badDurations))
            }. kubeswitch cannot parse a unit such as "d". When it finds one, it ignores the full config.
          '';
        }
      ];
    }

    (lib.mkIf (ks.enable && cfg.enable) {
      assertions = [
        {
          assertion = lib.mod 24 cfg.everyHours == 0;
          message = "programs.kubeswitch.backgroundRefresh.everyHours must divide 24. The value is ${toString cfg.everyHours}.";
        }
      ];

      home.packages = [ kubeswitchRefresh ];

      programs.fish.interactiveShellInit = lib.mkIf ks.enableFishIntegration (lib.mkAfter fishCheck);

      launchd.agents.kubeswitch-refresh = lib.mkIf pkgs.stdenv.isDarwin {
        enable = true;
        config = {
          ProgramArguments = [ "${kubeswitchRefresh}/bin/kubeswitch-refresh" ];
          # Do not use StartInterval: launchd skips it during sleep. launchd runs a missed calendar job on wake.
          StartCalendarInterval = map (h: {
            Hour = h;
            Minute = 7;
          }) (lib.genList (i: i * cfg.everyHours) (24 / cfg.everyHours));
          RunAtLoad = cfg.runAtLoad;
          StandardOutPath = logFile;
          StandardErrorPath = logFile;
          ProcessType = "Background";
          LowPriorityIO = true;
          Nice = 5;
          EnvironmentVariables = {
            HOME = home;
            PATH = "/usr/bin:/bin:/usr/sbin:/sbin";
            KUBESWITCH_REFRESH_LOG = logFile;
          }
          // cfg.environment;
        };
      };
    })
  ];
}
