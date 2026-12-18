# nixcloud.monitoring

![nixcloud.monitoring](logo/nixcloud.monitoring.png)

**nixcloud.monitoring** lets you define health checks for your machines in pure Nix.

Set what to monitor in your NixOS config, run `nixos-rebuild switch`, and get a live status page — no manual check configuration required.

Under the hood, every host renders its complete rule set into one JSON document in the nix store and
registers it with [monitoring.nixcloud.io](https://monitoring.nixcloud.io),
which runs the checks.
Passive checks run on the host itself and push their results to the server — [status.nixcloud.io](https://status.nixcloud.io) shows both live.

* **active** checks run on the server against your host: HTTP, TLS certificates, SSH, ping,
  SMTP, DNS
* **passive** checks run on your host and push their result; useful for backups or anything
  behind NAT or a firewall. The server turns a passive rule CRITICAL when no result arrived in time.

```mermaid
flowchart LR
  subgraph host["your host, e.g. a web or mail server<br/>(NixOS + nixcloud.monitoring)"]
    direction TB
    cfg["targets.active / targets.passive<br/>in configuration.nix"]
    script["passive script<br/>(timer, or nixcloud-monitoring-result)"]
    svc["the services:<br/>HTTP, SMTP, SSH, DNS, …"]
  end

  subgraph server["monitoring.nixcloud.io"]
    direction TB
    rules[("rules and states")]
    checks["active checks"]
  end

  browser["web browser:<br/>your section on<br/>monitoring.nixcloud.io"]

  cfg -- "1 · register: PUT rules<br/>with your API key<br/>(boot, switch, every 6 h)" --> rules
  script -- "3 · passive: POST result" --> rules
  svc <-- "2 · active: checked from outside" --> checks
  checks -- "results" --> rules
  rules -- "4 · websocket:<br/>every change, live" --> browser
```

1. **Register:** the host sends its complete rule set, at boot, on every `nixos-rebuild switch` and every 6 hours
   (the latter also tells the server it is alive). There is nothing to configure on the server.
2. **Active:** the server checks your host from the outside, like a visitor would: is the website up, does the
   mail server answer, is the certificate still valid.
3. **Passive:** the host checks itself and pushes the result: backups, disks, failed units, anything a visitor
   cannot see. No result in time is an alert too.
4. **Live:** the status page is connected by a websocket. Every new result, state change, added or removed rule
   shows up the moment it happens; you never reload the page.

## Setup

First, log in at [monitoring.nixcloud.io](https://monitoring.nixcloud.io) and create an API key in *Preferences*:
**private** (only you see the host's checks) or **public** (everyone who opens your section does). The host needs this
key to register; see [The API key](#the-api-key).

With flakes:

```nix
{
  inputs.nixcloud-monitoring.url = "github:nixcloud/nixcloud.monitoring";
  inputs.nixcloud-monitoring.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, nixcloud-monitoring, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [ nixcloud-monitoring.nixosModules.default ./configuration.nix ];
    };
  };
}
```

Without flakes, import the module file directly:
`imports = [ ./nixcloud.monitoring/nixcloud.monitoring.nix ];`

The configuration, e.g. in `configuration.nix`:

```nix
{
  nixcloud.monitoring = {
    enable = true;
    # apiHost = "https://monitoring.nixcloud.io";       # the default
    apiKeyFile = "/var/lib/secrets/monitoring-api-key"; # read at runtime, never copied to the nix store
    # hostName = config.networking.fqdnOrHostName;   # the default

    targets.active = {
      check_ssl_cert = [
        { host = "example.org"; warningDays = 21; }
      ];
      check_http = [
        { host = "nixcloud.io"; https = true; url = "/main/en"; contains = "individual"; }
        { host = "nixcloud.io"; redirectTo = "https://nixcloud.io/"; }  # port 80 redirects to https
        { name = "lastlog.de"; host = "lastlog.de"; contains = "lastlog"; ipv6 = false; }
      ];
    };

    targets.passive = {
      # results pushed by hand or by other scripts: nixcloud-monitoring-result backup 0 "done"
      backup = { label = "nightly backup"; timeoutMinutes = 26 * 60; };
      # results of a script that runs every `interval`
      root-fs = {
        label = "root filesystem";
        interval = "15min";
        timeoutMinutes = 60;
        script = ''
          p=$(df --output=pcent / | tail -n 1 | tr -d ' %')
          echo "root at $p%|root=$p%"
          [ "$p" -lt 90 ]
        '';
      };
    };
  };
}
```

### The API key

Log in at [https://monitoring.nixcloud.io](https://monitoring.nixcloud.io) with your nixcloud account. Your section is
`https://monitoring.nixcloud.io/<your handle>`; create a key in *Preferences*, in the menu behind your avatar (one per
host is a good idea, so you can revoke them one by one), and put it on the host, outside the nix store:

```sh
install -d -m 700 /var/lib/secrets
install -m 600 /dev/null /var/lib/secrets/monitoring-api-key
printf %s 'obk_private_…' > /var/lib/secrets/monitoring-api-key
```

Not below `/run`: it is a tmpfs, a file put there by hand is gone after the next reboot. With sops-nix or agenix,
use the path they provide (e.g. `config.sops.secrets."monitoring-api-key".path`), they recreate it on every boot.

**The key decides where the rules show up:** everything a host registers with your key appears in your
section. Who sees it is chosen when you create the key: **private** (`obk_private_…`, the default) only you and
the administrators, **public** (`obk_public_…`) everyone who opens your section, without logging in, check output
included. Your section has quotas: 10 hosts, 50 active and 100 passive rules by default; a registration beyond
them is refused with a message in `journalctl -u nixcloud-monitoring-register`. A revoked key stops registrations
and results at once; the host's rules stay until they expire (2 days) or you remove them on the status page.

## How rules are registered and maintained

Rules are not pushed one by one. The module renders the complete rule set of the host into one JSON
document in the nix store and `PUT`s it to `/api/v1/hosts/<hostName>/rules`. The server replaces
everything it knows about that host with it: new rules are added, changed rules updated, rules
missing from the document removed. Changes to active rules take effect on the server right away.

Two units register the rule set:

* `nixcloud-monitoring-register.service` runs at boot and on every `nixos-rebuild switch` that
  changes the rule set, so a rule you remove from the configuration disappears from the server
  right away.
* `nixcloud-monitoring-refresh.timer` registers the same rule set again every 6 hours (randomised by
  up to 15 minutes). This tells the server that the host is still alive.

Passive rules with a `script` get a timer each, `nixcloud-monitoring-passive-<name>.timer`.

### Names and labels

Every rule has a **name**, its key, and a **label**, what the status page shows (the name unless
set). A rule is identified by the host it is registered from and its name, so the same name on
different hosts gives different rules. A rule keeps its state history as long as its name stays;
changing a label keeps it, changing a name starts a new rule.

* passive targets: the attribute name, e.g. `backup` in `targets.passive.backup`; letters, digits,
  `.`, `_` and `-`. It is what `nixcloud-monitoring-result` takes.
* active targets: `name`, or derived from what is checked when unset: `HTTP nixcloud.io/main/en`,
  `SSL example.org`, `SSH example.org:2222`. Two checks of the same target need a `name` on one of them.

    systemctl list-timers 'nixcloud-monitoring-*'
    journalctl -u nixcloud-monitoring-register -u nixcloud-monitoring-refresh

The server records when each host registered last. After 24 hours without a registration the status
page marks the host *stale* (`staleAfterHours` on the server); after 2 days the server deletes the
host and all its rules (`ruleTtlDays`).

A failed registration (server unreachable, invalid parameters) is retried 20 times and then shows up
in the journal of the unit; the rules on the server stay as they were.

### Removing a host for good

Rules are garbage collected automatically: a host that is shut down permanently stops refreshing,
turns *stale* after a day and disappears with all its rules after two days. To remove it right away:

* **before shutting it down**: run `nixcloud-monitoring-deregister` as root. It deletes the host and
  all its rules on the server. It is deliberately not run on shutdown, so a reboot keeps the rules.
* **when it is already gone**: unlock *admin* on the status page with the API key (it is kept in the
  browser only), open one of the host's services and use *forget host*, or *remove rule* for a
  single rule. The same with curl:

      curl -X DELETE -H "Authorization: ApiKey $(cat /var/lib/secrets/monitoring-api-key)" \
        https://monitoring.nixcloud.io/api/v1/hosts/<host>

Setting `nixcloud.monitoring.enable = false` does not deregister the host; its rules expire after two
days. A removed host that still runs registers again with its next refresh, boot or switch.

## Active checks

Every active target takes `host`, `tags` and optionally `name` and `label` (see [Names and labels](#names-and-labels)).
Checks marked *IPv4/IPv6* have `ipv4`/`ipv6` options (both `true` by default); with both
enabled the rule is registered twice, with " (IPv4)" and " (IPv6)" appended to name and label.
Parameters left unset use the server's defaults.

| option | IPv4/IPv6 | parameters |
|---|---|---|
| `check_http` | yes | `https`, `port`, `url`, `contains`, `redirectTo` |
| `check_ssl_cert` | | `port`, `warningDays`, `timeout` |
| `check_ssh` | yes | `port`, `remoteVersion`, `timeout` |
| `check_ping` | yes | `warning`, `critical` (`"<rta ms>,<loss>%"`), `timeout` |
| `check_smtp` | yes | `port`, `certificate` (minimum days), `starttls`, `timeout` |
| `check_dns` | | `server`, `expectedAddress`, `expectAuthority`, `timeout` |

`check_http` follows redirects, also from http to https, and wants a status below 400 at the end.
`https = true` connects with TLS, on port 443 unless `port` is set; the certificate is not verified,
`check_ssl_cert` watches its expiry. `redirectTo = "https://example.org/"` checks the redirect itself
instead: the answer must be a 301, 302, 303, 307 or 308 whose `Location` starts with that URL (the
header name is matched case-sensitively). It cannot be combined with `contains`, and its default
name ends in " redirect", e.g. "HTTP example.org redirect"; with `https` the name starts with "HTTPS".

### Examples

One of each, with the rule names they produce. All of them go into `nixcloud.monitoring.targets.active`.

```nix
# a page over https that must contain a word, and the redirect from http to https
check_http = [
  { host = "nixcloud.io"; https = true; url = "/main/en"; contains = "individual"; }
  # → "HTTPS nixcloud.io/main/en (IPv4)", "HTTPS nixcloud.io/main/en (IPv6)"
  { host = "nixcloud.io"; redirectTo = "https://nixcloud.io/"; ipv6 = false; }
  # → "HTTP nixcloud.io redirect"
];

# WARNING 21 days before the certificate on port 443 expires
check_ssl_cert = [
  { host = "nixcloud.io"; warningDays = 21; }
  # → "SSL nixcloud.io"
];

# an SSH server answers on port 2222
check_ssh = [
  { host = "example.org"; port = 2222; }
  # → "SSH example.org:2222 (IPv4)", "SSH example.org:2222 (IPv6)"
];

# thresholds are "<round trip ms>,<packet loss>%"; defaults "10,2%" and "20,5%"
check_ping = [
  { host = "nixcloud.io"; warning = "100,20%"; critical = "500,60%"; }
  # → "PING nixcloud.io (IPv4)", "PING nixcloud.io (IPv6)"
];

# the mail server on port 25 speaks STARTTLS, its certificate is valid for 14 more days
check_smtp = [
  { host = "mail.lastlog.de"; starttls = true; certificate = 14; ipv6 = false; }
  # → "SMTP mail.lastlog.de"
];

# the name resolves to this address; and the authoritative name server answers for it
check_dns = [
  { host = "nixcloud.io"; expectedAddress = "138.199.157.102"; }
  # → "DNS nixcloud.io"
  { name = "DNS nixcloud.io @gandi"; host = "nixcloud.io"; server = "ns-127-a.gandi.net"; expectAuthority = true; }
];
```

With only one of `ipv4`/`ipv6` left on, the name has no " (IPv4)"/" (IPv6)" suffix. `check_dns` has no IP
version: it asks for any address, so `expectedAddress` with an IPv6 address checks the AAAA record.

The server validates the parameters and answers with an error such as
`HTTP (IPv4): http: port must be an integer in 1..65535`; `journalctl -u nixcloud-monitoring-register`
shows it.

## Passive checks

A passive target has `label`, `tags`, `timeoutMinutes` (default 180) and optionally `script` and
`interval` (default `60min`). The script's exit code is the state (0 OK, 1 WARNING, 2 CRITICAL,
3 UNKNOWN); the first line of its output is `<output>|<perfdata>`.

Results can also be pushed imperatively (as root, the command reads `apiKeyFile`):

    nixcloud-monitoring-result backup 0 "nightly backup finished" "size=12GB"

### A complete example: failed systemd units

CRITICAL as soon as a unit on the host has failed, with the names in the output:

```nix
{
  nixcloud.monitoring.targets.passive.failed-units = {
    label = "failed systemd units";
    tags = [ "system" ];
    interval = "5min";      # the script runs every 5 minutes
    timeoutMinutes = 30;    # no result for 30 minutes (host down, network gone) → CRITICAL
    script = ''
      units=$(systemctl list-units --state=failed --no-legend --plain) || exit 3
      if [ -z "$units" ]; then
        echo "all units running|failed=0"
        exit 0
      fi
      n=$(printf '%s\n' "$units" | wc -l)
      names=$(printf '%s\n' "$units" | cut -d ' ' -f 1 | tr '\n' ' ')
      echo "$n failed: ''${names% }|failed=$n"
      exit 2
    '';
  };
}
```

What happens with it:

* The module registers a passive rule `failed-units` and adds `nixcloud-monitoring-passive-failed-units.timer`,
  first 2 minutes after boot, then every `interval`.
* The script runs as root. The exit code is the state: 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN; any other code
  becomes UNKNOWN with "exit code N:" in front of the output. Here `|| exit 3` turns a failing `systemctl` into
  UNKNOWN instead of a false OK; its error message (stderr is captured too) becomes the output.
* The first line of the output is `<output>|<perfdata>`: the status page shows "2 failed: a.service b.timer",
  `failed=2` is the performance data. `;` and `|` in either part are replaced by `,` and `/`.
* `''${names% }` is `${names% }` in the shell; in a Nix `''` string, `''${` keeps it from being Nix interpolation.
* `PATH` has coreutils, findutils, grep, sed and systemd. Anything else goes in with its store path,
  e.g. `${pkgs.zfs}/bin/zpool status -x` (then the module needs `{ pkgs, ... }:`).
* If the host stops sending (switched off, network down, timer broken), the server turns the rule CRITICAL after
  `timeoutMinutes`. Keep it a few times `interval`, so a single lost result doesn't alert.

Try it by hand and see what was sent:

    systemctl start nixcloud-monitoring-passive-failed-units
    journalctl -u nixcloud-monitoring-passive-failed-units

### Pushing from another service

Without a `script`, any job can push the result itself, e.g. at the end of a backup:

```nix
{
  nixcloud.monitoring.targets.passive.backup = { label = "nightly backup"; timeoutMinutes = 26 * 60; };
  services.borgbackup.jobs.home.postHook = ''
    if [ "$exitStatus" -eq 0 ]; then
      /run/current-system/sw/bin/nixcloud-monitoring-result backup 0 "backup finished"
    else
      /run/current-system/sw/bin/nixcloud-monitoring-result backup 2 "backup failed with exit code $exitStatus"
    fi
  '';
}
```

`timeoutMinutes = 26 * 60` alerts when a daily backup did not report for a day and two hours. The command is in
the system profile, not in the PATH of other services, hence the full path; it must run as root (it reads
`apiKeyFile`), which borgbackup jobs do by default.

## Development

The generated rule set is the read-only option `nixcloud.monitoring.rules`:

    nix eval .#nixosConfigurations.myhost.config.nixcloud.monitoring.rules --json

`nix flake check` evaluates the module with an example configuration (`tests/eval.nix`).

## Protocol

All calls send `Authorization: ApiKey <key>`.

* `PUT /api/v1/hosts/<host>/rules` with `{"rules": [...]}`, every rule either
  `{"kind": "active", "name", "label", "tags", "check": {"type", "version", "params"}}` or
  `{"kind": "passive", "name", "label", "tags", "timeout_minutes"}`; `label` is optional
* `POST /api/v1/results` with `{"host", "name", "state", "output", "perfdata"}`
* `DELETE /api/v1/hosts/<host>` removes a host and all its rules

## Privacy

Using `nixcloud.monitoring` exposes internals:

* security critical data (machine IPv4/IPv6, service/target names)
* personal data (passive checks run on your host, so you have to control what result string is sent)

# Copyright

The license can be found in [LICENSE](LICENSE).

For inquiries, please contact:

* info@nixcloud.io

# Thanks

- [crushedpixel](https://github.com/crushedpixel)
- [aszlig](https://github.com/aszlig)
- [brauner](https://github.com/brauner)
- [seitz](https://github.com/seitz)
- [qknight](https://github.com/qknight)

Among all who didn't make it into this list! Thanks for helping with writing this!
