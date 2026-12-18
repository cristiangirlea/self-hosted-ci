# Day-to-day entry points. Run from Git Bash or any shell with GNU make; every target is idempotent.
#
# Your values live in config.mk (git-ignored; copy config.mk.example): the GitHub owner, the
# repositories that get runners, and the lab domain. A repository that builds on this one keeps its
# own config file and points at it:  make -C vendor/self-hosted-ci CONFIG=$PWD/config.mk up
CONFIG ?= config.mk
-include $(CONFIG)
CLUSTER ?= lab
# A wildcard name that resolves to 127.0.0.1 (tofu/ can create it in Cloudflare). The default
# resolves nowhere, which is fine: `make verify` resolves the name itself.
DOMAIN  ?= lab.example.test
# Runtime files (TLS certificate, backups); set DATA in the config to keep them elsewhere.
DATA    ?= .data
TLS_DIR := $(DATA)/tls
# Every kubectl call names the cluster explicitly: a stray current-context must never receive these.
KUBECTL := kubectl --context k3d-$(CLUSTER)
# Docker on Windows wants a Windows-style path for a bind mount; MSYS would mangle a POSIX one.
HOST_DATA := $(shell cygpath -m "$(abspath $(DATA))" 2>/dev/null || echo "$(abspath $(DATA))")

# winget installs each portable package into its own folder and adds it to the user PATH; a
# shell opened before `make tools` ran does not have them yet, so add them here as well.
WINGET_PKGS := $(LOCALAPPDATA)/Microsoft/WinGet/Packages
export PATH := $(PATH):$(LOCALAPPDATA)/Programs/lab-tools/bin:$(subst $() $(),:,$(wildcard $(WINGET_PKGS)/*/ $(WINGET_PKGS)/*/*/))

.PHONY: tools wslconfig wsl-cap wsl-cache-task wsl-cache-task-remove up down status tls hello verify lint arc hub-mirror action-cache runner-image runner-node runners runners-lint images-check runners-status fork-approval config-check scrub

# P2, CI runners. Versions pinned here and nowhere else: the controller and scale-set charts move
# together, and the runner image is GitHub's runner plus build tools (runners/image/Dockerfile).
ARC_VERSION    := 0.15.1
ARC_CHART      := oci://ghcr.io/actions/actions-runner-controller-charts
RUNNER_VERSION := 2.338.2
# Bumped whenever runners/image/Dockerfile changes: nodes keep an image they already pulled under
# the same tag, so a rebuild needs a tag they have not seen.
RUNNER_IMAGE   := ci-runner:$(RUNNER_VERSION)-1
# Digests pin what the tags pointed at when they were checked (runner 2026-12-08, dind 2026-09-30),
# so a re-pushed tag cannot change the build. Update the version and the digest together.
RUNNER_DIGEST  := sha256:6d0b2d80d80f143f77dcb676e50920100bbb547e39e883454d57f45ab8c31300
DIND_VERSION   := 29.2.1
DIND_DIGEST    := sha256:68f6d9ab84623d1116c5432a3b924a07ee09960e6129ca1cb03ef14010588cb4
# The one node CI runners use; `make runner-node` taints it so nothing else is scheduled there.
RUNNER_NODE    := k3d-$(CLUSTER)-agent-1
# From config.mk. The repositories whose Linux jobs run here; the GitHub App must be installed on
# each. PUBLIC_REPOS are the public ones among them: a run from a fork's pull request would execute
# a stranger's code on these runners, so `make fork-approval` makes each such run wait for approval.
GITHUB_OWNER   ?=
REPOS          ?=
PUBLIC_REPOS   ?=
RUNNER_NS      := arc-runners
# Each repo's scale set is named $(RUNNER_PREFIX)-<repo>: the chart names its namespaced
# resources after the scale set, so two sets with one name in one namespace collide.
RUNNER_PREFIX  := lab
HELM           := helm --kube-context k3d-$(CLUSTER)
# The releases Flux HelmReleases own, named as helm-controller names them (spec.releaseName, else
# <targetNamespace>-<name>, else <name>): `make arc` and `make runners` leave them alone, so the Helm
# CLI and helm-controller never take turns upgrading one release. FLUX_OWNED is a shell snippet for
# the recipes (so `make -n` does not query the cluster) that sets $owned. When Flux is installed but
# its HelmReleases cannot be listed, the recipe stops: skipping nothing would risk two owners.
# Without Flux (no CRD) $owned is empty. FLUX_RELEASES on the command line replaces the query.
FLUX_NAMES_TMPL := {{range .items}}{{with .spec.releaseName}}{{.}}{{else}}{{with .spec.targetNamespace}}{{.}}-{{end}}{{.metadata.name}}{{end}} {{end}}
ifdef FLUX_RELEASES
FLUX_OWNED = owned=" $(FLUX_RELEASES) "
else
FLUX_OWNED = owned=$$($(KUBECTL) get helmreleases.helm.toolkit.fluxcd.io -A -o go-template='$(FLUX_NAMES_TMPL)' 2>&1) \
  || { if $(KUBECTL) get crd helmreleases.helm.toolkit.fluxcd.io >/dev/null 2>&1; then \
       echo "cannot list Flux HelmReleases, stopping rather than risk two owners: $$owned" >&2; exit 1; fi; \
       owned=; }; owned=" $$owned "
