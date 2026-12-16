# nixcloud.monitoring

![nixcloud.monitoring](logo/nixcloud.monitoring.png)

A NixOS module that registers this host's monitoring rules with
[https://monitoring.nixcloud.io](https://monitoring.nixcloud.io)
and pushes results of passive checks. The status page shows them live.

* **active** checks run on the server against your host: HTTP, TLS certificates, SSH, ping,
  SMTP, DNS
* **passive** checks run on your host and push their result; useful for backups or anything
  behind NAT or a firewall. The server turns a passive rule CRITICAL when no result arrived in time.

## Setup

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
        { name = "kotalla.de"; host = "kotalla.de"; contains = "Aktuelles"; ipv6 = false; }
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
missing from the document removed. Every active rule becomes a nagios check; nagios restarts when
its configuration changed.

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

The server validates the parameters (see `checks/` in obserkat) and answers with an error such as
`HTTP (IPv4): http: port must be an integer in 1..65535`; `journalctl -u nixcloud-monitoring-register`
shows it.

## Passive checks

A passive target has `label`, `tags`, `timeoutMinutes` (default 180) and optionally `script` and
`interval` (default `60min`). The script's exit code is the state (0 OK, 1 WARNING, 2 CRITICAL,
3 UNKNOWN); the first line of its output is `<output>|<perfdata>`.

Results can also be pushed imperatively (as root, the command reads `apiKeyFile`):

    nixcloud-monitoring-result backup 0 "nightly backup finished" "size=12GB"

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
