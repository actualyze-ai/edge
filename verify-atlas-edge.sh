#!/usr/bin/env bash
# verify-atlas-edge.sh — bootstrap verification for Atlas Edge release
# artifacts (atlas-inference-relay task 17.11, spec Req 33.4/33.5).
#
# Verifies, for a given release, before anything is installed:
#   1. Helm chart cosign signature (keyless workflow identity)
#   2. AIR image cosign signature
#   3. AO image cosign signature
#   4. Image index shape: each image tag resolves to an OCI image index
#      carrying exactly linux/amd64 + linux/arm64 (release contract, #7525)
#   5. SBOM attestations on both images (spdxjson predicate) — one verified
#      SBOM per platform child of the image index, matched by child digest
#   6. SLSA build provenance on both images, two legs over the same
#      predicate: the GitHub bundle (gh attestation verify, read from the
#      registry with --bundle-from-oci — never GitHub's API, so a mirror
#      that dropped the provenance referrer fails here) and the cosign
#      bundle, checked with the exact cosign argv the Atlas Operator runs
#      in-cluster (atlas-operator Req 16.5) — a pass here is the evidence
#      that AO with `shared.trust.slsa=true` accepts the release
#   7. Image digest match against the published SHA-256 sidecar
#
# Exit 0 = every check passed (safe to install). Exit 1 = verification
# failed or a prerequisite is missing.
#
# Each tag is resolved to its digest ONCE, and every check runs against that
# digest-pinned reference (`repo@sha256:…`) — never through the mutable tag
# again — so a registry cannot serve one manifest to the platform check and
# another to the signature, SBOM, provenance, or sidecar checks. The resolved
# digest is printed: it is the value to pin.
#
# All signatures are cosign KEYLESS: there is no public key to fetch.
# Trust is anchored in the GitHub Actions OIDC identity of the publishing
# workflow — the certificate identity below pins the exact repository,
# workflow file, and tag-ref class that is allowed to have signed the
# artifact, and the Rekor transparency log provides the audit trail.
#
# Usage:
#   scripts/verify-atlas-edge.sh \
#     --air-version 2.5.0 \
#     --operator-version 1.3.0 \
#     --air-chart-version 2.3.0 \
#     --operator-chart-version 1.1.0 \
#     [--registry ghcr.io/actualyze-ai] [--skip-slsa] [--legacy-single-arch]
#     [--legacy-provenance] [--skip-github-provenance]
#     [--offline] [--trusted-root <path>]
#     [--legacy-image-names]
#
# Any of the four version flags may be omitted to skip that artifact's
# checks (e.g. verifying only an AIR image bump).
#
# --legacy-single-arch accepts an image tag that resolves to a bare
# single-platform manifest instead of the two-platform index — ONLY for
# releases published before multi-arch indexes (#7525). Never pass it for a
# current release: a single-platform tag there is a bad publish or an
# incomplete mirror, and arm64 nodes would fail to pull.
#
# --legacy-provenance skips the cosign provenance leg — ONLY for releases
# published before the cosign-attested provenance bundle (#7536), which
# carry the GitHub bundle alone. Never pass it for a current release: a
# missing cosign bundle there is a bad publish or an incomplete mirror, and
# an AO with `shared.trust.slsa=true` refuses the image.
#
# --skip-github-provenance skips only the gh leg of the SLSA check (and
# drops gh as a prerequisite) for restricted-egress hosts where GitHub —
# which gh needs for its trust root even with --bundle-from-oci — is
# unreachable; the cosign leg, the one that predicts AO, still runs.
# --skip-slsa skips both legs, for mirrors that did not copy the provenance
# referrers at all.
#
# --offline and --trusted-root <path> are passed to every cosign check
# exactly as AO's restricted-egress policy passes them (shared.trust
# .offline / .trustedRoot, atlas-operator Req 16.7): use them to dry-run
# the mirror with the same argv the in-cluster AO will run.
#
# --legacy-image-names verifies the images under the names releases used
# before #13025, atlas-inference-relay and atlas-operator, instead of
# actualyze-inference-relay and actualyze-operator. Only for a release cut
# before the rename.
#
# Prerequisites: cosign, oras, jq; gh (GitHub CLI) for the gh leg of the
# SLSA check.