endif

## tools: install the pinned tool versions (winget, plus k3d and sops from GitHub releases).
tools:
	powershell -NoProfile -ExecutionPolicy Bypass -File tools/install.ps1

# From config.mk, all optional: this machine's WSL ceilings (memory as 32GB, a processor count)
# and a swap file path on another drive (I:\WSL\swap.vhdx). WSL's default puts swap in %TEMP%.
WSL_MEMORY     ?=
WSL_PROCESSORS ?=
WSL_SWAP_FILE  ?=
# make keeps the spaces before a trailing comment in a value; the checks below would reject them.
override WSL_MEMORY     := $(strip $(WSL_MEMORY))
override WSL_PROCESSORS := $(strip $(WSL_PROCESSORS))
override WSL_SWAP_FILE  := $(strip $(WSL_SWAP_FILE))
# .wslconfig wants every backslash in a path doubled. The recipe carries the path with / instead
# (Windows make collapses \\ on its way to sh) and tr turns each / back into a backslash.
# $(subst) matches a literal backslash only through a variable.
BS             := \$(strip)
WSL_SWAP_FWD   := $(subst $(BS),/,$(WSL_SWAP_FILE))

## wslconfig: print the .wslconfig that wsl-cap writes: tools/wslconfig with the WSL_* values.
wslconfig:
	@test -z "$(WSL_MEMORY)" || echo "$(WSL_MEMORY)" | grep -qE '^[0-9]+[MG]B$$' || { echo "WSL_MEMORY must look like 32GB or 8192MB, not $(WSL_MEMORY)" >&2; exit 1; }
	@test -z "$(WSL_PROCESSORS)" || echo "$(WSL_PROCESSORS)" | grep -qE '^[1-9][0-9]*$$' || { echo "WSL_PROCESSORS must be a whole number, not $(WSL_PROCESSORS)" >&2; exit 1; }
	@test -z "$(WSL_SWAP_FILE)" || printf '%s\n' '$(WSL_SWAP_FWD)' | grep -qiE '^[a-z]:/[^/].*\.vhdx$$' || { echo 'WSL_SWAP_FILE must be a Windows path ending in .vhdx, not $(WSL_SWAP_FWD)' >&2; exit 1; }
	@sed -e '' $(if $(WSL_MEMORY),-e 's/^memory=.*/memory=$(WSL_MEMORY)/') $(if $(WSL_PROCESSORS),-e 's/^processors=.*/processors=$(WSL_PROCESSORS)/') tools/wslconfig
	@test -z "$(WSL_SWAP_FILE)" || printf 'swapFile=%s\n' '$(WSL_SWAP_FWD)' | sed 's|/|//|g' | tr '/' '\134'

