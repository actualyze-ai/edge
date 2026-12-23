<p align="center">
  <a href="https://actualyze.ai/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://actualyze.ai/brand/logo-horizontal-dark.svg">
      <img src="https://actualyze.ai/brand/logo-horizontal-light.svg" alt="Actualyze" width="320">
    </picture>
  </a>
</p>

# Actualyze Edge

Release notes and the release verifier for [Actualyze](https://actualyze.ai/) Edge, which runs Actualyze services in your own Kubernetes cluster.

This repository hosts **releases only**. Each release carries its release notes, the reference and digest of the artifact it publishes, and the verifier, `verify-atlas-edge.sh`, as a release asset. The repository holds no source code, container images or Helm charts. Source code is developed in a private repository, and the images and the chart are published to a public container registry.

## What is published

Every artifact is published to the public registry `us-docker.pkg.dev/prod-499023/edge`:

| Artifact | Reference | Release tag here |
| --- | --- | --- |
| Actualyze Operator image | `us-docker.pkg.dev/prod-499023/edge/actualyze-operator` | `operator/v<version>` |
| Actualyze Inference Relay image | `us-docker.pkg.dev/prod-499023/edge/actualyze-inference-relay` | `inference-relay/v<version>` |
| Actualyze Operator Helm chart | `oci://us-docker.pkg.dev/prod-499023/edge/helm/actualyze-operator` | `chart-operator/v<chart-version>` |

Each image is a multi-platform index for `linux/amd64` and `linux/arm64`, signed, with an SPDX SBOM and SLSA build provenance. The chart is signed. The verifier checks all of these.

The Helm chart installs the Actualyze Operator, which then deploys, upgrades and removes the Actualyze services you turn on in Actualyze, including the Actualyze Inference Relay. You never install the relay yourself.

## Verify

Download the verifier from a release, never from this repository's files, and check its SHA-256 before running it. Each release's notes, under "Verify before installing", give the commands that verify that release's own artifact, with the verifier's SHA-256 filled in. To verify the chart and both images in one run, download the verifier from the chart's release, `chart-operator/v<chart-version>`, and pass all three versions:

```sh
curl -fsSLO https://github.com/actualyze-ai/edge/releases/download/chart-operator/v<chart-version>/verify-atlas-edge.sh &&
  [ "$({ sha256sum verify-atlas-edge.sh || shasum -a 256 verify-atlas-edge.sh; } 2>/dev/null | cut -c1-64)" = "<sha256 hex>" ] ||
    { echo "verify-atlas-edge.sh: download or SHA-256 check failed, not running it" >&2; false; } &&
  chmod +x verify-atlas-edge.sh &&
  ./verify-atlas-edge.sh \
    --operator-version <operator-version> \
    --operator-chart-version <chart-version> \
    --air-version <relay-version> \
    --registry us-docker.pkg.dev/prod-499023/edge
```

Take `<sha256 hex>` from that release's notes. The commands are chained with `&&`, so the verifier runs only if the download succeeds and its SHA-256 matches. The check works on Linux and macOS: it uses `sha256sum`, or `shasum -a 256` where there is no `sha256sum`. The verifier needs `cosign`, `oras`, `jq`, and `gh` for the GitHub provenance check.

The verifier resolves each version to a digest, prints it (`resolved <repository>:<tag> -> sha256:<hex>`), and checks that digest. It exits 0 only when every check passes. Before installing, also check that each digest it printed matches the `Digest:` line in the notes of that artifact's release here: `operator/v<operator-version>`, `inference-relay/v<relay-version>` and `chart-operator/v<chart-version>`.

Options:

- `--registry <private-registry>/prod-499023/edge --chart-registry <private-registry>/helm`, in place of the public `--registry`, verifies a private registry mirror.
- `--skip-github-provenance` skips only the GitHub provenance check, for a host that can't reach GitHub. The cosign provenance check still runs.
- `--offline` and `--trusted-root <path>` pass these options to every cosign check, as the Actualyze Operator's restricted-egress settings do, so you can check a mirror exactly as the Operator will.

## Install

Install by the digests the verifier printed, with Helm 3.17 or later, or any Helm 4. In the commands below, `<chart-digest>` and `<operator-digest>` are the `<hex>` part of a printed `sha256:<hex>`, since the command already writes `sha256:`.

```sh
helm install actualyze-operator oci://us-docker.pkg.dev/prod-499023/edge/helm/actualyze-operator@sha256:<chart-digest> \
  --namespace actualyze --create-namespace \
  --set image.tag=<operator-version> --set image.digest=sha256:<operator-digest> \
  --set registration.token=<one-time-registration-token>
```

Install by digest, not by version: a version tag could be moved to other content after you verified it, and a digest can't. The one-time registration token comes from Actualyze when you register an Edge instance on its Edge page.

The chart's README covers private registry mirrors, upgrades, and the key chart values:

```sh
helm show readme oci://us-docker.pkg.dev/prod-499023/edge/helm/actualyze-operator@sha256:<chart-digest>
```

## License

Actualyze Edge is proprietary software © ActualyzeAI, Inc., distributed under the [Actualyze Edge License](LICENSE.txt).
