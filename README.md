# 🪻 Bluebonnet

Bluebonnet is my personal bootc image based on **bluefin**. Its build tooling comes from [Universal Blue's image template](https://github.com/ublue-os/image-template) and was last synchronized with [d0875c3](https://github.com/ublue-os/image-template/commit/d0875c37fb10b251854f5ced7ab8e46c5a29bf79).

## Features

- Niri-based Wayland desktop environment and related utilities
- Nautilus Python bindings (`nautilus-python`)
- Nix compatibility
- Tesseract OCR
- Encrypted filesystem support via `gocryptfs`
- Visual Studio Code (on non-DX variants; already included in Bluefin DX)
- [Monaspace](https://github.com/githubnext/monaspace) Nerd Font
- [Sunshine](https://app.lizardbyte.dev/Sunshine)

## Variants

- `bluebonnet` — base image
- `bluebonnet-nvidia-open` — with NVIDIA open drivers
- `bluebonnet-dx` — developer experience (DX) variant
- `bluebonnet-dx-nvidia-open` — DX + NVIDIA open drivers

## Install

```bash
sudo bootc switch ghcr.io/vivienm/<variant>:stable
sudo systemctl reboot
```

## Local builds

Use `just build` to build `bluebonnet:stable` with Podman. Pass a variant name to build it instead, for example `just build bluebonnet-dx-nvidia-open`. The defaults and image metadata are set in `image-template.env`.

Use `just ostree-rechunk` or `just rechunk` to rechunk a local image. Both commands accept the same image name and tag as `just build`.