## wsl-cap: write the WSL memory/CPU ceilings (make wslconfig) to .wslconfig. Restarts WSL, which
## stops EVERY Docker container on the machine (they come back only if they have a restart policy).
wsl-cap:
	@test -z "$(WSL_SWAP_FILE)" || test -d "$$(dirname "$$(cygpath -u '$(WSL_SWAP_FWD)')")" || { echo 'the folder for WSL_SWAP_FILE $(WSL_SWAP_FWD) does not exist'; exit 1; }
	@$(MAKE) --no-print-directory -s wslconfig > "$(USERPROFILE)/.wslconfig.new" || { rm -f "$(USERPROFILE)/.wslconfig.new"; exit 1; }
	@# The first backup is the one worth keeping: later runs would only save a copy of our own file.
	@test ! -f "$(USERPROFILE)/.wslconfig" -o -f "$(USERPROFILE)/.wslconfig.bak" || { cp "$(USERPROFILE)/.wslconfig" "$(USERPROFILE)/.wslconfig.bak"; echo "existing .wslconfig saved as .wslconfig.bak"; }
	@echo "containers running now: $$(docker ps -q | wc -l) (all of them stop during the restart)"
	mv "$(USERPROFILE)/.wslconfig.new" "$(USERPROFILE)/.wslconfig"
	wsl --shutdown
	@echo "WSL stopped; Docker Desktop restarts its engine on the next docker command (wait ~30 s)."

## wsl-cache-task: a scheduled task for the current user that drops the WSL VM's page cache every
## 15 minutes while Docker Desktop's distribution runs (tools/wsl-drop-cache.ps1, from this folder).
wsl-cache-task:
	powershell -NoProfile -ExecutionPolicy Bypass -File tools/wsl-cache-task.ps1

## wsl-cache-task-remove: unregister that task.
wsl-cache-task-remove:
	powershell -NoProfile -ExecutionPolicy Bypass -File tools/wsl-cache-task.ps1 -Remove

## up: create the cluster from cluster/k3d.yaml if it does not exist, start it if stopped, wait for Traefik.
up:
	@mkdir -p $(DATA)/backups
	@k3d cluster list $(CLUSTER) >/dev/null 2>&1 || k3d cluster create --config cluster/k3d.yaml --volume "$(HOST_DATA)/backups:/backups@all"
	@k3d cluster start $(CLUSTER) >/dev/null 2>&1 || true
	@# Right after a create or start the API can refuse connections for a few seconds.
	@n=0; until $(KUBECTL) get nodes 2>/dev/null; do n=$$((n+1)); test $$n -le 30 || { echo "the API at k3d-$(CLUSTER) did not answer within 60 s"; exit 1; }; sleep 2; done
	@# k3s installs Traefik a few seconds after the nodes are Ready; `make tls` needs its CRDs.
	@n=0; until $(KUBECTL) get crd tlsstores.traefik.io >/dev/null 2>&1; do n=$$((n+1)); test $$n -le 90 || { echo "Traefik CRDs did not appear within 3 minutes; inspect: $(KUBECTL) -n kube-system get jobs,pods"; exit 1; }; sleep 2; done
	$(KUBECTL) -n kube-system rollout status deploy/traefik --timeout=180s
	kubectl config use-context k3d-$(CLUSTER)

## down: delete the cluster (persistent volumes and the registry's blobs survive in named Docker volumes).
down:
	k3d cluster delete $(CLUSTER)

status:
	k3d cluster list
	$(KUBECTL) get nodes -o wide
	$(KUBECTL) get pods -A

## tls: wildcard certificate from the mkcert local CA, installed as Traefik's default certificate.
tls:
	@mkdir -p $(TLS_DIR)
	@test -f $(TLS_DIR)/wildcard.pem -a -f $(TLS_DIR)/wildcard-key.pem || mkcert -cert-file $(TLS_DIR)/wildcard.pem -key-file $(TLS_DIR)/wildcard-key.pem "*.$(DOMAIN)" "$(DOMAIN)"
	$(KUBECTL) -n kube-system create secret tls lab-wildcard-tls --cert=$(TLS_DIR)/wildcard.pem --key=$(TLS_DIR)/wildcard-key.pem --dry-run=client -o yaml | $(KUBECTL) apply -f -
	$(KUBECTL) apply -k infrastructure/traefik

## hello: the smoke-test application behind the ingress, its hostname filled in from DOMAIN.
hello: lint
	$(KUBECTL) kustomize apps/hello/local | sed 's/hello\.lab\.example\.test/hello.$(DOMAIN)/g' | $(KUBECTL) apply -f -
	$(KUBECTL) -n hello rollout status deploy/hello --timeout=120s

## lint: the hello ingress carries the placeholder host that `make hello` replaces.
lint:
	@grep -q "hello\.lab\.example\.test" apps/hello/local/ingress.yaml || { echo "apps/hello/local/ingress.yaml must use the placeholder hello.lab.example.test"; exit 1; }

