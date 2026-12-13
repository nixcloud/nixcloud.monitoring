# Evaluates the module with an example configuration and compares the generated rule set; checks
# that the assertions catch duplicate and invalid rule names. No VM, nothing is built besides the result file.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  eval = config: (import "${pkgs.path}/nixos/lib/eval-config.nix" {
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [ module { boot.isContainer = true; system.stateVersion = "26.11"; } config ];
  }).config;

  failedAssertions = config: map (a: a.message)
    (lib.filter (a: !a.assertion && lib.hasPrefix "nixcloud.monitoring:" a.message) config.assertions);

  base = {
    enable = true;
    apiKeyFile = "/run/secrets/key";
    hostName = "example";
  };

  example = eval {
    nixcloud.monitoring = base // {
      targets.active.check_http = [
        { host = "example.org"; contains = "hello"; tags = [ "web" ]; }
        { host = "example.org"; url = "shop"; ipv6 = false; }
        { name = "API"; label = "the API"; host = "api.example.org"; port = 8443; ipv6 = false; }
        { host = "example.org"; https = true; ipv4 = false; }
        { host = "example.org"; redirectTo = "https://example.org/"; ipv6 = false; }
      ];
      targets.active.check_ssl_cert = [ { host = "example.org"; warningDays = 21; } ];
      targets.passive = {
        backup = { label = "nightly backup"; timeoutMinutes = 1560; };
        disk.script = "echo ok";
      };
    };
  };

  http = params: { type = "http"; version = 3; inherit params; };
  expected = [
    { kind = "active"; name = "HTTP example.org (IPv4)"; label = "HTTP example.org (IPv4)"; tags = [ "web" ];
      check = http { host = "example.org"; contains = "hello"; ipv = 4; }; }
    { kind = "active"; name = "HTTP example.org (IPv6)"; label = "HTTP example.org (IPv6)"; tags = [ "web" ];
      check = http { host = "example.org"; contains = "hello"; ipv = 6; }; }
    { kind = "active"; name = "HTTP example.org/shop"; label = "HTTP example.org/shop"; tags = [ ];
      check = http { host = "example.org"; url = "shop"; ipv = 4; }; }
    { kind = "active"; name = "API"; label = "the API"; tags = [ ];
      check = http { host = "api.example.org"; port = 8443; ipv = 4; }; }
    { kind = "active"; name = "HTTPS example.org"; label = "HTTPS example.org"; tags = [ ];
      check = http { host = "example.org"; https = true; ipv = 6; }; }
    { kind = "active"; name = "HTTP example.org redirect"; label = "HTTP example.org redirect"; tags = [ ];
      check = http { host = "example.org"; redirectTo = "https://example.org/"; ipv = 4; }; }
    { kind = "active"; name = "SSL example.org"; label = "SSL example.org"; tags = [ ];
      check = { type = "ssl_cert"; version = 2; params = { host = "example.org"; warningDays = 21; }; }; }
    { kind = "passive"; name = "backup"; label = "nightly backup"; tags = [ ]; timeout_minutes = 1560; }
    { kind = "passive"; name = "disk"; label = "disk"; tags = [ ]; timeout_minutes = 180; }
  ];

  # two checks of the same target
  duplicate = eval {
    nixcloud.monitoring = base // {
      targets.active.check_ssh = [ { host = "a.example.org"; } { host = "a.example.org"; port = 22; name = "SSH a.example.org"; } ];
    };
  };

  invalidName = eval { nixcloud.monitoring = base // { targets.passive."daily backup" = { }; }; };

  oldList = eval { nixcloud.monitoring = base // { targets.passive = [ { name = "backup"; } ]; }; };

  rules = example.nixcloud.monitoring.rules;
  services = example.systemd.services;
in
assert lib.assertMsg (rules == expected) "rules differ:\n${builtins.toJSON rules}";
assert lib.assertMsg (failedAssertions example == [ ]) (toString (failedAssertions example));
assert lib.assertMsg (failedAssertions duplicate != [ ]) "duplicate rule names are not detected";
assert lib.assertMsg (failedAssertions invalidName != [ ]) "invalid passive names are not detected";
assert lib.assertMsg (!(builtins.tryEval (builtins.deepSeq oldList.nixcloud.monitoring.rules null)).success)
  "the old list form of targets.passive is accepted";
assert services ? nixcloud-monitoring-register && services ? nixcloud-monitoring-passive-disk;
assert !(services ? nixcloud-monitoring-passive-backup);
assert example.systemd.timers ? nixcloud-monitoring-refresh;
pkgs.runCommandLocal "nixcloud-monitoring-eval" { } "touch $out"
