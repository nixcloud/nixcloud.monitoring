# Usage:
#   nix-instantiate --eval --strict generateSupportedCommandsJSON.nix
#
# Note: 
#   This implementation is used by nixcloud.monitoring-server/default.nix and each 'nixos-rebuild switch' will reparse nixcloud.monitoring,
#   generate the hashes and start the monitoring-server so it can know which targets are supported and which are not anymore.
#
# Motivation:
#   This program computes the interfaces hashes for active targets in nixcloud.monitoring and whenever you need to create manual tests
#   as /etc/services.nix you need these hashes.
#
with import <nixpkgs> { };
with stdenv.lib;
let
  hashOptions = (import ../nixcloud.monitoring/hash.nix) lib;
  allFiles = filterAttrs (n: v: v == "regular") (builtins.readDir ../nixcloud.monitoring/active);

  allOptions = mapAttrsToList
  (name : _:
    let
      config = {};
      options = (import (../nixcloud.monitoring + "/active/${name}")) {inherit lib; inherit config;};
      optionHash = hashOptions options;
      optionName = head (attrNames options);
    in
    {"name" = optionName; "hash" = optionHash;}
  ) allFiles;
in
  builtins.toJSON allOptions