## verify: reach the hello app through Traefik over TLS, resolving the name locally (works before DNS exists).
# Windows curl builds use Schannel, which rejects a CA that publishes no revocation list unless told
# otherwise. Recursively expanded, so `curl --version` runs only when this target does.
CURL_FLAGS = $(if $(findstring Schannel,$(shell curl --version 2>/dev/null)),--ssl-revoke-best-effort,)
# Traefik takes a few seconds to load a new default certificate, so the check retries for up to 30 s.
verify: lint
	@n=0; until curl -sS $(CURL_FLAGS) --resolve hello.$(DOMAIN):443:127.0.0.1 --cacert "$$(mkcert -CAROOT)/rootCA.pem" https://hello.$(DOMAIN)/ 2>/dev/null | head -4; do n=$$((n+1)); test $$n -le 15 || { echo "hello.$(DOMAIN) did not answer with the mkcert certificate within 30 s"; exit 1; }; sleep 2; done

## arc: install or upgrade the Actions Runner Controller (the operator; it needs no credentials).
## Helm installs a chart's CRDs but never upgrades them, so the pinned chart's CRDs are applied first
## (server-side, taking over the fields Helm set), from the same pulled archive the upgrade installs.
arc:
	@$(FLUX_OWNED); case "$$owned" in *" arc "*) echo "== arc: owned by a Flux HelmRelease, skipped (change it in git)"; exit 0;; esac; \
	echo "== arc: CRDs, then helm upgrade --install (chart $(ARC_VERSION))"; \
	tmp=$$(mktemp -d) && trap 'rm -rf "$$tmp"' EXIT && \
	$(HELM) pull $(ARC_CHART)/gha-runner-scale-set-controller --version $(ARC_VERSION) --destination "$$tmp" && \
	chart=$$(ls "$$tmp"/*.tgz) && \
	$(HELM) show crds "$$chart" > "$$tmp/crds.yaml" && \
	$(KUBECTL) apply --server-side --force-conflicts -f "$$tmp/crds.yaml" >/dev/null && \
	$(HELM) upgrade --install arc "$$chart" \
	  --namespace arc-systems --create-namespace -f infrastructure/arc/controller-values.yaml --wait --timeout 5m

## hub-mirror: the Docker Hub pull-through cache the runners' dind uses (infrastructure/hub-mirror).
## runner-node first: the Deployment keeps off the node that target labels.
hub-mirror: runner-node
	$(KUBECTL) apply -k infrastructure/hub-mirror
	$(KUBECTL) -n hub-mirror rollout status deploy/hub-mirror --timeout=180s

## runner-image: build the runner image and mirror the Docker daemon image into the cluster
## registry (host side: localhost:5000), both from pinned digests.
runner-image: runners-lint action-cache
	docker build --build-arg RUNNER_VERSION=$(RUNNER_VERSION) --build-arg RUNNER_DIGEST=$(RUNNER_DIGEST) -t localhost:5000/$(RUNNER_IMAGE) runners/image
	docker push localhost:5000/$(RUNNER_IMAGE)
	docker pull docker:$(DIND_VERSION)-dind@$(DIND_DIGEST)
	docker tag docker:$(DIND_VERSION)-dind@$(DIND_DIGEST) localhost:5000/dind:$(DIND_VERSION)
	docker push localhost:5000/dind:$(DIND_VERSION)
	@$(MAKE) --no-print-directory images-check || { echo "put the digest above into runners/values.yaml"; exit 1; }

## action-cache: fetch the actions the workflows of REPOS use into the runner image's build context
## (scripts/action-cache.sh, with gh): jobs then read them from the image instead of downloading
## them from codeload.github.com, which answers runners sharing one address with 429s.
action-cache: config-check
	@scripts/action-cache.sh $(GITHUB_OWNER) runners/image/action-cache $(REPOS)

## runner-node: reserve RUNNER_NODE for runners. Runner pods are privileged (dind), so the node
## they share must hold nothing else; pods already there are evicted to the other nodes.
runner-node:
	$(KUBECTL) label node $(RUNNER_NODE) ci=runners --overwrite
	$(KUBECTL) taint node $(RUNNER_NODE) ci=runners:NoExecute --overwrite

## runners: one runner scale set per repo in REPOS, named lab-<repo>. Needs the github-app secret
## (README, "CI runners"); without it the scale sets could not register, so this stops first.
runners: config-check runners-lint runner-node fork-approval
	@$(KUBECTL) -n arc-systems get deploy -l app.kubernetes.io/part-of=gha-rs-controller -o name 2>/dev/null | grep -q . || { echo "the runner controller is not installed: run make arc first (or, if a Flux HelmRelease owns arc, let Flux install it)"; exit 1; }
	@$(KUBECTL) -n $(RUNNER_NS) get secret github-app >/dev/null 2>&1 || { echo "secret $(RUNNER_NS)/github-app is missing: create it as README.md, CI runners, describes"; exit 1; }
	@# A controller deletes every scale set on another chart major.minor (README, "Upgrading ARC"),
	@# so the sets follow a controller on this one, never lead it.
	@c=$$($(KUBECTL) -n arc-systems get deploy -l app.kubernetes.io/part-of=gha-rs-controller -o go-template='{{range .items}}{{index .metadata.labels "app.kubernetes.io/version"}} {{end}}') || exit 1; \
	  case " $$c" in *" $(basename $(ARC_VERSION))."*) ;; *) echo "the runner controller runs chart $$c- not $(basename $(ARC_VERSION)).x: run make arc first"; exit 1;; esac; \
	  ds=$$($(KUBECTL) -n arc-systems get deploy -l app.kubernetes.io/part-of=gha-rs-controller -o name) || exit 1; \
	  for d in $$ds; do \
	    $(KUBECTL) -n arc-systems rollout status $$d --timeout=120s >/dev/null || { echo "the runner controller's rollout has not finished, so the old one may still run: make arc again"; exit 1; }; \
	  done
	@# An upgrade cannot cancel a deletion: a set on another major.minor, which the controller is
	@# about to delete or is deleting, is waited for until it is gone, then installed again.
	@$(FLUX_OWNED); for r in $(REPOS); do \
	  case "$$owned" in *" runners-$$r "*) echo "== $$r: owned by a Flux HelmRelease, skipped (change it in git)"; continue;; esac; \
	  echo "== $$r"; s=$(RUNNER_PREFIX)-$$r; n=0; \
	  while st=$$($(KUBECTL) -n $(RUNNER_NS) get autoscalingrunnersets.actions.github.com $$s --ignore-not-found -o go-template='{{if .metadata.deletionTimestamp}}deleting{{else}}{{index .metadata.labels "app.kubernetes.io/version"}}{{end}}') || exit 1; \
	        case "$$st" in "") false;; deleting) true;; *) test "$${st%.*}" != "$(basename $(ARC_VERSION))";; esac; do \
	    test $$n -eq 0 && echo "   waiting for $$s ($$st) to be deleted by the controller"; \
	    n=$$((n+1)); test $$n -le 90 || { echo "$$s is still there after 3 minutes (a runner with a running job keeps it): run make runners again once it is gone"; exit 1; }; \
	    sleep 2; \
	  done; \
	  $(HELM) upgrade --install runners-$$r $(ARC_CHART)/gha-runner-scale-set --version $(ARC_VERSION) \
	    --namespace $(RUNNER_NS) -f runners/values.yaml --set githubConfigUrl=https://github.com/$(GITHUB_OWNER)/$$r \
	    --set runnerScaleSetName=$$s || exit 1; \
	  st=$$($(KUBECTL) -n $(RUNNER_NS) get autoscalingrunnersets.actions.github.com $$s --ignore-not-found -o go-template='{{if .metadata.deletionTimestamp}}deleting{{else}}ok{{end}}') || exit 1; \
	  test "$$st" = ok || { echo "$$s is missing after the upgrade (deleted meanwhile): run make runners again"; exit 1; }; \
	done

## fork-approval: hold every fork pull request's workflow run in PUBLIC_REPOS until the owner
## approves it, so no stranger's code reaches these runners unseen. Uses the gh CLI's login.
fork-approval: config-check
	@for r in $(PUBLIC_REPOS); do \
	  echo "== $$r"; \
	  gh api --silent -X PUT repos/$(GITHUB_OWNER)/$$r/actions/permissions/fork-pr-contributor-approval \
	    -f approval_policy=all_external_contributors || exit 1; \
	done

## config-check: the runner targets need to know whose repositories they serve.
config-check:
	@test -n "$(GITHUB_OWNER)" || { echo "GITHUB_OWNER is not set: copy config.mk.example to config.mk and fill it in"; exit 1; }
	@test -n "$(strip $(REPOS))" || { echo "REPOS is empty in config.mk: no repository would get runners"; exit 1; }
	@for r in $(PUBLIC_REPOS); do case " $(REPOS) " in *" $$r "*) ;; *) echo "PUBLIC_REPOS lists $$r, which is not in REPOS"; exit 1;; esac; done

## runners-lint: the image tag in runners/values.yaml must be the one runner-image builds.
runners-lint:
	@test "$$(grep -cE "$(RUNNER_IMAGE)@sha256:[0-9a-f]{64}$$" runners/values.yaml)" -eq 2 || { echo "runners/values.yaml must use $(RUNNER_IMAGE)@sha256:<digest> for both the runner and its init container"; exit 1; }
	@grep -qE "dind:$(DIND_VERSION)@sha256:[0-9a-f]{64}$$" runners/values.yaml || { echo "runners/values.yaml does not use dind:$(DIND_VERSION)@sha256:<digest>"; exit 1; }
	@# dind's mirror must name the Service and namespace infrastructure/hub-mirror creates.
	@grep -qE -- "--registry-mirror=http://hub-mirror\.hub-mirror\.svc\.cluster\.local:5000$$" runners/values.yaml || { echo "runners/values.yaml must point dind at http://hub-mirror.hub-mirror.svc.cluster.local:5000"; exit 1; }
	@grep -qE "^  name: hub-mirror$$" infrastructure/hub-mirror/service.yaml && grep -qE "^namespace: hub-mirror$$" infrastructure/hub-mirror/kustomization.yaml || { echo "infrastructure/hub-mirror must create Service hub-mirror in namespace hub-mirror"; exit 1; }
	@grep -qE "image: registry:[0-9.]+@sha256:[0-9a-f]{64}$$" infrastructure/hub-mirror/deployment.yaml || { echo "infrastructure/hub-mirror/deployment.yaml must pin registry by version and digest"; exit 1; }
	@# The cache stays off the runner node and inside the cluster.
	@grep -qE "operator: NotIn$$" infrastructure/hub-mirror/deployment.yaml && ! grep -qE "tolerations:" infrastructure/hub-mirror/deployment.yaml || { echo "infrastructure/hub-mirror/deployment.yaml must keep its ci NotIn runners affinity and carry no tolerations"; exit 1; }
	@! grep -qE "^ *(type|nodePort|externalIPs):" infrastructure/hub-mirror/service.yaml || { echo "infrastructure/hub-mirror/service.yaml must stay a ClusterIP Service"; exit 1; }

## images-check: the digests runners/values.yaml pins must be what the registry holds under
## those tags (host side: localhost:5000). A mismatch means a rebuild not yet copied into
## values.yaml, or a tag someone pushed over.
MANIFEST_TYPES := application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json
images-check:
	@refs=$$(grep -oE 'registry.localhost:5000/[^ ]+@sha256:[0-9a-f]{64}' runners/values.yaml | sort -u); \
	test -n "$$refs" || { echo "runners/values.yaml pins no image by digest"; exit 1; }; \
	for ref in $$refs; do \
	  img=$${ref#registry.localhost:5000/}; name=$${img%%:*}; tag=$${img#*:}; tag=$${tag%%@*}; want=$${img#*@}; \
	  got=$$(curl -fsSI -H "Accept: $(MANIFEST_TYPES)" http://localhost:5000/v2/$$name/manifests/$$tag | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p'); \
	  test -n "$$got" || { echo "$$name:$$tag: not in the registry (is the cluster up?)"; exit 1; }; \
	  test "$$got" = "$$want" || { echo "$$name:$$tag is $$got in the registry, runners/values.yaml pins $$want"; exit 1; }; \
	  echo "$$name:$$tag $$want"; \
	done

## runners-status: the scale sets, their listeners and any runner pods.
runners-status:
	$(KUBECTL) get autoscalingrunnersets,ephemeralrunners -A
	$(KUBECTL) -n arc-systems get pods
	$(KUBECTL) -n $(RUNNER_NS) get pods

## scrub: fail if any tracked file contains a word from WORDS (one per line, case-insensitive), for
## example the names a private repository that builds on this one must keep out of a public copy.
scrub:
	@test -n "$(WORDS)" || { echo "usage: make scrub WORDS=<file with one word per line>"; exit 1; }
	@scripts/scrub-check.sh "$(WORDS)"
