# nixcloud.monitoring: registers this host's monitoring rules with an obserkat server
# (`PUT /api/v1/hosts/<host>/rules` on every `nixos-rebuild switch` and every 6 hours) and pushes results
# of passive rules (`POST /api/v1/results`).
{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption mkEnableOption mkIf types;
  cfg = config.nixcloud.monitoring;

  # option name → obserkat check definition (checks/<type>_<version>.nix on the server).
  # `ipv`: the check is registered once per enabled IP version.
  # `params`: check parameters; unset (null) ones use the server-side default.
  checks = {
    check_http = {
      type = "http"; version = 3; ipv = true; name = "HTTP";
      params = {
        https = types.bool;
        port = types.port;
        url = types.str;
        contains = types.str;
        redirectTo = types.str;
      };
    };
    check_ssl_cert = {
      type = "ssl_cert"; version = 2; ipv = false; name = "SSL";
      params = {
        port = types.port;
        warningDays = types.ints.unsigned;
        timeout = types.ints.positive;
      };
    };
    check_ssh = {
      type = "ssh"; version = 1; ipv = true; name = "SSH";
      params = {
        port = types.port;
        remoteVersion = types.str;
        timeout = types.ints.positive;
      };
    };
    check_ping = {
      type = "ping"; version = 1; ipv = true; name = "PING";
      params = {
        warning = types.str;
        critical = types.str;
        timeout = types.ints.positive;
      };
    };
    check_smtp = {
      type = "smtp"; version = 1; ipv = true; name = "SMTP";
      params = {
        port = types.port;
        certificate = types.ints.unsigned;
        starttls = types.bool;
        timeout = types.ints.positive;
      };
    };
    check_dns = {
      type = "dns"; version = 1; ipv = false; name = "DNS";
      params = {
        server = types.str;
        expectedAddress = types.str;
        expectAuthority = types.bool;
        timeout = types.ints.positive;
      };
    };
  };

  activeTarget = key: chk: types.submodule {
    options = {
      name = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "shop";
        description = ''
          The rule's key, unique per host; the rule keeps its history as long as the key stays.
          null derives it from the target, e.g. "${chk.name} example.com".
          " (IPv4)"/" (IPv6)" is appended when both IP versions are checked.
        '';
      };
      label = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Shown on the status page; null shows the name. Changing it keeps the history.";
      };
      host = mkOption {
        type = types.str;
        example = "example.com";
        description = "Host name or IP address the server checks.";
      };
      tags = mkOption {
        type = types.listOf types.str;
        default = [ ];
      };
    } // lib.optionalAttrs chk.ipv {
      ipv4 = mkOption { type = types.bool; default = true; description = "Check over IPv4."; };
      ipv6 = mkOption { type = types.bool; default = true; description = "Check over IPv6."; };
    } // lib.mapAttrs (p: t: mkOption {
      type = types.nullOr t;
      default = null;
      description = "Parameter `${p}` of the ${chk.type} check; null uses the server default.";
    }) chk.params;
  };

  activeRules = lib.concatLists (lib.mapAttrsToList
    (key: targets: lib.concatMap (activeRule checks.${key}) targets)
    cfg.targets.active);

  # "HTTP example.com:8080/shop": what is checked, so several checks of one type on a host differ
  targetName = chk: t:
    "${chk.name}${lib.optionalString ((t.https or null) == true) "S"} ${t.host}"
    + lib.optionalString ((t.port or null) != null) ":${toString t.port}"
    + lib.optionalString ((t.url or null) != null) (if lib.hasPrefix "/" t.url then t.url else "/${t.url}")
    + lib.optionalString ((t.redirectTo or null) != null) " redirect";

  activeRule = chk: t:
    let
      name = if t.name != null then t.name else targetName chk t;
      label = if t.label != null then t.label else name;
      params = { inherit (t) host; } // lib.filterAttrs (_: v: v != null) (lib.getAttrs (lib.attrNames chk.params) t);
      versions = if chk.ipv then lib.optional t.ipv4 4 ++ lib.optional t.ipv6 6 else [ null ];
      suffix = ipv: lib.optionalString (lib.length versions > 1) " (IPv${toString ipv})";
      rule = ipv: {
        kind = "active";
        name = name + suffix ipv;
        label = label + suffix ipv;
        inherit (t) tags;
        check = {
          inherit (chk) type version;
          params = params // lib.optionalAttrs (ipv != null) { inherit ipv; };
        };
      };
    in
    map rule versions;

  passive = lib.attrValues cfg.targets.passive;
  passiveRules = map (p: {
    kind = "passive";
    inherit (p) name label tags;
    timeout_minutes = p.timeoutMinutes;
  }) passive;

  # passive keys are command line arguments and unit names
  validPassiveName = n: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]{0,63}" n != null;

  passiveTarget = types.submodule ({ name, ... }: {
    options = {
      name = mkOption {
        type = types.str;
        default = name;
        readOnly = true;
        description = "The attribute name: the rule's key, for `nixcloud-monitoring-result <name> …`.";
      };
      label = mkOption {
        type = types.str;
        default = name;
        defaultText = lib.literalMD "the attribute name";
        description = "Shown on the status page. Changing it keeps the history.";
      };
      tags = mkOption { type = types.listOf types.str; default = [ ]; };
      timeoutMinutes = mkOption {
        type = types.ints.positive;
        default = 180;
        description = "CRITICAL when no result arrived for this long.";
      };
      script = mkOption {
        type = types.lines;
        default = "";
        example = ''
          df --output=pcent / | tail -n 1 | tr -d ' %' | { read p; echo "root at $p%|root=$p%"; [ "$p" -lt 90 ]; }
        '';
        description = ''
          Shell script run every `interval`: its exit code is the state (0 OK, 1 WARNING,
          2 CRITICAL, 3 UNKNOWN), the first line of its output `<output>|<perfdata>`.
          Without a script, push results with `nixcloud-monitoring-result`.
        '';
      };
      interval = mkOption {
        type = types.str;
        default = "60min";
        description = "How often `script` runs (systemd time span).";
      };
    };
  });

  # targets.passive used to be a list
  passiveListError = list:
    let
      key = n: lib.concatMapStrings (c: if builtins.match "[A-Za-z0-9._-]" c != null then c else "-") (lib.stringToCharacters n);
      entry = p: let n = p.name or "<name>"; in
        if validPassiveName n then "${n} = { … };" else "${key n} = { label = ${builtins.toJSON n}; … };";
    in
    throw ''
      nixcloud.monitoring.targets.passive is an attribute set now, the attribute name is the rule's name:
        targets.passive = {
          ${lib.concatMapStringsSep "\n    " entry list}
        };'';

  rules = activeRules ++ passiveRules;
  rulesJson = pkgs.writeText "nixcloud-monitoring-rules.json" (builtins.toJSON { inherit rules; });

  # the key goes to curl through stdin, never through argv or the nix store
  curlWithKey = ''
    key=$(tr -d '\n' < ${lib.escapeShellArg cfg.apiKeyFile})
    printf 'header = "Authorization: ApiKey %s"\n' "$key" | curl --config - \
      --silent --show-error --fail-with-body --retry 20 --retry-all-errors --retry-delay 3 --max-time 30 \
      -H "Content-Type: application/json"'';

  register = pkgs.writeShellScript "nixcloud-monitoring-register" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils ]}
    ${curlWithKey} \
      -X PUT --data @${rulesJson} \
      ${lib.escapeShellArg "${cfg.apiHost}/api/v1/hosts/${cfg.hostName}/rules"}
    echo
  '';

  # nixcloud-monitoring-result <name> <state 0-3> <output> [perfdata]
  resultCommand = pkgs.writeShellScriptBin "nixcloud-monitoring-result" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils pkgs.jq ]}
    if [ $# -lt 3 ]; then
      echo "usage: nixcloud-monitoring-result <name> <state 0-3> <output> [perfdata]" >&2
      exit 64
    fi
    json=$(jq -cn --arg host ${lib.escapeShellArg cfg.hostName} --arg name "$1" --argjson state "$2" \
      --arg output "$3" --arg perfdata "''${4:-}" \
      '{host: $host, name: $name, state: $state, output: $output, perfdata: $perfdata}')
    ${curlWithKey} \
      -X POST --data "$json" ${lib.escapeShellArg "${cfg.apiHost}/api/v1/results"}
  '';

  # nixcloud-monitoring-deregister: removes this host and all its rules from the server, for
  # decommissioning. Not run on shutdown; a reboot must not drop the rules.
  deregisterCommand = pkgs.writeShellScriptBin "nixcloud-monitoring-deregister" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.curl pkgs.coreutils ]}
    ${curlWithKey} \
      -X DELETE ${lib.escapeShellArg "${cfg.apiHost}/api/v1/hosts/${cfg.hostName}"}
    echo
    echo "removed ${cfg.hostName}; it registers again on the next boot, switch or refresh unless nixcloud.monitoring is disabled"
  '';

  # runs `script`; its exit code (0-3) is the state, the first output line "<output>|<perfdata>"
  passiveRunner = p: pkgs.writeShellScript "nixcloud-monitoring-passive" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils resultCommand ]}:$PATH
    out=$(${pkgs.writeShellScript "check" p.script} 2>&1) && rc=0 || rc=$?
    if [ "$rc" -gt 3 ]; then out="exit code $rc: $out"; rc=3; fi
    line=$(printf '%s\n' "$out" | head -n 1)
    output=''${line%%|*}
    perfdata=""
    case "$line" in *"|"*) perfdata=''${line#*|} ;; esac
    # the server rejects ';' and '|' in results
    output=$(printf '%s' "$output" | tr ';|' ',/' | cut -c 1-1000)
    perfdata=$(printf '%s' "$perfdata" | tr ';|' ',/' | cut -c 1-1000)
    exec nixcloud-monitoring-result ${lib.escapeShellArg p.name} "$rc" "''${output:-no output}" "$perfdata"
  '';

  unitName = p: "nixcloud-monitoring-passive-${p.name}";
  scripted = lib.filter (p: p.script != "") passive;
in
{
  options.nixcloud.monitoring = {
    enable = mkEnableOption "registering monitoring rules with an obserkat server";
    apiHost = mkOption {
      type = types.str;
      default = "https://monitoring.nixcloud.io";
      description = "URL of the obserkat server.";
    };
    apiKeyFile = mkOption {
      type = types.path;
      example = "/var/lib/secrets/nixcloud-monitoring-api-key";
      description = "File with the API key; it is read at runtime and never copied to the nix store.";
    };
    rules = mkOption {
      type = types.listOf types.attrs;
      readOnly = true;
      default = rules;
      defaultText = lib.literalMD "the rules generated from `targets`";
      description = "The rule set registered with the server (`PUT /api/v1/hosts/<hostName>/rules`).";
    };
    hostName = mkOption {
      type = types.str;
      default = config.networking.fqdnOrHostName;
      defaultText = lib.literalExpression "config.networking.fqdnOrHostName";
      description = "Name this host registers its rules under.";
    };
    targets = {
      active = lib.mapAttrs (key: chk: mkOption {
        type = types.listOf (activeTarget key chk);
        default = [ ];
        description = "${chk.type} checks the server runs against `host`.";
      }) checks;
      passive = mkOption {
        default = { };
        example = lib.literalExpression ''{ backup = { label = "nightly backup"; timeoutMinutes = 26 * 60; }; }'';
        description = ''
          Results this host pushes itself, e.g. backups, by attribute name ([A-Za-z0-9._-]).
          The server turns a rule CRITICAL when no result arrived within `timeoutMinutes`.
          Push results with `script` or with
          `nixcloud-monitoring-result <name> <state 0-3> <output> [perfdata]` (as root).
        '';
        type = types.coercedTo (types.listOf types.attrs) passiveListError (types.attrsOf passiveTarget);
      };
    };
  };

  config = mkIf cfg.enable (lib.mkMerge [ {
    assertions =
      let names = map (r: r.name) rules; in
      [
        {
          assertion = lib.length names == lib.length (lib.unique names);
          message = "nixcloud.monitoring: rule names must be unique per host, set `name` on one of: "
            + lib.concatStringsSep ", " (lib.unique (lib.filter (n: lib.count (m: m == n) names > 1) names));
        }
        {
          assertion = lib.all validPassiveName (lib.attrNames cfg.targets.passive);
          message = "nixcloud.monitoring: passive target names may only contain A-Z a-z 0-9 . _ - (max 64): "
            + lib.concatStringsSep ", " (lib.filter (n: !validPassiveName n) (lib.attrNames cfg.targets.passive));
        }
        {
          assertion = lib.all (lib.flip lib.hasAttr checks) (lib.attrNames cfg.targets.active);
          message = "nixcloud.monitoring: unknown active target type";
        }
      ];

    environment.systemPackages = [ resultCommand deregisterCommand ];

    # runs on boot and whenever the rule set changes (nixos-rebuild switch)
    systemd.services.nixcloud-monitoring-register = {
      description = "register monitoring rules with ${cfg.apiHost}";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = register;
      };
    };
    # re-register every 6 hours: the server marks hosts stale after a day and forgets their rules after two
    systemd.services.nixcloud-monitoring-refresh = {
      description = "refresh monitoring rules at ${cfg.apiHost}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = register;
      };
    };
    systemd.timers.nixcloud-monitoring-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = "6h";
        OnUnitActiveSec = "6h";
        RandomizedDelaySec = "15min";
      };
    };

  } {
    systemd.services = lib.listToAttrs (map (p: lib.nameValuePair (unitName p) {
      description = "nixcloud.monitoring passive check ${p.name}";
      wants = [ "network-online.target" ];
      # a rule added by the same switch must reach the server first
      after = [ "network-online.target" "nixcloud-monitoring-register.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = passiveRunner p;
      };
    }) scripted);
    systemd.timers = lib.listToAttrs (map (p: lib.nameValuePair (unitName p) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = p.interval;
      };
    }) scripted);
  } ]);
}
