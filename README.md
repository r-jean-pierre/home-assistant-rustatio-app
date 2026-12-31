# Rustatio Home Assistant App repository

Home Assistant App repository for [Rustatio](https://github.com/takitsu21/rustatio).

**App 1.0.9 · Rustatio 2.21.0** — Home Assistant Ingress, read-only torrent
watch folder, persistent state and selective restart of previously running
torrents.

Repository maintained by **r-jean-pierre**.

## Add this repository

In Home Assistant, go to:

**Settings → Apps → Install app → Repositories**

and add:

```text
https://github.com/r-jean-pierre/home-assistant-rustatio-app
```

Then install **Rustatio**.

The App is distributed as a pre-built multi-architecture image for `amd64` and
`aarch64`, which is the preferred Home Assistant publication model.

## Companion Home Assistant integration — recommended

**Complete the setup with [Rustatio for Home Assistant](https://github.com/r-jean-pierre/home-assistant-rustatio)**,
the companion custom integration maintained by **r-jean-pierre**.

- **This App** runs the Rustatio server and provides its web UI through Ingress.
- **The integration** adds aggregate Home Assistant sensors for managed/running
  torrents, tracker errors, watch-folder files and simulated transfer statistics.

Install the integration through HACS as a **custom Integration repository**:

```text
https://github.com/r-jean-pierre/home-assistant-rustatio
```

The App attempts Supervisor discovery so the integration can find its internal
address automatically. If discovery is unavailable, the integration can also
be configured manually. See `rustatio/DOCS.md` for details.

## Repository layout

```text
.
├── .github/workflows/
│   ├── build-app.yaml
│   ├── builder.yaml
│   └── lint.yaml
├── rustatio/
│   ├── translations/
│   ├── .dockerignore
│   ├── apparmor.txt
│   ├── CHANGELOG.md
│   ├── config.yaml
│   ├── Dockerfile
│   ├── DOCS.md
│   ├── ha-entrypoint.sh
│   ├── icon.png
│   ├── ingress-nginx.conf
│   ├── logo.png
│   └── README.md
├── tests/
│   ├── container-smoke.sh
│   ├── ingress-proxy.sh
│   ├── selective-resume.sh
│   └── watch-discovery.sh
├── CODE_OF_CONDUCT.md
├── CONTRIBUTING.md
├── LICENSE
├── NOTICE.md
├── repository.yaml
└── SECURITY.md
```

## Publishing

The GitHub Actions workflow builds `amd64` and `aarch64` images and publishes a
multi-architecture manifest to:

```text
ghcr.io/r-jean-pierre/home-assistant-rustatio-app:<app-version>
```

The version in `rustatio/config.yaml` is the image tag used by Home Assistant.

After the first successful GitHub Actions build, verify that the GHCR package is
publicly readable so Home Assistant installations can pull it anonymously.

## Upstream relationship

This repository does not modify Rustatio source code. The wrapper image is based
on the pinned upstream Rustatio container and adds only Home Assistant-specific
Ingress, storage, discovery and presentation layers.

See `rustatio/DOCS.md` for user documentation, [CONTRIBUTING.md](CONTRIBUTING.md)
for contribution guidelines and [SECURITY.md](SECURITY.md) for vulnerability
reporting.
