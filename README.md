# Garry's Mod Pterodactyl Egg

Docker image + Pterodactyl egg for hosting Garry's Mod dedicated servers.

Image: `ghcr.io/unknown-gd/docker-source-gmod:latest`

## Features

- automatic git addon clone/update via `addons.yml` (auth for GitHub/GitLab/Bitbucket)
- game branch selector (`public`, `dev`, `x86-64`)
- runtime architecture switch (`GMOD_ARCH=0|1`, where `1` = x64)
- optional SteamCMD validate on every start (`AUTO_UPDATE`)
- physics engine selector (`havok`, `jolt`, `box3d`, `rubikon`) with clean switches back to stock
- HTTP client selector (`gmod`, `chttp`, `reqwest`)
- panel-toggled binary modules (HolyLib, workshop, crashcapture, …)
- HolyLib source selector (`release` or `nightly` from latest Actions artifact)
- empty workshop / GSL token vars are omitted from startup (no argv shifting)

## Layout

| Path | Role |
| --- | --- |
| `entrypoint.sh` | container start: update, addons, physics, modules, exec srcds |
| `lib/gmod.sh` | pure helpers (startup sanitize, addon naming, reconcile plans) |
| `init_cmd.sh` | Pterodactyl startup command template |
| `install_cmd.sh` | Pterodactyl install script |
| `egg-garrysmod.json` | importable egg (kept in sync with the scripts above) |
| `tests/run.sh` | seam unit tests for `lib/gmod.sh` |

## Tests

```bash
bash tests/run.sh
```

## Publish

On every push to `main`, GitHub Actions builds and pushes:

- `ghcr.io/unknown-gd/docker-source-gmod:latest`
- `ghcr.io/unknown-gd/docker-source-gmod:sha-<commit>`

## `addons.yml`

Created on first boot at `/home/container/addons.yml` if missing. Example:

```yaml
addons:
  - url: https://github.com/Pika-Software/glua-patches.git
  - url: https://github.com/user/private-addon
    branch: main
    name: my-addon
    auth:
      type: github
      token: env:GITHUB_TOKEN
```

## Notes

- HolyLib on 32-bit (`public` / `dev`) installs `ghostinj.dll` and appends `-usegh` when needed.
- HolyLib `nightly` pulls the latest non-expired Actions artifact via [`nightly.link`](https://nightly.link/).
- Leaving `jolt` / `box3d` triggers a SteamCMD validate so stock Havok physics is restored.
- Rubikon requires the `dev` game branch.
