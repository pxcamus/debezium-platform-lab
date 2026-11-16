#!/usr/bin/env bash
set -euo pipefail

load_env_file() {
  local file="$1"

  if [[ ! -f "${file}" ]]; then
    return
  fi

  echo "Loading environment from ${file}"

  set -a
  # shellcheck disable=SC1090
  source "${file}"
  set +a
}

load_env_file "deploy/environment/versions.env"
load_env_file ".env"

: "${DPL_DEBEZIUM_VERSION:?DPL_DEBEZIUM_VERSION must be set in deploy/environment/versions.env, .env, or the environment}"
: "${DPL_ENV:=local}"
: "${DPL_DOMAIN:=platform.debezium.local}"
: "${DPL_NAMESPACE:=dmp}"
: "${DPL_IMAGE_TAG:=nightly}"
: "${DPL_IMAGE_TAG_CONDUCTOR:=nightly}"

# load_env_file exports everything it sources; these six may come from the defaults
# above instead, so export them explicitly. Every helmfile call below then inherits
# the same environment rather than repeating a prefix block per invocation.
export DPL_DEBEZIUM_VERSION DPL_ENV DPL_DOMAIN DPL_NAMESPACE DPL_IMAGE_TAG DPL_IMAGE_TAG_CONDUCTOR

HELMFILE=(helmfile --file deploy/helmfile.yaml.gotmpl)

# Charts are not linted individually: helmfile renders every release below, which
# applies the same per-environment values layer the deployment uses, and pipes the
# result through kubeconform. A per-chart loop lived here and validated the charts
# against different values than production, so it was removed.

echo "==> Helmfile lint"
"${HELMFILE[@]}" lint

# --- Release gating ---------------------------------------------------------
#
# The single most valuable invariant in this repo, and the one that was silently
# false for months: `installed:` defaults to TRUE in helmfile, so any release added
# without an explicit gate installs everywhere. A bare checkout once produced 14
# releases — Kafka, Mongo, SQL Server, Apicurio and the rest — where four were
# wanted.
#
# These lists are the contract behind `cp .env.example .env`: that, and nothing
# else, is what a new user gets. Adding a release means deciding which axis gates it
# (DPL_ENV for how, .Values.components for what) and, if it is genuinely part of the
# base, adding it here on purpose.

expected_base=(
  debezium-platform
  ingress-nginx
  kube-prometheus-stack
  opentelemetry-operator
)

installed_releases() {
  local mode="$1"

  # DPL_ENV and DPL_OPERATOR_MODE are pinned rather than inherited: a developer with
  # DPL_ENV=homelab in .env must still get the same verdict CI does.
  #
  # awk over the default table output rather than jq over --output json: awk is in
  # every base image (mawk on Ubuntu, so also under WSL) while jq is an extra install,
  # and this is the only thing in the repo that wanted it. The header check is what
  # buys back jq's stability — if helmfile ever reorders its columns this fails loudly
  # instead of quietly reporting that nothing is installed. Same awk as `just releases`.
  DPL_ENV=local DPL_OPERATOR_MODE="${mode}" "${HELMFILE[@]}" list \
    | awk -F'\t' '
        NR == 1 {
          if ($4 !~ /^INSTALLED/) {
            print "helmfile list columns changed: expected INSTALLED in column 4" > "/dev/stderr"
            exit 1
          }
          next
        }
        $4 ~ /^true/ { gsub(/[[:space:]]+$/, "", $1); print $1 }
      ' \
    | sort
}

assert_releases() {
  local mode="$1"
  shift

  local expected actual
  expected="$(printf '%s\n' "$@" | sort)"
  actual="$(installed_releases "${mode}")"

  if [[ "${actual}" != "${expected}" ]]; then
    echo "DPL_OPERATOR_MODE=${mode}: unexpected release set" >&2
    diff <(echo "${expected}") <(echo "${actual}") \
      --label expected --label actual --unified=99 >&2 || true
    return 1
  fi

  echo "DPL_OPERATOR_MODE=${mode}: $(echo "${actual}" | tr '\n' ' ')"
}

echo "==> Release gating (DPL_ENV=local, no .env overrides)"
assert_releases bundled "${expected_base[@]}"
assert_releases standalone debezium-operator "${expected_base[@]}"

# --- Operator packaging -----------------------------------------------------
#
# The operator ships either as a debezium-platform subchart (bundled) or as its own
# release (standalone) — exactly one, never both, never neither. Those are two
# separate switches that must always disagree, and they drifted before: aws had the
# subchart enabled AND the ungated standalone release, so it installed two operators
# into the same namespace. Counting the rendered Deployment catches that; the release
# check above cannot, because one of the two operators is a subchart.