set -euo pipefail

REGISTRY="ghcr.io/actualyze-ai"
AIR_VERSION=""
OPERATOR_VERSION=""
AIR_CHART_VERSION=""
OPERATOR_CHART_VERSION=""
SKIP_SLSA=false
LEGACY_SINGLE_ARCH=false
LEGACY_PROVENANCE=false
SKIP_GH_PROVENANCE=false
# Restricted-egress passthrough, appended to every cosign invocation in the
# same order as AO's sharedPolicyArgs (apps/operator/src/image-verify.ts).
COSIGN_POLICY_ARGS=()
IMAGE_NAME_PREFIX="actualyze"
# Release contract (#7525): one OCI image index per tag, exactly these
# platform children. Sorted, space-separated, compared as a whole.
REQUIRED_PLATFORMS="linux/amd64 linux/arm64"

OIDC_ISSUER="https://token.actions.githubusercontent.com"
SOURCE_REPO="actualyze-ai/atlas"
IMAGE_IDENTITY_RE="^https://github.com/${SOURCE_REPO}/\.github/workflows/image\.yml@refs/tags/"
CHART_IDENTITY_RE="^https://github.com/${SOURCE_REPO}/\.github/workflows/chart-publish(-platform)?\.yml@refs/tags/"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --air-version) AIR_VERSION="$2"; shift 2 ;;
    --operator-version) OPERATOR_VERSION="$2"; shift 2 ;;
    --air-chart-version) AIR_CHART_VERSION="$2"; shift 2 ;;
    --operator-chart-version) OPERATOR_CHART_VERSION="$2"; shift 2 ;;
    --registry) REGISTRY="$2"; shift 2 ;;
    --skip-slsa) SKIP_SLSA=true; shift ;;
    --legacy-single-arch) LEGACY_SINGLE_ARCH=true; shift ;;
    --legacy-provenance) LEGACY_PROVENANCE=true; shift ;;
    --skip-github-provenance) SKIP_GH_PROVENANCE=true; shift ;;
    --offline) COSIGN_POLICY_ARGS+=(--offline=true); shift ;;
    --trusted-root) COSIGN_POLICY_ARGS+=(--trusted-root "$2"); shift 2 ;;
    --legacy-image-names) IMAGE_NAME_PREFIX="atlas"; shift ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument '$1' (see --help)" >&2; exit 1 ;;
  esac
done

if [ -z "$AIR_VERSION" ] && [ -z "$OPERATOR_VERSION" ] && \
   [ -z "$AIR_CHART_VERSION" ] && [ -z "$OPERATOR_CHART_VERSION" ]; then
  echo "error: nothing to verify — pass at least one --*-version flag (see --help)" >&2
  exit 1
fi

for tool in cosign oras jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' is not on PATH" >&2
    exit 1
  fi
done
if [ "$SKIP_SLSA" = false ] && [ "$SKIP_GH_PROVENANCE" = false ] && ! command -v gh >/dev/null 2>&1; then
  echo "error: 'gh' (GitHub CLI) is required for the gh leg of the SLSA provenance check — install it, or pass --skip-github-provenance (cosign leg only) or --skip-slsa" >&2
  exit 1
fi

PASS=0
FAIL=0

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# ── check primitives ─────────────────────────────────────────────────────────

verify_signature() { # <ref> <identity-re> <label>
  if cosign verify \
    --certificate-oidc-issuer "$OIDC_ISSUER" \
    --certificate-identity-regexp "$2" \
    ${COSIGN_POLICY_ARGS[@]+"${COSIGN_POLICY_ARGS[@]}"} \
    "$1" >/dev/null 2>&1; then
    pass "$3: cosign signature verified"
  else
    fail "$3: cosign signature verification failed for $1"
  fi
}

