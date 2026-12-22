# Aeroshift

<img src="./resources/Assets.xcassets/AppIcon.appiconset/icon.png" width="40%" align="right">

Aeroshift is an unofficial fork of [AeroSpace](https://github.com/nikitabobko/AeroSpace), the i3-like tiling window manager for macOS.

## Install

```bash
brew install --cask boredphilosopher96/aeroshift/aeroshift
```

Use the full name. Recent Homebrew versions refuse to load casks from third-party taps that you haven't explicitly trusted.
If `brew upgrade` complains about an untrusted tap, run `brew trust boredphilosopher96/aeroshift` once.

### First run

1. Open Aeroshift. It asks for the Accessibility permission, which macOS requires to move windows of other apps.
2. Turn on Aeroshift in System Settings -> Privacy & Security -> Accessibility. Aeroshift continues automatically, no restart needed.
3. If you don't have a config yet, Aeroshift creates `~/.config/aeroshift/aeroshift.toml` and shows the default shortcuts.

If the toggle is already on, but Aeroshift still asks for the permission (it may happen after an update), click "Ask Again" and turn it on again.

## Docs

- [Guide](./docs/guide.adoc)
- [Commands](./docs/commands.adoc)
- [Goodies](./docs/goodies.adoc)
- [Development Notes](./dev-docs/development.md)

## Build From Source

To build Aeroshift locally:

```bash
mise install
mise run setup
mise run build
```

To run the full local validation path for this repository:

```bash
mise run test
mise run docs
mise run completions
mise run release-ci
```

## Support

Please use Discussions here first:

- [Aeroshift Discussions](https://github.com/Boredphilosopher96/Aeroshift/discussions)

If an issue also reproduces in upstream [AeroSpace](https://github.com/nikitabobko/AeroSpace), mention that in the report.