assert_single_operator() {
  local mode="$1" count

  count="$(DPL_ENV=local DPL_OPERATOR_MODE="${mode}" "${HELMFILE[@]}" template \
    | grep -c 'image: quay.io/debezium/operator' || true)"

  if [[ "${count}" -ne 1 ]]; then
    echo "DPL_OPERATOR_MODE=${mode}: expected exactly 1 operator Deployment, rendered ${count}" >&2
    return 1
  fi

  echo "DPL_OPERATOR_MODE=${mode}: 1 operator"
}

echo "==> Operator packaging is exclusive"
assert_single_operator bundled
assert_single_operator standalone

# --- Per-environment rendering ----------------------------------------------

# Profiles, not venues: `local` is Kind with no TLS, `public` is a real cluster with a
# real domain and cert-manager. `aws` and `hetzner` dropped out when their values files
# were removed in the values consolidation — re-add them here the moment
# deploy/values/dmp/<env>.yaml.gotmpl comes back, or the check below stops covering them.
helmfile_envs=(
  local
  public
  ocp
)

template_helmfile_env() {
  local env="$1"

  # Every environment needs its own dmp values; the rest of the tree is either
  # component-gated (and so not rendered by default) or covered by
  # missingFileHandler. A missing file here is an error rather than a skip — the
  # aws render sat commented out and unnoticed for months because it was a skip.
  local required="deploy/values/dmp/${env}.yaml.gotmpl"
  if [[ ! -f "${required}" ]]; then
    echo "DPL_ENV=${env} is in helmfile_envs but ${required} does not exist" >&2
    return 1
  fi

  echo "Rendering Helmfile with DPL_ENV=${env}"

  DPL_ENV="${env}" "${HELMFILE[@]}" template \
    | kubeconform \
        -schema-location default \
        -ignore-missing-schemas \
        -summary
}

echo "==> Helmfile template environments"
for env in "${helmfile_envs[@]}"; do
  template_helmfile_env "${env}"
done

# --- Example component selections -------------------------------------------
#
# The renders above use no components, so a release that only exists behind a
# component flag is never templated by them. An example is a promise that a given
# profile and component selection works together; render it so it stays true.
#
# The path is absolute on purpose: helmfile resolves --state-values-file relative to
# the helmfile's own directory (deploy/), not to where it is run from.

template_example() {
  local env="$1" components="$2"

  echo "Rendering ${components} with DPL_ENV=${env}"

  DPL_ENV="${env}" "${HELMFILE[@]}" template \
      --state-values-file "$(pwd)/${components}" \
    | kubeconform \
        -schema-location default \
        -ignore-missing-schemas \
        -summary
}

echo "==> Example component selections"
template_example ocp examples/ocp/components.yaml

# The SSO example reads its registrar token, ACME address and SSO secrets from .env.
# Rendering needs them present and well-formed, not real: placeholders stand in so CI
# and a fresh checkout can render it. The cookie secrets are 32 characters because the
# keycloak chart rejects any other length, which is the point of rendering it here.
sso_example_env=(
  DPL_DOMAIN=demo.example.com
  DPL_ACME_EMAIL=ci@example.com
  DPL_GANDI_PAT=placeholder
  DPL_SSO_DMP_CLIENT_SECRET=placeholder-dmp-client-secret
  DPL_SSO_DMP_COOKIE_SECRET=placeholder-cookie-secret-32char
  DPL_SSO_KAFBAT_CLIENT_SECRET=placeholder-kafbat-client-secret
  DPL_SSO_KAFBAT_COOKIE_SECRET=placeholder-cookie-secret-32char
)
(
  export "${sso_example_env[@]}"
  template_example public examples/k3s/platform-sso/components.yaml
)

# --- SSO audience ------------------------------------------------------------
#
# The conductor enforces an audience (oidc.audience in values/dmp/public.yaml.gotmpl),
# and the only thing that puts that audience in a token is the mapper the keycloak
# chart declares on the oauth2-proxy client. If one side is renamed or dropped, the
# UI still loads and every /api/ call returns 401 — nothing fails at deploy time.

assert_sso_audience() {
  local rendered enforced issued

  rendered="$(env "${sso_example_env[@]}" DPL_ENV=public "${HELMFILE[@]}" template \
    --state-values-file "$(pwd)/examples/k3s/platform-sso/components.yaml")"

  enforced="$(grep -A1 'name: QUARKUS_OIDC_TOKEN_AUDIENCE' <<<"${rendered}" \
    | awk '/value:/ { gsub(/"/, "", $2); print $2 }' | sort -u)"
  issued="$(awk '/included.custom.audience:/ { gsub(/"/, "", $2); print $2 }' <<<"${rendered}" | sort -u)"

  if [[ -z "${enforced}" || "${enforced}" != "${issued}" ]]; then
    echo "SSO audience mismatch: conductor enforces '${enforced}', the realm import issues '${issued}'" >&2
    return 1
  fi

  echo "conductor enforces audience '${enforced}', and the realm import issues it"
}

echo "==> SSO audience is issued by the realm that the conductor trusts"
assert_sso_audience