# Release images are multi-arch image indexes (#7525): the tag must resolve
# to an OCI index carrying exactly linux/amd64 + linux/arm64. A bare
# single-platform manifest — a mistaken single-arch publish, or a mirror that
# kept one platform (docker save/load) — fails here unless
# --legacy-single-arch grandfathers a pre-multi-arch release. Sets
# EXPECTED_CHILDREN to `<digest> <os>/<arch>` per platform child (or
# `<digest> single-manifest`) for the SBOM coverage check; returns non-zero
# after recording the failure when the shape is wrong.
verify_platforms() { # <repo@digest> <media-type> <label>
  local ref="$1" media="$2" label="$3"
  local digest="${1#*@}" platforms
  EXPECTED_CHILDREN=""
  if [ "$media" != "application/vnd.oci.image.index.v1+json" ] && \
     [ "$media" != "application/vnd.docker.distribution.manifest.list.v2+json" ]; then
    if [ "$LEGACY_SINGLE_ARCH" = true ]; then
      echo "  SKIP: $label: platform-set check (--legacy-single-arch: $ref is a single-platform manifest)"
      EXPECTED_CHILDREN="$digest single-manifest"
      return 0
    fi
    fail "$label: $ref resolves to a single-platform manifest ($media), not a ${REQUIRED_PLATFORMS// / + } image index — mis-published or mirrored without every platform (pre-multi-arch release? pass --legacy-single-arch)"
    return 1
  fi
  EXPECTED_CHILDREN="$(oras manifest fetch "$ref" 2>/dev/null \
    | jq -r '.manifests[] | "\(.digest) \(.platform.os // "?")/\(.platform.architecture // "?")"' \
    | sort -u || true)"
  platforms="$(printf '%s\n' "$EXPECTED_CHILDREN" | awk 'NF {print $2}' | sort | tr '\n' ' ' | sed 's/ $//')"
  if [ "$platforms" != "$REQUIRED_PLATFORMS" ]; then
    fail "$label: image index at $ref carries platforms [${platforms:-none}], expected exactly [${REQUIRED_PLATFORMS}]"
    return 1
  fi
  pass "$label: image index carries exactly ${REQUIRED_PLATFORMS// / + }"
}

# One SPDX SBOM is attested per platform child onto the index digest
# (image.yml). A bare `cosign verify-attestation` passes as soon as ANY
# spdxjson attestation verifies, so a mirror that dropped one child's SBOM
# would still pass. Instead, enumerate the verified predicates and require
# the child digests they name to equal the index's platform-child set
# exactly: each SBOM's root image package (the SPDXRef-DOCUMENT DESCRIBES
# target) carries the scanned manifest digest as its SHA256 checksum, which
# image.yml asserts equals the child descriptor the index names. A
# single-manifest tag (--legacy-single-arch) expects exactly one SBOM naming
# that manifest's digest.
#
# Output contract (pinned cosign v3.0.5, fixture-tested in
# verify-atlas-edge.test.sh): one DSSE envelope per line on stdout —
# {payload: base64(in-toto statement), payloadType, signatures} — with the
# SPDX document under the statement's `.predicate`. An empty or undecodable
# set leaves `found` empty and fails closed, naming every child as missing.
verify_sbom() { # <ref> <label> <expected-children>
  local ref="$1" label="$2" expected="$3"
  local attestations found missing extra
  if ! attestations="$(cosign verify-attestation \
      --type spdxjson \
      --certificate-oidc-issuer "$OIDC_ISSUER" \
      --certificate-identity-regexp "$IMAGE_IDENTITY_RE" \
      ${COSIGN_POLICY_ARGS[@]+"${COSIGN_POLICY_ARGS[@]}"} \
      "$ref" 2>/dev/null)"; then
    fail "$label: SBOM attestation missing or unverifiable for $ref"
    return
  fi
  found="$(printf '%s\n' "$attestations" | jq -r '
      .payload | @base64d | fromjson | .predicate
      | (.relationships[] | select(.spdxElementId == "SPDXRef-DOCUMENT" and .relationshipType == "DESCRIBES")
         | .relatedSpdxElement) as $root
      | .packages[] | select(.SPDXID == $root)
      | .checksums[]? | select(.algorithm == "SHA256") | "sha256:" + .checksumValue' 2>/dev/null \
    | sort -u || true)"
  missing="$(comm -23 <(printf '%s\n' "$expected" | awk '{print $1}') <(printf '%s\n' "$found"))"
  extra="$(comm -13 <(printf '%s\n' "$expected" | awk '{print $1}') <(printf '%s\n' "$found"))"
  if [ -z "$missing" ] && [ -z "$extra" ]; then
    pass "$label: SBOM attestations verified and cover every platform child ($(printf '%s\n' "$expected" | wc -l | tr -d ' '))"
    return
  fi
  fail "$label: verified SBOM set does not cover the platform children of $ref"
  printf '%s\n' "$expected" | while read -r child platform; do
    if printf '%s\n' "$missing" | grep -qx "$child"; then
      echo "        missing SBOM for ${platform} child ${child}"
    fi
  done
  for child in $extra; do
    echo "        unexpected SBOM naming ${child} (not a child of the index)"
  done
}

