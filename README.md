# packages

The apt repository of Consultologist's tools, served at <https://packages.consultologist.ai>
(suite `stable`, component `main`, amd64).

This repository holds no packages. A GitHub Actions workflow (`publish.yml`) fetches the
GitHub releases of each project listed in `sources.toml`, checks them, rebuilds a signed apt
index with reprepro from nothing, and deploys it to GitHub Pages.

## Install

```sh
sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://packages.consultologist.ai/key.gpg | sudo tee /etc/apt/keyrings/consultologist.gpg >/dev/null
echo "deb [signed-by=/etc/apt/keyrings/consultologist.gpg] https://packages.consultologist.ai stable main" | sudo tee /etc/apt/sources.list.d/consultologist.list
sudo apt update && sudo apt install factoryctl
```

## What is checked

For every non-draft, non-prerelease release tagged `vX.Y.Z` of a listed project, the run
downloads only the `*.deb` files and `SHA256SUMS`, and refuses (failing the whole run, so
Pages keeps the last good site) if a `.deb` is not listed in `SHA256SUMS`, a checksum does not
match, a `.deb`'s `Package:` is not on its source's list, or it is not amd64.

## Adding a project

Add an entry to `sources.toml` (the reader accepts only this shape):

```toml
[[source]]
repository = "Owner/repo"
packages = ["package-name"]
```

The project's releases must carry `<package>_<version>_amd64.deb` files and a `SHA256SUMS`
listing them.

A new release appears at the next daily run (04:17 UTC) or when the `publish` workflow is run
by hand (Actions, Run workflow).

Until a listed project has its first release, the daily run fails with "no source yielded any
package", by design; nothing is deployed and the live site is kept.

GitHub disables scheduled workflows in a public repository after 60 days without repository
activity ("In a public repository, scheduled workflows are automatically disabled when no
repository activity has occurred in 60 days", GitHub's page *Disabling and enabling a workflow*,
read 2026-11-28; what counts as activity is not defined there, *to verify*). This repository
gets few commits, so the daily run may stop silently: run `publish` by hand (Actions, Run
workflow) or re-enable it there, and after any release check that it has run.

## Signing

The secret `APT_SIGNING_KEY` (environment `github-pages`) holds only a signing subkey, with no
passphrase; the primary key stays offline with the owner. `key.gpg` is the public key (primary
and subkey, unarmored).

## Tests

`tests/publish_test.sh` runs `scripts/publish.sh` offline in `ubuntu:26.04` under Docker.
