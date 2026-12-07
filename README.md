# nixcloud.monitoring

![nixcloud.monitoring](logo/nixcloud.monitoring.png)

A NixOS module that registers this host's monitoring rules with an
[obserkat](https://github.com/nixcloud/nixcloud.monitoring-obserkat) server (status.nixcloud.io)
and pushes results of passive checks. The status page shows them live.

* **active** checks run on the server against your host: HTTP, TLS certificates, SSH, ping,
  SMTP, DNS
* **passive** checks run on your host and push their result; useful for backups or anything
  behind NAT or a firewall. The server turns a passive rule CRITICAL when no result arrived in time.

## Setup

```nix
{
  imports = [ ./nixcloud.monitoring/nixcloud.monitoring.nix ];

  nixcloud.monitoring = {
    enable = true;
    # apiHost = "https://status.nixcloud.io";       # the default
    apiKeyFile = "/run/secrets/monitoring-api-key"; # read at runtime, never copied to the nix store
    # hostName = config.networking.fqdnOrHostName;   # the default

    targets.active = {
      check_ssl_cert = [
        { host = "example.org"; warningDays = 21; }
      ];
      check_http = [
        { host = "nixcloud.io"; url = "/main/en"; contains = "individual"; }
        { name = "kotalla.de"; host = "kotalla.de"; contains = "Aktuelles"; ipv6 = false; }
      ];
    };

    targets.passive = [
      # results pushed by hand or by other scripts
      { name = "backup"; timeoutMinutes = 26 * 60; }
      # results of a script that runs every `interval`
      {
        name = "root filesystem";
        interval = "15min";
        timeoutMinutes = 60;
        script = ''
          p=$(df --output=pcent / | tail -n 1 | tr -d ' %')
          echo "root at $p%|root=$p%"
          [ "$p" -lt 90 ]
        '';
      }
    ];
  };
}
```

`nixos-rebuild switch` registers the complete rule set of the host
(`nixcloud-monitoring-register.service`); rules you remove from the configuration disappear from the
server right away. The rules are refreshed every 6 hours (`nixcloud-monitoring-refresh.timer`); the
status page marks a host that did not refresh for a day as *stale*, and the server forgets its rules
after two days.

### Decommissioning a host

Run `nixcloud-monitoring-deregister` (as root) before you shut a host down for good; it removes the
host and all its rules from the server. A host that is already gone can be removed on the status
page: unlock *admin* with the API key, open a service and use *forget host* (or *remove rule* for a
single rule). A host that still runs registers its rules again with its next refresh.

## Active checks

Every active target takes `host`, `tags` and an optional `name` (unique per host, shown on the status
page). Checks marked *IPv4/IPv6* have `ipv4`/`ipv6` options (both `true` by default); with both
enabled the rule is registered twice, with " (IPv4)" and " (IPv6)" appended to the name.
Parameters left unset use the server's defaults.

| option | IPv4/IPv6 | parameters |
|---|---|---|
| `check_http` | yes | `port`, `url`, `contains` |
| `check_ssl_cert` | | `port`, `warningDays`, `timeout` |
| `check_ssh` | yes | `port`, `remoteVersion`, `timeout` |
| `check_ping` | yes | `warning`, `critical` (`"<rta ms>,<loss>%"`), `timeout` |
| `check_smtp` | yes | `port`, `certificate` (minimum days), `starttls`, `timeout` |
| `check_dns` | | `server`, `expectedAddress`, `expectAuthority`, `timeout` |

The server validates the parameters (see `checks/` in obserkat) and answers with an error such as
`HTTP (IPv4): http: port must be an integer in 1..65535`; `journalctl -u nixcloud-monitoring-register`
shows it.

## Passive checks

A passive target has `name`, `tags`, `timeoutMinutes` (default 180) and optionally `script` and
`interval` (default `60min`). The script's exit code is the state (0 OK, 1 WARNING, 2 CRITICAL,
3 UNKNOWN); the first line of its output is `<output>|<perfdata>`.

Results can also be pushed imperatively (as root, the command reads `apiKeyFile`):

    nixcloud-monitoring-result backup 0 "nightly backup finished" "size=12GB"

## Protocol

Both calls send `Authorization: ApiKey <key>`.

* `PUT /api/v1/hosts/<host>/rules` with `{"rules": [...]}`, every rule either
  `{"kind": "active", "name", "tags", "check": {"type", "version", "params"}}` or
  `{"kind": "passive", "name", "tags", "timeout_minutes"}`
* `POST /api/v1/results` with `{"host", "name", "state", "output", "perfdata"}`

## Privacy

Using `nixcloud.monitoring` exposes internals:

* security critical data (machine IPv4/IPv6, service/target names)
* personal data (passive checks run on your host, so you have to control what result string is sent)

# Copyright

The license can be found in [LICENSE](LICENSE).

For inquiries, please contact:

* nixcloud GmbH <info@nixcloud.io>

# Thanks

- [crushedpixel](https://github.com/crushedpixel)
- [aszlig](https://github.com/aszlig)
- [brauner](https://github.com/brauner)
- [seitz](https://github.com/seitz)
- [qknight](https://github.com/qknight)

Among all who didn't make it into this list! Thanks for helping with writing this!