# Release images carry the SLSA provenance predicate in two bundles
# (image.yml, #7536): the GitHub one (`actions/attest-build-provenance`,
# signed by GitHub's own Sigstore instance — only `gh` holds that trust
# root) and a cosign one (`cosign attest --type slsaprovenance1`, public-good
# Sigstore + Rekor). Both are checked: the gh leg reads the bundle from the
# registry the ref names (--bundle-from-oci), not from GitHub's attestation
# API, so a mirror missing the referrer fails rather than passing against
# GitHub's copy, and --no-public-good keeps it from being satisfied by the
# cosign bundle (gh trusts public-good Sigstore too), so each leg proves its
# own bundle is present; the cosign leg is AO's in-cluster check verbatim.
verify_slsa() { # <ref> <label>
  if [ "$SKIP_SLSA" = true ]; then
    echo "  SKIP: $2: SLSA provenance (--skip-slsa)"
    return
  fi
  if [ "$SKIP_GH_PROVENANCE" = true ]; then
    echo "  SKIP: $2: GitHub provenance bundle (--skip-github-provenance)"
  elif gh attestation verify "oci://$1" --repo "$SOURCE_REPO" --bundle-from-oci --no-public-good >/dev/null 2>&1; then
    pass "$2: SLSA build provenance verified"
  else
    fail "$2: SLSA build provenance verification failed for $1"
  fi
  if [ "$LEGACY_PROVENANCE" = true ]; then
    echo "  SKIP: $2: operator cosign provenance check (--legacy-provenance: release predates the cosign bundle, #7536)"
    return
  fi
  # AO's exact argv (apps/operator/src/image-verify.ts buildCosignInvocations;
  # image-verify-parity.structural.test.ts holds the fixture suite's pinned
  # line equal to it): a pass here is the evidence that an AO with
  # shared.trust.slsa=true accepts this image.
  if cosign verify-attestation --new-bundle-format --type slsaprovenance1 \
      --certificate-oidc-issuer "$OIDC_ISSUER" \
      --certificate-identity-regexp "$IMAGE_IDENTITY_RE" \
      ${COSIGN_POLICY_ARGS[@]+"${COSIGN_POLICY_ARGS[@]}"} \
      "$1" >/dev/null 2>&1; then
    pass "$2: SLSA build provenance verified with the operator's cosign check"
  else
    fail "$2: SLSA build provenance not verifiable by the operator's cosign check for $1"
  fi
}

