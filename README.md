# nix-bootstrap

Bootstrap script for provisioning a new NixOS host from a live installer session.

## Prerequisites

- The target host's configuration must already exist in the nix-config repo (`hosts/<hostname>/`)
- `NIX_CONFIG_DIR` must be set in `hosts/<hostname>/default.nix` (e.g. `/home/taylor/nix-config`)
- Run from a NixOS live installer with the target disk mounted at `/mnt`
- The flake's inputs must be fetchable from the live installer. nix-config takes `nixman` from `github:taylor-giles/nixman`; git/gh credentials are only used by git, not by nix, so that repo has to be public (or nix given an `access-tokens` entry)
- `flake.lock` must be committed with the `nixman` entry
- The repo must follow nixman's default layout (`hosts/<hostname>/`, `age-key.pub`, `hardware-configuration.nix`): the script hardcodes those names, so it ignores `programs.nixman.paths`

## Usage

```sh
./bootstrap.sh <hostname>
```

The script prompts for the repo URL. If the repo isn't reachable without credentials and the URL is on github.com, it runs `gh auth login` using GitHub's device flow and `gh auth setup-git`. The login is copied to `~/.config/gh/hosts.yml` of the user whose home contains the config checkout.

## What it does

1. Clones the nix-config repo at `<repo-url>` and runs `nixos-install`
2. Sets passwords for all normal users
3. Generates an age keypair for agenix — private key written to `/mnt/etc/age/host.key`, public key committed to `hosts/<hostname>/age-key.pub`
4. Commits hardware config and age key to a branch named `<hostname>-bootstrap` and pushes it

After the script completes:
- Merge `<hostname>-bootstrap` into master on the remote
- Reboot into the installed system
- On an existing host, run `nixman reencrypt` to grant the new host access to secrets, then push
- On the new host, run `nixman update`

> **Note:** The new host cannot decrypt agenix secrets until `nixman reencrypt` has been run on an existing host and the result pushed and pulled.
