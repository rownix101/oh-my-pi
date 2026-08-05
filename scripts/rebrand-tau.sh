#!/usr/bin/env bash
# Rebrand oh-my-pi -> oh-my-tau (batch, idempotent).
#
# Safe to re-run after `git fetch upstream && git merge upstream/main` to
# re-apply the fork identity. Exclusions:
#   - MODULE.bazel(.lock): bazel module name stays "oh-my-pi" (never user-visible,
#     renaming would invalidate the generated lock).
#   - crates/vendor/: vendored upstream code; contains OpenMP tokens
#     (OMP_NUM_THREADS/OMP_THREAD_LIMIT) that must NOT be renamed.
#   - bazel/patches/: OpenMP bindings.
# Word-level seds (omp/OMP/OMP_/PI_) skip the exclusions; scope/prose seds
# (oh-my-pi, @oh-my-pi, Oh My Pi) apply everywhere except MODULE.bazel(.lock)
# and crates/vendor/.
set -euo pipefail
cd "$(dirname "$0")/.."

log() { printf '\033[36m[rebrand]\033[0m %s\n' "$*"; }

# ---------- 1. file / directory renames ----------
ren() { if [ -e "$1" ]; then git mv "$1" "$2"; log "renamed $1 -> $2"; fi; }
ren .omp .tau
ren scripts/link-omp.sh scripts/link-tau.sh
ren packages/coding-agent/scripts/omp packages/coding-agent/scripts/tau
ren packages/coding-agent/scripts/omp.ts packages/coding-agent/scripts/tau.ts
ren python/omp-rpc python/tau-rpc
ren python/tau-rpc/src/omp_rpc python/tau-rpc/src/tau_rpc
ren python/tau-rpc/tests/omp_rpc python/tau-rpc/tests/tau_rpc
ren packages/coding-agent/src/discovery/omp-extension-roots.ts packages/coding-agent/src/discovery/tau-extension-roots.ts
ren packages/coding-agent/src/discovery/omp-plugins.ts packages/coding-agent/src/discovery/tau-plugins.ts
ren packages/coding-agent/src/internal-urls/omp-protocol.ts packages/coding-agent/src/internal-urls/tau-protocol.ts
ren packages/coding-agent/src/task/omp-command.ts packages/coding-agent/src/task/tau-command.ts
ren packages/coding-agent/test/discovery/omp-plugins.test.ts packages/coding-agent/test/discovery/tau-plugins.test.ts
ren packages/coding-agent/test/internal-urls/omp-protocol.test.ts packages/coding-agent/test/internal-urls/tau-protocol.test.ts
ren packages/metaharness/agent/omp_local.py packages/metaharness/agent/tau_local.py

# ---------- 2. text replacement pass ----------
# ALL: everything tracked except bazel module files.
# ROOTS: additionally excluding vendored/OpenMP code (word-level seds only).
ALL=$(git ls-files | grep -vE '^(MODULE\.bazel|MODULE\.bazel\.lock)$')
ROOTS=$(printf '%s\n' "$ALL" | grep -vE '^(crates/vendor/|bazel/)')

apply() { # $1 = sed -E program; remaining args = files
	local prog=$1
	shift
	local f
	for f in "$@"; do
		[ -f "$f" ] || continue
		if grep -qI . "$f" 2>/dev/null; then
			sed -i -E "$prog" "$f"
		fi
	done
}

UPSTREAM='__CAN1357_OH_MY_PI__'
SH='__OMP_DOT_SH__'

# Protect upstream URLs + omp.sh site before any oh-my-pi/omp replacement.
apply "s|can1357/oh-my-pi|$UPSTREAM|g; s|omp\.sh|$SH|g" $ALL

# Pass A: specific package renames (before the generic scope swap).
apply "s|@oh-my-pi/pi-coding-agent|@oh-my-tau/tau|g; s|@oh-my-pi/omp-stats|@oh-my-tau/tau-stats|g" $ALL
# Pass A2: underscore/hyphen identifiers the word sed cannot catch.
apply "s|omp_rpc|tau_rpc|g; s|omp_local|tau_local|g; s|__omp_worker_|__tau_worker_|g; s|__ompPromise|__tauPromise|g; s|ompPr|tauPr|g; s|ompshare|taushare|g; s|ompGroupTitle|tauGroupTitle|g; s|resolveOmpCommand|resolveTauCommand|g; s|OmpCommand|TauCommand|g; s|oh-my-pi/pi:|oh-my-tau/tau:|g" $ALL

# Pass B: npm scope swap.
apply "s|@oh-my-pi/|@oh-my-tau/|g; s|@oh-my-pi|@oh-my-tau|g" $ALL

# Pass C1: prose branding — everywhere (vendored code has none).
apply "s|Oh My Pi|Oh My Tau|g; s|oh-my-pi|oh-my-tau|g" $ALL

# Pass C2: word-level seds — product roots only (skip OpenMP vendored code).
apply "s|\bOMP_|TAU_|g; s|\bPI_|TAU_|g; s|\bOMP\b|TAU|g; s|\bOmp\b|Tau|g; s|\bomp\b|tau|g" $ROOTS
# Omp-prefixed public classes and identifiers (OmpType, OmpErrors, OmpBridge,
# isOmpTool, listOmpExtensionRoots, ...) -> Tau*. No leading \b: catches
# line-start and mid-word brand identifiers alike (audited: every [a-z]Omp hit
# is brand).
apply "s|Omp([A-Za-z][A-Za-z0-9]*)\b|Tau\1|g" $ROOTS
# Underscore identifiers in native crates (omp_dir, omp_install_tokio_runtime) —
# crates/vendor is excluded, pi-* crates have no OpenMP tokens.
NATIVE=$(printf '%s\n' "$ALL" | grep -E '^crates/pi-(natives|shell|iso)/')
apply "s|omp_|tau_|g" $NATIVE

# Restore protected strings.
apply "s|$UPSTREAM|can1357/oh-my-pi|g; s|$SH|omp.sh|g" $ALL

# Pass D: fork ownership — flip the fork's own repo/install links to
# oh-my-tau/tau. Upstream attribution stays (changelog history, fork-of-Pi
# paragraph, pr:// demo capture).
apply "s|can1357/oh-my-pi|oh-my-tau/tau|g" scripts/install.sh scripts/ci-update-brew-formula.ts .github/SECURITY.md .github/ISSUE_TEMPLATE/config.yml
sed -i -E '/pr:\/\/can1357|badlogic/!s|can1357/oh-my-pi|oh-my-tau/tau|g' README.md

log "done. remaining brand tokens:"
grep -rn --binary-files=without-match -E '\bomp\b|oh-my-pi|Oh My Pi' $ALL 2>/dev/null | grep -vE 'can1357/oh-my-pi|omp\.sh' | head -20 || true
