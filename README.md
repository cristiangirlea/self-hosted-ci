# self-hosted-ci

Run your GitHub Actions jobs on your own machine instead of GitHub's hosted runners: a local
Kubernetes cluster ([k3d](https://k3d.io)) with GitHub's
[Actions Runner Controller](https://github.com/actions/actions-runner-controller) for Linux jobs,
and a hardened Windows runner service for the Windows jobs a Linux cluster cannot run.

Built for one developer's workstation (Windows 11 with Docker Desktop) and tested there daily.
Every piece is declared in a file, every version is pinned, and every `make` target is idempotent,
so the whole thing rebuilds from nothing in about a minute.

- **Linux jobs:** one runner scale set per repository, scaling to zero; a runner pod exists only
  while a job runs and is thrown away after it. Docker-in-Docker, so `services:` containers in
  existing workflows work unchanged.
- **Windows jobs:** [`runners/windows/install-runner.ps1`](runners/windows/install-runner.ps1)
  installs GitHub's runner as a service under a low-privilege account, with the permissions,
  PATH and shell problems of a self-hosted Windows runner already solved
  ([docs/windows-runner.md](docs/windows-runner.md)).
- **The switch:** a workflow opts in with one line and falls back to GitHub's runners when the
  repository variable is absent; OpenTofu writes the variables.

```yaml
runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

## Bring it up

Prerequisites: Windows 11 with Docker Desktop (WSL 2 backend), `kubectl`, `git`, `gh`, and GNU make
(`winget install ezwinports.make`). Everything else is installed at pinned versions by `make tools`.

```bash
cp config.mk.example config.mk   # your GitHub owner, the repositories that get runners, the domain
make tools      # k3d, helm, flux, sops, age, mkcert, opentofu (checksums verified)
make wsl-cap    # once: memory/CPU ceilings for the WSL VM (restarts WSL, stopping every container)
make up         # the cluster from cluster/k3d.yaml, kubectl context k3d-lab
make tls        # a mkcert wildcard certificate as Traefik's default
make hello      # a smoke-test application behind the ingress
make verify     # https://hello.<DOMAIN> through Traefik, the name resolved locally
```

`make wslconfig` prints what `make wsl-cap` writes: `tools/wslconfig` with this machine's
`WSL_MEMORY`, `WSL_PROCESSORS` and `WSL_SWAP_FILE` from `config.mk`. Windows counts the VM's Linux
page cache as used memory, and WSL gives it back only when the VM is idle, which a cluster running
CI seldom is. `make wsl-cache-task` registers a task for your user that drops that cache every 15
minutes, only while Docker Desktop's distribution is running (it never starts WSL); `make
wsl-cache-task-remove` removes it. The task runs `tools/wsl-drop-cache.ps1` from this checkout, so
keep the checkout where it is.

`mkcert -install` (once) makes your browser trust the local CA. For real hostnames in the browser,
point a wildcard such as `*.lab.example.com` at `127.0.0.1`; [`tofu/`](tofu) can create that record
in Cloudflare (`manage_dns = true`).

## Linux runners

The runners authenticate as a GitHub App you create once, by hand, because it is a credential:

1. <https://github.com/settings/apps/new>. Any name and homepage URL; under **Webhook**, clear
   **Active**.
2. **Repository permissions:** Administration **Read and write**; Metadata stays Read-only.
   Nothing else. **Where can this GitHub App be installed:** only on this account.
3. Create it, note the **App ID**, then **Generate a private key**. Keep the `.pem` outside every
   repository.
4. **Install App** on your account, **Only select repositories**: at least every repository in
   `REPOS`. The page it lands on ends in `/settings/installations/<installation id>`.
5. Store it in the cluster (never in git):

   ```bash
   kubectl --context k3d-lab create namespace arc-runners
   kubectl --context k3d-lab -n arc-runners create secret generic github-app \
     --from-literal=github_app_id=<app id> \
     --from-literal=github_app_installation_id=<installation id> \
     --from-file=github_app_private_key=<path to the .pem>
   ```

Then:

```bash
make arc            # the runner controller
make hub-mirror     # the Docker Hub cache the runners' Docker daemons pull through
make runner-image   # GitHub's runner image plus build tools, pushed to the cluster's registry
make runners        # one scale set per repository in REPOS, named lab-<repo>
make runners-status
```

and set each repository's `CI_RUNNER` variable to its scale set's name (`lab-<repo>`), by hand or
with `tofu/` (`ci_runner_repos`, then `GITHUB_TOKEN=$(gh auth token) tofu apply`).

### With Flux

If Flux manages your cluster, it can install the controller and the scale sets instead of `make arc`
and `make runners`, on a fresh cluster or by taking over releases `make` installed (same release
name and storage namespace). Point a Flux Kustomization at [`flux/`](flux): it creates
`arc-controller-values` and `runner-scale-set-values` in `flux-system`, from the same files `make`
reads. Then one HelmRelease for the controller and one per repository:

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata: {name: arc, namespace: flux-system}
spec: {type: oci, interval: 1h, url: oci://ghcr.io/actions/actions-runner-controller-charts}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: arc, namespace: flux-system}
spec:
  interval: 10m
  releaseName: arc                    # the names `make arc` used, so an existing release is taken over
  targetNamespace: arc-systems
  storageNamespace: arc-systems       # where Helm keeps the release; must match, or Flux installs a second one
  install: {createNamespace: true}
  upgrade: {crds: CreateReplace}      # Helm never upgrades CRDs by default; a chart bump can change them (0.15 did)
  chart:
    spec:
      chart: gha-runner-scale-set-controller
      version: 0.15.1
      sourceRef: {kind: HelmRepository, name: arc}
  valuesFrom:
    - {kind: ConfigMap, name: arc-controller-values, valuesKey: values.yaml}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: runners-my-repo, namespace: flux-system}
spec:
  interval: 10m
  dependsOn: [{name: arc}]            # the scale-set chart needs the controller and its CRDs
  releaseName: runners-my-repo
  targetNamespace: arc-runners
  storageNamespace: arc-runners
  install: {createNamespace: true}
  chart:
    spec:
      chart: gha-runner-scale-set
      version: 0.15.1
      sourceRef: {kind: HelmRepository, name: arc}
  valuesFrom:
    - {kind: ConfigMap, name: runner-scale-set-values, valuesKey: values.yaml}
  values:
    githubConfigUrl: https://github.com/<owner>/my-repo
    runnerScaleSetName: lab-my-repo
```

Once a HelmRelease owns a release, `make arc` and `make runners` skip it (matched by the release
name helm-controller uses: `spec.releaseName`, else `<targetNamespace>-<name>`, else `<name>`), and
they stop with an error when Flux is installed but its HelmReleases cannot be listed, so the Helm
CLI and helm-controller never take turns upgrading one release.

The ConfigMaps carry `reconcile.fluxcd.io/watch: Enabled`, so helm-controller (Flux 2.5 or later)
upgrades a release as soon as a value changes, not at its next interval. `make runner-node`,
`make runner-image` and `make fork-approval` stay make targets: they act on a node, the registry
and GitHub, not on Kubernetes objects Flux could own; on a fresh cluster run `make runner-node`
before the scale sets and the Docker Hub cache, or the runner pods have nowhere to go and the
cache's volume may be tied to the runner node.

### Upgrading ARC

The controller and the scale sets run one chart version, `ARC_VERSION`. A controller **deletes**
every scale set whose chart has another major.minor: its listener goes at once, so it takes no new
job; a runner in the middle of a job keeps its pod until the job ends; then the set is unregistered
on GitHub and gone until a Helm upgrade (or Flux's drift detection) creates it again on the new
version. An upgrade cannot cancel a deletion that is under way.

So upgrade when no job runs, the controller first and then every scale set: `make arc`, then `make
runners`. `make runners` stops while the controller is on another major.minor than `ARC_VERSION`,
waits (up to 3 minutes) for each of its sets that is still on the old one to be deleted, installs it
again, and stops if a set is missing afterwards; run it again in either case. `make runners-status`
then shows every set.

With Flux, move both HelmReleases' chart versions in one change. A set upgraded while it was being
deleted comes back at its next reconcile when its HelmRelease has drift detection (`driftDetection:
{mode: enabled}`); without it, `flux reconcile helmrelease <name> --force`.

`make arc` applies the new chart's CRDs before the controller; with Flux, `upgrade.crds:
CreateReplace` on the controller's HelmRelease does it. A second controller beside the old one is
not a way to test first: the scale-set chart refuses to mix a cluster-wide controller with
single-namespace ones.

If the controller's rollout fails after the CRDs moved, check which controller runs (`kubectl
--context k3d-lab -n arc-systems get deploy,pods`), fix the cause and run `make arc` again.
`make runners` stops until the controller on the new version has finished rolling out.

### Actions come from the image

Every job starts by downloading the actions its workflow uses (`actions/checkout` and the rest)
from codeload.github.com, without credentials. Runners behind one home address that start together
share that anonymous limit, and a job fails with `429 (Too Many Requests)` before its first step.
`make runner-image` therefore runs `make action-cache` first: `scripts/action-cache.sh` reads the
workflows of every repository in REPOS (default branch, with `gh`, so the calls are authenticated
and made once per build), resolves each action to its commit and puts the archives in
`runners/image/action-cache/` (ignored by git), which the image copies to the folder
`ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE` names. The runner looks there first; an action that is not
there, for example after a workflow moved to a newer version, is downloaded as before. Rebuild the
image (a new tag, as always) when workflows change their actions. The script reads `uses:` lines,
so a `{ uses: ... }` flow mapping is missed, and an action that a composite action uses in turn is
not fetched: both are downloaded at run time, as before.

### Docker Hub images are cached

Each runner pod's Docker daemon starts empty and is thrown away with the pod, so a job that pulls
`golang` or starts a `postgres` service would download it again every run. `make hub-mirror` (or a
Flux Kustomization pointing at [`infrastructure/hub-mirror`](infrastructure/hub-mirror)) runs a
pull-through cache for Docker Hub inside the cluster, on a persistent volume and never on the
runner node, and `runners/values.yaml` gives dind `--registry-mirror` for it. The first pull of an
image goes to Docker Hub through the cache; later jobs get it from the volume, and the cache asks
Docker Hub only whether a tag moved. Content is deleted 30 days after it was cached. When the cache
does not answer (not installed, or down), dockerd pulls from Docker Hub directly; a cache whose
disk is full fails the pull instead, and its volume has no size limit, so watch the disk.

It covers Docker Hub only: `ghcr.io`, `mcr.microsoft.com` and other registries are pulled as
before. A `docker-container` buildx builder (the default of `docker/setup-buildx-action`) does not
use the daemon's mirror either; give it one in its BuildKit config (`[registry."docker.io"]`,
`mirrors = ["hub-mirror.hub-mirror.svc.cluster.local:5000"]`, `http = true` for that host) or use
`driver: docker`.

### Pushing images from CI

A job on these runners can build an image and push it to the cluster's own registry, under the
same name the nodes pull it by:

```yaml
- run: |
    docker build -t registry.localhost:5000/my-app:${{ github.sha }} .
    docker push registry.localhost:5000/my-app:${{ github.sha }}
```

`docker/setup-buildx-action` creates a `docker-container` builder by default, which runs its
own BuildKit and does not see the daemon's insecure-registry setting: both `FROM
registry.localhost:5000/...` and `--push` then fail with "server gave HTTP response to HTTPS
client". Tell it the registry is plain HTTP (or use `driver: docker`):

```yaml
- uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
  with:
    # BuildKit runs privileged and comes from Docker Hub: pin it by digest.
    driver-opts: image=moby/buildkit:v0.33.1@sha256:cec9f139f45e93c5c69c60f8b07cfad9f43f4ef6b6a6cd917527fea5ff2e3dea
    buildkitd-config-inline: |
      [registry."registry.localhost:5000"]
        http = true
```

curl (7.85 and later) answers every `*.localhost` name with loopback itself (RFC 6761) and never
asks DNS, so a job's `curl http://registry.localhost:5000/v2/...` fails with "Couldn't connect"
while `docker push` works. Give it the address: `--resolve registry.localhost:5000:$(getent
ahostsv4 registry.localhost | awk 'NR==1 {print $1}')`. On every release the smoke test
([shci-smoke-test](https://github.com/cristiangirlea/shci-smoke-test)) checks a push with `docker
build`, a pull by digest, this buildx setup and the curl workaround.

The registry has no authentication: any job can push any tag, including the runners' own
`ci-runner` and `dind` images, which is why `runners/values.yaml` pins those by digest (`make
images-check` compares them with the registry). Deploy your own images by digest too
(`registry.localhost:5000/my-app@sha256:...`).

## Security model

Runners execute whatever a workflow says, so who can reach them matters more than anything else.

- **Runner pods are privileged** (Docker-in-Docker). They get a node of their own (`make
  runner-node` labels and taints it), so a job that escapes its container finds no controller, no
  listener holding the App key and no application beside it.
- **Public repositories** reach these runners only behind fork approval: list them in
  `PUBLIC_REPOS` and `make runners` first sets every fork pull request's run to wait for your
  approval (`make fork-approval`). Keep workflows that skip forks' pull requests as well.
- **The Windows runner has no container around its jobs**, so it serves private repositories only
  (the script refuses a public one), and only for code you have merged: keep Windows jobs off pull
  requests, which may come from branches you have not reviewed.
- **The App key** can change settings, collaborators and branch protection on every repository the
  App is installed on: install it only on your own repositories. If the key may have leaked,
  delete it in the App's settings, generate a new one and recreate the `github-app` secret.
- **Everything the cluster publishes** (80, 443, the API on 6443, the registry on 5000) is bound
  to 127.0.0.1: the registry has no authentication. Every `kubectl` call names the cluster's
  context, so another cluster in your kubeconfig never receives these manifests.
- **Inside the cluster the registry is writable by every pod**, CI jobs included, and it holds
  the runners' own images. Anything privileged pulls from it by digest, never by tag alone
  (`make images-check`); its volume survives `make down`, so a replaced tag would outlive the
  cluster.
- **The Docker Hub cache** answers only inside the cluster (a ClusterIP Service) and only pulls:
  it refuses pushes, and its pod never runs on the runner node. Its files, like every persistent
  volume here, live in the `k3d-<cluster>-storage` Docker volume, which k3d mounts on every node,
  the runner node included: a job that escapes to its node could rewrite what the cache serves to
  later jobs. Pull images by digest where that matters, as for the cluster's registry.

## Windows runner

```powershell
# elevated PowerShell, as yourself (gh must be logged in)
.\runners\windows\install-runner.ps1 -Owner <owner> -Repo <private repo>
```

then set `CI_RUNNER_WINDOWS` (tofu: `ci_runner_windows_repos`) and use
`runs-on: ${{ vars.CI_RUNNER_WINDOWS || 'windows-latest' }}` with `defaults: run: shell: bash`.
What the script does and why is in [docs/windows-runner.md](docs/windows-runner.md).

## Building on it from a private repository

Keep your names, decisions and real values in a private repository, and this one as a git
submodule pinned to a tag:

```bash
git submodule add https://github.com/<owner>/self-hosted-ci vendor/self-hosted-ci
make -C vendor/self-hosted-ci CONFIG=$PWD/config.mk DATA=$PWD/.data up
```

The tofu modules can be called from your own root (`source = "./vendor/self-hosted-ci/tofu/modules/github-runner-vars"`).
Fix reusable things here first, tag, then move the submodule: editing the same files in two
places drifts within weeks. `make scrub WORDS=<private word list>` fails if any tracked file or
commit message here contains a word from your list, for example the names of your private
repositories, before you push a change made from the private side.

## How releases are checked

Every tag is checked before it is used: a fresh clone of the tag, given only the three settings of
`config.mk`, brings up a runner set for the public
[shci-smoke-test](https://github.com/cristiangirlea/shci-smoke-test) repository, whose one workflow
must then run on it; the runner set is removed afterwards. The
[runs](https://github.com/cristiangirlea/shci-smoke-test/actions) are the record. That repository's
workflow is manual-only and its fork pull requests need approval, so it is safe to keep public.

This covers the Linux runners. The Windows runner is checked by the next Windows job of a
repository that uses it; an installed runner keeps the script version it was installed with, so
re-run `install-runner.ps1` (elevated) when a release changes it: a re-run repairs in place.

## Layout

| Path | What lives there |
|---|---|
| `cluster/k3d.yaml` | the cluster: one server, two agents, the image registry, ports, volumes |
| `infrastructure/` | Traefik's default TLS certificate, the runner controller's values, the Docker Hub cache |
| `runners/` | the scale set values (one file for every repository), the runner image, the Windows runner |
| `apps/hello/` | the smoke-test application |
| `tofu/` | modules for the repository variables and the DNS record, and an example root |
| `tools/` | the pinned tool installer, the WSL limits and the WSL cache task |
| `scripts/` | `scrub-check.sh` |
| `config.mk.example` | the values `make` reads from your `config.mk` |

## Licence

Apache-2.0, see [LICENSE](LICENSE).
