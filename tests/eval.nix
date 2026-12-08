# Evaluates the module with an example configuration and compares the generated rule set; checks
# that the assertions catch duplicate rule names. No VM, nothing is built besides the result file.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  eval = config: (import "${pkgs.path}/nixos/lib/eval-config.nix" {
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [ module { boot.isContainer = true; system.stateVersion = "26.11"; } config ];
  }).config;

  failedAssertions = config: map (a: a.message)
    (lib.filter (a: !a.assertion && lib.hasPrefix "nixcloud.monitoring:" a.message) config.assertions);

  example = eval {
    nixcloud.monitoring = {
      enable = true;
      apiKeyFile = "/run/secrets/key";
      hostName = "example";
      targets.active.check_http = [
        { host = "example.org"; contains = "hello"; tags = [ "web" ]; }
        { name = "API"; host = "api.example.org"; port = 8443; ipv6 = false; }
      ];
      targets.active.check_ssl_cert = [ { host = "example.org"; warningDays = 21; } ];
      targets.passive = [
        { name = "backup"; timeoutMinutes = 1560; }
        { name = "disk"; script = "echo ok"; }
      ];
    };
  };

  expected = [
    { kind = "active"; name = "HTTP (IPv4)"; tags = [ "web" ];
      check = { type = "http"; version = 3; params = { host = "example.org"; contains = "hello"; ipv = 4; }; }; }
    { kind = "active"; name = "HTTP (IPv6)"; tags = [ "web" ];
      check = { type = "http"; version = 3; params = { host = "example.org"; contains = "hello"; ipv = 6; }; }; }
    { kind = "active"; name = "API"; tags = [ ];
      check = { type = "http"; version = 3; params = { host = "api.example.org"; port = 8443; ipv = 4; }; }; }
    { kind = "active"; name = "SSL"; tags = [ ];
      check = { type = "ssl_cert"; version = 2; params = { host = "example.org"; warningDays = 21; }; }; }
    { kind = "passive"; name = "backup"; tags = [ ]; timeout_minutes = 1560; }
    { kind = "passive"; name = "disk"; tags = [ ]; timeout_minutes = 180; }
  ];

  duplicate = eval {
    nixcloud.monitoring = {
      enable = true;
      apiKeyFile = "/run/secrets/key";
      targets.active.check_ssh = [ { host = "a.example.org"; ipv6 = false; } { host = "b.example.org"; ipv6 = false; } ];
    };
  };

  rules = example.nixcloud.monitoring.rules;
  services = example.systemd.services;
in
assert lib.assertMsg (rules == expected) "rules differ:\n${builtins.toJSON rules}";
assert lib.assertMsg (failedAssertions example == [ ]) (toString (failedAssertions example));
assert lib.assertMsg (failedAssertions duplicate != [ ]) "duplicate rule names are not detected";
assert services ? nixcloud-monitoring-register && services ? nixcloud-monitoring-passive-disk;
assert !(services ? nixcloud-monitoring-passive-backup);
assert example.systemd.timers ? nixcloud-monitoring-refresh;
pkgs.runCommandLocal "nixcloud-monitoring-eval" { } "touch $out"