# The SHA-256 sidecar (sibling tag `<tag>-sha256`, scripts/sidecar-tag.mjs)
# carries {"sha256": "<hex>", "subjectTag": "<tag>"} as its config blob.
# Assert it pins the digest the tag resolved to.
verify_sidecar_digest() { # <repo> <tag> <resolved digest> <label>
  local repo="$1" tag="$2" main_digest="$3" label="$4"
  local sidecar_config sidecar_json expected subject
  sidecar_config="$(oras manifest fetch "${repo}:${tag}-sha256" 2>/dev/null | jq -r '.config.digest' || true)"
  if [ -z "$sidecar_config" ] || [ "$sidecar_config" = "null" ]; then
    fail "$label: SHA-256 sidecar not found at ${repo}:${tag}-sha256"
    return
  fi
  sidecar_json="$(oras blob fetch --output - "${repo}@${sidecar_config}" 2>/dev/null || true)"
  expected="$(printf '%s' "$sidecar_json" | jq -r '.sha256' 2>/dev/null || true)"
  subject="$(printf '%s' "$sidecar_json" | jq -r '.subjectTag' 2>/dev/null || true)"
  if [ "$subject" != "$tag" ]; then
    fail "$label: sidecar subjectTag '$subject' does not match tag '$tag' (cross-pinned sidecar?)"
    return
  fi
  if [ "sha256:${expected}" = "$main_digest" ]; then
    pass "$label: manifest digest matches SHA-256 sidecar"
  else
    fail "$label: digest mismatch — registry has ${main_digest}, sidecar pins sha256:${expected}"
  fi
}

# Resolve <repo>:<tag> once. Sets RESOLVED_DIGEST and RESOLVED_MEDIA; returns
# non-zero after recording the failure when the tag does not resolve.
resolve_tag() { # <repo> <tag> <label>
  local descriptor
  RESOLVED_DIGEST=""
  RESOLVED_MEDIA=""
  descriptor="$(oras manifest fetch --descriptor "$1:$2" 2>/dev/null || true)"
  RESOLVED_DIGEST="$(printf '%s' "$descriptor" | jq -r '.digest // empty' 2>/dev/null || true)"
  RESOLVED_MEDIA="$(printf '%s' "$descriptor" | jq -r '.mediaType // empty' 2>/dev/null || true)"
  if [ -z "$RESOLVED_DIGEST" ]; then
    fail "$3: could not resolve manifest for $1:$2"
    return 1
  fi
  echo "  resolved $1:$2 -> ${RESOLVED_DIGEST}"
}

verify_image() { # <name> <version> <label>
  local repo="${REGISTRY}/$1" tag="$2" label="$3" pinned
  echo ""
  echo "=== $label (${repo}:${tag}) ==="
  resolve_tag "$repo" "$tag" "$label" || return 0
  pinned="${repo}@${RESOLVED_DIGEST}"
  verify_signature "$pinned" "$IMAGE_IDENTITY_RE" "$label"
  if verify_platforms "$pinned" "$RESOLVED_MEDIA" "$label"; then
    verify_sbom "$pinned" "$label" "$EXPECTED_CHILDREN"
  fi
  verify_slsa "$pinned" "$label"
  verify_sidecar_digest "$repo" "$tag" "$RESOLVED_DIGEST" "$label"
}

verify_chart() { # <name> <version> <label>
  local repo="${REGISTRY}/helm/$1" tag="$2" label="$3"
  echo ""
  echo "=== $label (${repo}:${tag}) ==="
  resolve_tag "$repo" "$tag" "$label" || return 0
  verify_signature "${repo}@${RESOLVED_DIGEST}" "$CHART_IDENTITY_RE" "$label"
  verify_sidecar_digest "$repo" "$tag" "$RESOLVED_DIGEST" "$label"
}

# ── run ──────────────────────────────────────────────────────────────────────

[ -n "$AIR_VERSION" ] && verify_image "${IMAGE_NAME_PREFIX}-inference-relay" "$AIR_VERSION" "AIR image"
[ -n "$OPERATOR_VERSION" ] && verify_image "${IMAGE_NAME_PREFIX}-operator" "$OPERATOR_VERSION" "AO image"
[ -n "$AIR_CHART_VERSION" ] && verify_chart "atlas-inference-relay" "$AIR_CHART_VERSION" "AIR chart"
[ -n "$OPERATOR_CHART_VERSION" ] && verify_chart "atlas-operator" "$OPERATOR_CHART_VERSION" "AO chart"

echo ""
echo "════════════════════════════════════"
echo "  Passed: ${PASS}  Failed: ${FAIL}"
echo "════════════════════════════════════"

if [ "$FAIL" -gt 0 ]; then
  echo "Verification FAILED — do not install these artifacts."
  exit 1
fi
echo "All verifications passed — safe to install."
