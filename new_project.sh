#!/usr/bin/env bash
# =============================================================================
#  new_project.sh — create a fully configured Flutter project in one command.
#
#  Usage:
#    ./new_project.sh                       # interactive
#    ./new_project.sh --answers my_app.env  # non-interactive (see answers.example.env)
#    ./new_project.sh --help
#
#  Works on macOS (bash 3.2+) and Linux. iOS flavors/signing need macOS.
# =============================================================================
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$KIT_DIR/templates"
KIT_HOME="${FLUTTER_KIT_HOME:-$HOME/.flutter-kit}"
CONFIG_FILE="${FLUTTER_KIT_CONFIG:-$KIT_HOME/kit.conf}"

ANSWERS_FILE=""
SKIP_CHECKS=false
STRICT=false
RENDER_ONLY=""
PATCH_NATIVE=""
MODULE_PACKAGES=false
ASSUME_YES=false

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

step() { printf '\n%s━━ %s%s\n' "$C_BOLD$C_BLUE" "$*" "$C_RESET"; }
info() { printf '%s›%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; WARNINGS="${WARNINGS:-}• $*"$'\n'; }
die()  { printf '%s✗ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }

usage() {
  cat <<'EOF'
Create a new Flutter project with the standard stack:
flavors, CI/CD to the stores, monitoring, analytics, version-update gate,
localization (ar/en + RTL), theme files, adaptive widgets, go_router deep links,
tests, docs, website (privacy policy + delete account) and CLAUDE.md.
Optional modules: sign-in (AUTH), paid features (PAYWALL), push
notifications (PUSH), onboarding screens (ONBOARDING) and a REST API client
generated from OpenAPI (API=rest; works with BACKEND=supabase|firebase|none).

Options:
  --answers FILE   Read answers from FILE instead of asking (see answers.example.env)
  --skip-checks    Skip the final analyze/test run (faster)
  --strict         Fail if analyze or tests fail (used by the kit's own CI)
  --yes            Don't ask for confirmation before generating
  -h, --help       Show this help

Config:   ~/.flutter-kit/kit.conf          (defaults: org, GitHub owner, email…)
Secrets:  ~/.app-secrets/shared.env        (read by the project's tool/setup_secrets.sh)
EOF
}

# ----------------------------------------------------------------------------
# Prompt helpers (an answer already set in the environment is used as-is)
# ----------------------------------------------------------------------------
# ask VAR "Question" "default"
ask() {
  local var=$1 question=$2 default=${3:-} reply current
  eval "current=\${$var:-}"
  if [ -n "$current" ]; then return 0; fi
  if [ -n "$ANSWERS_FILE" ] && [ -n "$default" ]; then
    eval "$var=\$default"; return 0
  fi
  if [ -n "$default" ]; then
    printf '%s?%s %s %s[%s]%s: ' "$C_BOLD" "$C_RESET" "$question" "$C_DIM" "$default" "$C_RESET"
  else
    printf '%s?%s %s: ' "$C_BOLD" "$C_RESET" "$question"
  fi
  IFS= read -r reply || true
  [ -z "$reply" ] && reply=$default
  eval "$var=\$reply"
}

# choose VAR "Question" default_key "key|Label" "key|Label" ...
choose() {
  local var=$1 question=$2 default=$3 current i=1 reply opt key label default_index=1
  shift 3
  eval "current=\${$var:-}"
  if [ -n "$current" ]; then
    for opt in "$@"; do [ "${opt%%|*}" = "$current" ] && return 0; done
    die "Invalid value '$current' for $var. Allowed: $(for o in "$@"; do printf '%s ' "${o%%|*}"; done)"
  fi
  if [ -n "$ANSWERS_FILE" ]; then eval "$var=\$default"; return 0; fi
  printf '%s?%s %s\n' "$C_BOLD" "$C_RESET" "$question"
  for opt in "$@"; do
    key=${opt%%|*}; label=${opt#*|}
    [ "$key" = "$default" ] && default_index=$i
    printf '   %s%d)%s %s\n' "$C_BOLD" "$i" "$C_RESET" "$label"
    i=$((i + 1))
  done
  while :; do
    printf '   choice %s[%d]%s: ' "$C_DIM" "$default_index" "$C_RESET"
    IFS= read -r reply || true
    [ -z "$reply" ] && reply=$default_index
    if [ "$reply" -ge 1 ] 2>/dev/null && [ "$reply" -le $# ]; then
      i=1
      for opt in "$@"; do
        if [ "$i" -eq "$reply" ]; then eval "$var=\${opt%%|*}"; return 0; fi
        i=$((i + 1))
      done
    fi
    printf '   %s\n' "Enter a number between 1 and $#."
  done
}

confirm() { # confirm "Question" (default yes)
  local reply
  if $ASSUME_YES || [ -n "$ANSWERS_FILE" ]; then return 0; fi
  printf '%s?%s %s %s[Y/n]%s: ' "$C_BOLD" "$C_RESET" "$1" "$C_DIM" "$C_RESET"
  IFS= read -r reply || true
  case "$reply" in n|N|no|NO) return 1 ;; *) return 0 ;; esac
}

expand_path() { case "$1" in "~/"*) printf '%s\n' "$HOME/${1#\~/}" ;; *) printf '%s\n' "$1" ;; esac; }

# Flutter/Dart through FVM when available, so every project is pinned to
# FLUTTER_VERSION (written to .fvmrc). Plain flutter/dart otherwise.
USE_FVM=false
fl() {
  if $USE_FVM; then
    if [ -f .fvmrc ]; then fvm flutter "$@"; else fvm spawn "$FLUTTER_VERSION" "$@"; fi
  else
    flutter "$@"
  fi
}
dt() { if $USE_FVM && [ -f .fvmrc ]; then fvm dart "$@"; else dart "$@"; fi; }

# In-place regex edit that behaves the same on macOS and Linux.
perl_edit() { local file=$1; shift; perl -0pi -e "$@" "$file"; }

# ----------------------------------------------------------------------------
# 1. Arguments, config, preflight
# ----------------------------------------------------------------------------
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --answers) [ $# -ge 2 ] || die "--answers needs a file"; ANSWERS_FILE=$2; shift 2 ;;
      --skip-checks) SKIP_CHECKS=true; shift ;;
      --strict) STRICT=true; shift ;;
      --render-only) [ $# -ge 2 ] || die "--render-only needs a directory"; RENDER_ONLY=$2; shift 2 ;;
      # Used by a project's scripts/add_module.sh:
      --patch-native) [ $# -ge 2 ] || die "--patch-native needs a project directory"; PATCH_NATIVE=$2; RENDER_ONLY=$2; shift 2 ;;
      --module-packages) MODULE_PACKAGES=true; RENDER_ONLY=-; shift ;;
      --yes|-y) ASSUME_YES=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1 (see --help)" ;;
    esac
  done
}

load_config() {
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
  elif [ -z "$RENDER_ONLY" ]; then
    # --render-only (kit sync) reads the project's own answers instead.
    die "No config at $CONFIG_FILE. Copy kit.conf.example to ~/.flutter-kit/kit.conf and fill in your org, GitHub owner, name and email."
  fi
  DEFAULT_ORG=${DEFAULT_ORG:-com.example}
  FLUTTER_VERSION=${FLUTTER_VERSION:-}
  GITHUB_OWNER=${GITHUB_OWNER:-your-github-username}
  DEVELOPER_NAME=${DEVELOPER_NAME:-Your Name}
  SUPPORT_EMAIL=${SUPPORT_EMAIL:-support@example.com}
  APPLE_TEAM_ID=${APPLE_TEAM_ID:-TEAMID}
  CODEMAGIC_ASC_INTEGRATION=${CODEMAGIC_ASC_INTEGRATION:-codemagic}
  DEFAULT_PRIMARY_COLOR=${DEFAULT_PRIMARY_COLOR:-#4F46E5}
  PROJECTS_DIR=$(expand_path "${PROJECTS_DIR:-$PWD}")
  APP_SECRETS_DIR=$(expand_path "${APP_SECRETS_DIR:-$HOME/.app-secrets}")

  if [ -n "$ANSWERS_FILE" ]; then
    [ -f "$ANSWERS_FILE" ] || die "Answers file not found: $ANSWERS_FILE"
    # shellcheck source=/dev/null
    . "$ANSWERS_FILE"
  fi

  # Your details go into every app (package IDs, website, policies).
  if [ -z "$RENDER_ONLY" ]; then
    local missing=""
    case "$DEFAULT_ORG" in ""|com.yourname|com.example) missing="$missing DEFAULT_ORG" ;; esac
    case "$GITHUB_OWNER" in ""|your-github-username) missing="$missing GITHUB_OWNER" ;; esac
    case "$DEVELOPER_NAME" in ""|"Your Name") missing="$missing DEVELOPER_NAME" ;; esac
    case "$SUPPORT_EMAIL" in ""|support@example.com) missing="$missing SUPPORT_EMAIL" ;; esac
    [ -z "$missing" ] || die "Set these in $CONFIG_FILE (still empty or a placeholder):$missing"
  fi
}

preflight() {
  step "Checking tools"
  local tool
  for tool in git perl; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but not installed."
  done
  if command -v fvm >/dev/null 2>&1 && [ "${KIT_USE_FVM:-true}" != false ]; then
    USE_FVM=true
    if [ -z "$FLUTTER_VERSION" ]; then
      FLUTTER_VERSION=$(fvm api releases --filter-channel stable 2>/dev/null \
        | perl -0ne 'print $1 if /"latest"\s*:\s*\{[^}]*?"stable"\s*:\s*"([^"]+)"/s' || true)
    fi
    [ -n "$FLUTTER_VERSION" ] || die "Set FLUTTER_VERSION in kit.conf (e.g. 3.47.8)."
    info "Installing Flutter $FLUTTER_VERSION with FVM (cached after the first time)…"
    fvm install "$FLUTTER_VERSION" --setup >/dev/null 2>&1 || fvm install "$FLUTTER_VERSION" >/dev/null
    ok "FVM → Flutter $FLUTTER_VERSION"
  else
    command -v flutter >/dev/null 2>&1 || die "Install FVM (brew install fvm) or Flutter."
    [ -n "$FLUTTER_VERSION" ] || FLUTTER_VERSION=$(flutter --version 2>/dev/null | sed -n '1s/^Flutter \([^ ]*\).*/\1/p')
    ok "Flutter ${FLUTTER_VERSION:-?} (no FVM — .fvmrc is still written)"
  fi
  ok "git, perl"
  [ -d "$TEMPLATES/base" ] || die "Templates not found in $TEMPLATES"

  HAS_GH=false
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    HAS_GH=true; ok "GitHub CLI (logged in)"
  else
    warn "GitHub CLI not installed or not logged in (gh auth login) — repo creation and CI secrets will be skipped."
  fi

  IS_MAC=false
  if [ "$(uname -s)" = "Darwin" ]; then
    IS_MAC=true
    command -v pod >/dev/null 2>&1 || warn "CocoaPods not found (brew install cocoapods)."
  else
    warn "Not on macOS: iOS flavors are configured on Linux only partially. Run on a Mac for full iOS setup."
  fi
}

# ----------------------------------------------------------------------------
# 2. Questions
# ----------------------------------------------------------------------------
collect_answers() {
  step "Project details"
  ask APP_NAME "App display name (e.g. Cafe Menu)"
  [ -n "$APP_NAME" ] || die "App name is required."
  case "$APP_NAME" in *[\'\"\\\$\`]*) die "App name can't contain quotes, backslashes, \$ or backticks." ;; esac

  local suggested
  suggested=$(printf '%s' "$APP_NAME" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]\{1,\}/_/g' -e 's/^_*//' -e 's/_*$//')
  case "$suggested" in [0-9]*) suggested="app_$suggested" ;; esac
  ask PROJECT_NAME "Dart project name (snake_case)" "$suggested"
  printf '%s' "$PROJECT_NAME" | grep -Eq '^[a-z][a-z0-9_]*$' || die "Project name must be snake_case: lowercase letters, digits, underscores."

  ask PACKAGE_ID "Package name / bundle ID" "$DEFAULT_ORG.$(printf '%s' "$PROJECT_NAME" | tr -d '_')"
  printf '%s' "$PACKAGE_ID" | grep -Eq '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$' \
    || die "Package ID must look like com.company.app (lowercase, at least two segments)."

  ask DESCRIPTION "One-line description" "$APP_NAME mobile app."
  case "$DESCRIPTION" in *[\"\\\$\`]*) die "Description can't contain double quotes, backslashes, \$ or backticks." ;; esac

  step "Stack"
  choose ENVIRONMENTS "Environments" "full" \
    "full|dev + staging + prod" \
    "staging-prod|staging + prod" \
    "prod|prod only (no flavors)"
  choose ARCHITECTURE "Architecture (decide it in the idea discussion first)" "simple" \
    "simple|Simple clean architecture (data + presentation per feature)" \
    "layered|Layered clean architecture (data + domain + presentation, use cases)"
  choose BACKEND "Backend" "supabase" \
    "supabase|Supabase — Postgres + RLS, Edge Functions (free projects pause after 7 idle days; kept awake)" \
    "firebase|Firebase — Cloud Firestore + security rules, Cloud Functions (Blaze plan for functions/storage)" \
    "none|None — your own REST API (pick API=rest below) or local data only"
  choose API "REST API" "none" \
    "none|None" \
    "rest|Your REST API — Dio client generated from api/openapi.yaml (OpenAPI), bearer token + refresh"
  if [ "$API" = rest ]; then
    choose API_STYLE "API client and models" "freezed" \
      "freezed|Dio client + freezed models (copyWith, ==, toString) — build_runner" \
      "retrofit|Retrofit client + freezed models — build_runner" \
      "plain|Dio client + plain models — no build_runner"
  else
    API_STYLE=${API_STYLE:-freezed}
  fi
  choose STATE "State management" "bloc" \
    "bloc|flutter_bloc (Cubit)" \
    "riverpod|Riverpod (Notifier)" \
    "none|None — ChangeNotifier + InheritedNotifier"
  choose DI "Dependency injection" "none" \
    "none|Composition root (lib/core/di/dependencies.dart), no package" \
    "get_it|get_it service locator — registered in Dependencies.register(), fakes in tests"
  choose MONITORING "Monitoring" "sentry" \
    "sentry|Sentry (crashes + performance) — recommended" \
    "clarity|Microsoft Clarity (sessions + heatmaps)" \
    "none|None for now"
  choose UI_STYLE "UI style" "adaptive" \
    "adaptive|Adaptive — Material on Android, Cupertino touches on iOS" \
    "glass|Liquid Glass — iOS 26/27 glass look on every platform"
  choose CI "CI/CD provider" "github" \
    "github|GitHub Actions (public repos)" \
    "codemagic|Codemagic (private repos)"

  step "Modules (optional — each can be added later with scripts/add_module.sh)"
  choose AUTH "Sign-in" "none" \
    "none|None — no accounts" \
    "email|Email + password (sign up, sign in, reset, delete account)" \
    "social|Email + Sign in with Apple + Google"
  choose PAYWALL "Paid features" "none" \
    "none|None" \
    "revenuecat|RevenueCat — subscriptions, paywall, restore purchases"
  choose PUSH "Push notifications" "none" \
    "none|None" \
    "fcm|Firebase Cloud Messaging — permission prompt, deep-link taps, Announce update can push"
  choose ONBOARDING "Onboarding screens on first launch" "no" \
    "no|No" \
    "yes|Yes — a short welcome carousel (Arabic/English, RTL)"
  if [ "$BACKEND" = none ]; then
    [ "$AUTH" != social ] || die "AUTH=social needs Supabase or Firebase (with BACKEND=none, add Apple/Google to your API and use AUTH=email)."
    [ "$AUTH" = none ] || [ "$API" = rest ] || die "AUTH=email with BACKEND=none signs in through your API: set API=rest."
  fi

  local default_visibility=public
  [ "$CI" = "codemagic" ] && default_visibility=private
  choose VISIBILITY "Repository visibility" "$default_visibility" \
    "public|Public" \
    "private|Private"

  step "Branding & links"
  ask PRIMARY_COLOR "Primary color (hex)" "$DEFAULT_PRIMARY_COLOR"
  ask FONT_LATIN "Latin font (Google Fonts name)" "${DEFAULT_FONT_LATIN:-Inter}"
  ask FONT_ARABIC "Arabic font (Google Fonts name)" "${DEFAULT_FONT_ARABIC:-Cairo}"
  local font
  for font in "$FONT_LATIN" "$FONT_ARABIC"; do
    printf '%s' "$font" | grep -Eq '^[A-Za-z0-9 ]+$' || die "Font names: letters, digits and spaces only (got '$font')."
  done
  case "$PRIMARY_COLOR" in \#*) ;; *) PRIMARY_COLOR="#$PRIMARY_COLOR" ;; esac
  printf '%s' "$PRIMARY_COLOR" | grep -Eq '^#[0-9A-Fa-f]{6}$' || die "Primary color must be a 6-digit hex like #4F46E5."

  if [ -z "${DEEPLINK_DOMAIN+x}" ]; then
    if [ -n "$ANSWERS_FILE" ]; then DEEPLINK_DOMAIN=""; else
      ask DEEPLINK_DOMAIN "Domain for https deep links / website (empty = skip for now)" "-"
      [ "$DEEPLINK_DOMAIN" = "-" ] && DEEPLINK_DOMAIN=""
    fi
  fi
  DEEPLINK_DOMAIN=$(printf '%s' "$DEEPLINK_DOMAIN" | sed -e 's#^https\{0,1\}://##' -e 's#/.*$##')

  if $HAS_GH; then
    [ -n "$GITHUB_OWNER" ] || GITHUB_OWNER=$(gh api user --jq .login 2>/dev/null || true)
    choose CREATE_REPO "Create the GitHub repo and push now?" "yes" \
      "yes|Yes — create $VISIBILITY repo ${GITHUB_OWNER:-<you>}/$PROJECT_NAME" \
      "no|No — I'll do it later"
  else
    CREATE_REPO=no
  fi

  ask OUTPUT_DIR "Create the project inside" "$PROJECTS_DIR"
  OUTPUT_DIR=$(expand_path "$OUTPUT_DIR")
  PROJECT_DIR="$OUTPUT_DIR/$PROJECT_NAME"
  [ -z "$RENDER_ONLY" ] && [ -e "$PROJECT_DIR" ] && die "$PROJECT_DIR already exists."
  return 0
}

# ----------------------------------------------------------------------------
# 3. Derived values (exported as T_* for template tokens __NAME__)
# ----------------------------------------------------------------------------
derive_values() {
  case "$ENVIRONMENTS" in
    full) ENV_LIST="dev staging prod" ;;
    staging-prod) ENV_LIST="staging prod" ;;
    prod) ENV_LIST="prod" ;;
  esac
  DEFAULT_ENV=${ENV_LIST%% *}
  if [ "$ENV_LIST" = "prod" ]; then HAS_FLAVORS=false; else HAS_FLAVORS=true; fi

  if $HAS_FLAVORS; then
    FLAVOR_FLAG="--flavor prod"
    TEST_FLAVOR_FLAG="--flavor $DEFAULT_ENV"
    AAB_PATH="build/app/outputs/bundle/prodRelease/app-prod-release.aab"
  else
    FLAVOR_FLAG=""
    TEST_FLAVOR_FLAG=""
    AAB_PATH="build/app/outputs/bundle/release/app-release.aab"
  fi

  SCHEME=$(printf '%s' "$PROJECT_NAME" | tr -d '_')
  ORG=${PACKAGE_ID%.*}

  case "$ARCHITECTURE" in
    simple)
      ARCH_LABEL="Simple clean architecture (data + presentation per feature)"
      SETTINGS_MODEL_PATH="features/settings/data/app_settings.dart"
      SETTINGS_REPO_PATH="features/settings/data/settings_repository.dart" ;;
    layered)
      ARCH_LABEL="Layered clean architecture (data + domain + presentation, use cases)"
      SETTINGS_MODEL_PATH="features/settings/domain/entities/app_settings.dart"
      SETTINGS_REPO_PATH="features/settings/domain/repositories/settings_repository.dart" ;;
  esac
  case "$STATE" in
    bloc) STATE_LABEL="flutter_bloc (Cubit)" ;;
    riverpod) STATE_LABEL="Riverpod (Notifier)" ;;
    none) STATE_LABEL="None — ChangeNotifier + InheritedNotifier" ;;
  esac
  case "$MONITORING" in
    sentry)
      MONITORING_LABEL="Sentry"
      MON_LI_EN="<li><strong>Sentry</strong> — crash reports and performance diagnostics (device model, OS version, app version, error details).</li>"
      MON_LI_AR="<li><strong>Sentry</strong> — تقارير الأعطال وأداء التطبيق (نوع الجهاز، إصدار النظام، إصدار التطبيق، تفاصيل الخطأ).</li>" ;;
    clarity)
      MONITORING_LABEL="Microsoft Clarity"
      MON_LI_EN="<li><strong>Microsoft Clarity</strong> — anonymous usage sessions and heatmaps to improve the app experience.</li>"
      MON_LI_AR="<li><strong>Microsoft Clarity</strong> — جلسات استخدام مجهولة الهوية وخرائط تفاعل لتحسين تجربة التطبيق.</li>" ;;
    none)
      MONITORING_LABEL="None"; MON_LI_EN=""; MON_LI_AR="" ;;
  esac
  case "$BACKEND" in
    supabase)
      BACKEND_LABEL="Supabase"
      BACKEND_DIR="supabase/"
      BACKEND_STACK="Supabase (\`lib/core/backend/\`, SQL in \`supabase/\`), kept awake by \`.github/workflows/supabase-keepalive.yml\` — docs/backend.md"
      BACKEND_DEPLOY="changes in \`supabase/\` deploy on merge (Supabase deploy)"
      BACKEND_DATA_RULE="Supabase: every table has RLS enabled; schema changes go in a new file in \`supabase/migrations/\`; every new table gets a pgTAP file in \`supabase/tests/\` proving what \`anon\` and \`authenticated\` can and can't do."
      BACKEND_PUBLIC_KEYS="Supabase publishable key"
      BACKEND_LI_EN="<li><strong>Supabase</strong> — hosts the app's data and accounts.</li>"
      BACKEND_LI_AR="<li><strong>Supabase</strong> — استضافة بيانات التطبيق والحسابات.</li>" ;;
    firebase)
      BACKEND_LABEL="Firebase (Cloud Firestore)"
      BACKEND_DIR="firebase/"
      BACKEND_STACK="Firebase — Cloud Firestore (\`lib/core/backend/\`), rules + indexes + functions in \`firebase/\` — docs/backend.md"
      BACKEND_DEPLOY="changes in \`firebase/\` (rules, indexes, functions…) deploy on merge (Firebase deploy)"
      BACKEND_DATA_RULE="Firebase: every collection is closed by default in \`firebase/firestore.rules\` and opened explicitly; every rule change gets cases in \`firebase/tests/\` (emulator) proving what a signed-out user, the owner and another user can and can't do; composite indexes go in \`firebase/firestore.indexes.json\`, never only in the console."
      BACKEND_PUBLIC_KEYS="Firebase app config — API keys and app ids are public identifiers, protected by the security rules"
      BACKEND_LI_EN="<li><strong>Google Firebase</strong> (Cloud Firestore) — hosts the app's data.</li>"
      BACKEND_LI_AR="<li><strong>Google Firebase</strong> (Cloud Firestore) — استضافة بيانات التطبيق.</li>" ;;
    none)
      BACKEND_LABEL="None"
      BACKEND_DIR="api/"
      if [ "$API" = rest ]; then
        BACKEND_STACK="None in this repo — data comes from your REST API (\`lib/core/api/\`, contract in \`api/openapi.yaml\`) — docs/backend.md"
        BACKEND_LI_EN="<li><strong>Our servers</strong> — host the app's data and accounts.</li>"
        BACKEND_LI_AR="<li><strong>خوادمنا</strong> — استضافة بيانات التطبيق والحسابات.</li>"
      else
        BACKEND_STACK="None — the app keeps its data on the device — docs/backend.md"
        BACKEND_LI_EN=""; BACKEND_LI_AR=""
      fi
      BACKEND_DEPLOY="none in this repo (your API deploys on its own)"
      BACKEND_DATA_RULE="No backend in this repo: your API decides who can read and write what (the app's own checks are for UX only, never security); every endpoint change goes in \`api/openapi.yaml\` first, then \`dart run swagger_parser\`."
      BACKEND_PUBLIC_KEYS="API base URL" ;;
  esac
  case "$API_STYLE" in
    freezed) API_STYLE_LABEL="Dio client + freezed models" ;;
    retrofit) API_STYLE_LABEL="Retrofit client + freezed models" ;;
    plain) API_STYLE_LABEL="Dio client + plain models" ;;
    *) die "Invalid API_STYLE '$API_STYLE'. Allowed: freezed retrofit plain" ;;
  esac
  case "$DI" in
    get_it) DI_LABEL="get_it — everything is registered in \`Dependencies.register()\` (\`lib/core/di/dependencies.dart\`); read it with \`getIt<T>()\`" ;;
    *) DI_LABEL="Composition root — \`lib/core/di/dependencies.dart\` creates the long-lived objects once" ;;
  esac
  case "$API" in
    rest) API_LABEL="REST — $API_STYLE_LABEL generated from \`api/openapi.yaml\` (\`lib/core/api/\`, docs/features/api.md)" ;;
    *) API_LABEL="None — add one with \`scripts/add_module.sh api\`" ;;
  esac
  case "$CI" in
    github) CI_LABEL="GitHub Actions" ;;
    codemagic) CI_LABEL="Codemagic" ;;
  esac

  if [ -n "$DEEPLINK_DOMAIN" ]; then
    WEBSITE_URL="https://$DEEPLINK_DOMAIN"
  elif [ "$CI" = "github" ] && [ "$VISIBILITY" = "public" ] && [ -n "$GITHUB_OWNER" ]; then
    WEBSITE_URL="https://$GITHUB_OWNER.github.io/$PROJECT_NAME"
  else
    WEBSITE_URL="(not deployed yet)"
  fi

  # Modules switch `@@if <name>` blocks in templates and copy
  # templates/modules/<name>/ (render_templates).
  MODULES=""
  [ "$AUTH" != none ] && MODULES="$MODULES auth auth_$AUTH"
  [ "$PAYWALL" != none ] && MODULES="$MODULES paywall"
  [ "$PUSH" != none ] && MODULES="$MODULES push"
  [ "$ONBOARDING" = yes ] && MODULES="$MODULES onboarding"
  if [ "$API" = rest ]; then
    MODULES="$MODULES api api_$API_STYLE"
    [ "$API_STYLE" = plain ] || MODULES="$MODULES api_codegen"
  fi
  MODULE_NAMES=$(printf '%s' "$MODULES" | tr ' ' '\n' | { grep -v '^auth_' || true; } | tr '\n' ' ' | sed 's/^ *//; s/ *$//')
  MODULES="$MODULES backend_$BACKEND state_$STATE monitoring_$MONITORING di_$DI"
  MODULES=${MODULES# }
  case "$AUTH" in
    none) AUTH_LABEL="None" ;;
    email) AUTH_LABEL="Email + password" ;;
    social) AUTH_LABEL="Email + Sign in with Apple + Google" ;;
  esac
  case "$PAYWALL" in none) PAYWALL_LABEL="None" ;; revenuecat) PAYWALL_LABEL="RevenueCat" ;; esac
  case "$PUSH" in none) PUSH_LABEL="None" ;; fcm) PUSH_LABEL="Firebase Cloud Messaging" ;; esac

  local hex=${PRIMARY_COLOR#\#}
  hex=$(printf '%s' "$hex" | tr '[:lower:]' '[:upper:]')

  export T_APP_NAME="$APP_NAME"
  export T_UI_STYLE="$UI_STYLE"
  export T_UI_STYLE_LABEL; T_UI_STYLE_LABEL=$([ "$UI_STYLE" = glass ] && echo "Liquid Glass (liquid_glass_widgets, all platforms)" || echo "Adaptive (Material / Cupertino)")
  export T_FONT_LATIN="$FONT_LATIN"
  export T_FONT_ARABIC="$FONT_ARABIC"
  export T_FONT_LICENSE_ASSETS=""
  export T_APP_INITIAL; T_APP_INITIAL=$(printf '%s' "$APP_NAME" | cut -c1 | tr '[:lower:]' '[:upper:]')
  export T_PROJECT_NAME="$PROJECT_NAME"
  export T_PACKAGE_ID="$PACKAGE_ID"
  export T_DESCRIPTION="$DESCRIPTION"
  # Store limits: Play short description 80, App Store promotional text 170.
  export T_DESCRIPTION_SHORT; T_DESCRIPTION_SHORT=$(printf '%s' "$DESCRIPTION" | cut -c1-80)
  export T_DESCRIPTION_PROMO; T_DESCRIPTION_PROMO=$(printf '%s' "$DESCRIPTION" | cut -c1-170)
  export T_SCHEME="$SCHEME"
  export T_PRIMARY_HEX="#$hex"
  export T_PRIMARY_COLOR_DART="0xFF$hex"
  export T_DEEPLINK_DOMAIN="${DEEPLINK_DOMAIN:-example.com}"
  export T_WEBSITE_URL="$WEBSITE_URL"
  export T_DEVELOPER_NAME="$DEVELOPER_NAME"
  export T_SUPPORT_EMAIL="$SUPPORT_EMAIL"
  export T_GITHUB_OWNER="${GITHUB_OWNER:-your-github-user}"
  export T_APPLE_TEAM_ID="$APPLE_TEAM_ID"
  export T_ASC_INTEGRATION="$CODEMAGIC_ASC_INTEGRATION"
  export T_ENV_LIST="$ENV_LIST"
  export T_ENVS_LABEL; T_ENVS_LABEL=$(printf '%s' "$ENV_LIST" | sed 's/ /, /g')
  export T_DEFAULT_ENV="$DEFAULT_ENV"
  export T_HAS_FLAVORS="$HAS_FLAVORS"
  export T_FLAVOR_FLAG="$FLAVOR_FLAG"
  export T_TEST_FLAVOR_FLAG="$TEST_FLAVOR_FLAG"
  export T_AAB_PATH="$AAB_PATH"
  export T_ARCHITECTURE="$ARCHITECTURE"
  export T_ARCH_LABEL="$ARCH_LABEL"
  export T_STATE="$STATE"
  export T_STATE_LABEL="$STATE_LABEL"
  export T_MONITORING="$MONITORING"
  export T_MONITORING_LABEL="$MONITORING_LABEL"
  export T_MONITORING_LI_EN="$MON_LI_EN"
  export T_MONITORING_LI_AR="$MON_LI_AR"
  export T_BACKEND="$BACKEND"
  export T_BACKEND_LABEL="$BACKEND_LABEL"
  export T_BACKEND_DIR="$BACKEND_DIR"
  export T_BACKEND_STACK="$BACKEND_STACK"
  export T_BACKEND_DEPLOY="$BACKEND_DEPLOY"
  export T_BACKEND_DATA_RULE="$BACKEND_DATA_RULE"
  export T_BACKEND_PUBLIC_KEYS="$BACKEND_PUBLIC_KEYS"
  export T_BACKEND_LI_EN="$BACKEND_LI_EN"
  export T_BACKEND_LI_AR="$BACKEND_LI_AR"
  export T_CI="$CI"
  export T_CI_LABEL="$CI_LABEL"
  export T_VISIBILITY="$VISIBILITY"
  export T_MODULES="$MODULES"
  export T_AUTH="$AUTH"
  export T_AUTH_LABEL="$AUTH_LABEL"
  export T_AUTH_SOCIAL_NOTE; T_AUTH_SOCIAL_NOTE=$([ "$AUTH" = social ] && echo ", Sign in with Apple, Google" || true)
  export T_PAYWALL="$PAYWALL"
  export T_PAYWALL_LABEL="$PAYWALL_LABEL"
  export T_PUSH="$PUSH"
  export T_PUSH_LABEL="$PUSH_LABEL"
  export T_ONBOARDING="$ONBOARDING"
  export T_API="$API"
  export T_API_LABEL="$API_LABEL"
  export T_DI_LABEL="$DI_LABEL"
  export T_SETTINGS_MODEL_PATH="$SETTINGS_MODEL_PATH"
  export T_SETTINGS_REPO_PATH="$SETTINGS_REPO_PATH"
  export T_YEAR; T_YEAR=$(date +%Y)
  export T_DATE; T_DATE=${GEN_DATE:-$(date +%Y-%m-%d)}
}

print_summary() {
  step "Summary"
  cat <<EOF
  App name        $APP_NAME
  Project         $PROJECT_DIR
  Package / ID    $PACKAGE_ID
  Environments    $T_ENVS_LABEL
  Architecture    $ARCHITECTURE
  Backend         $BACKEND_LABEL
  State           $STATE_LABEL
  Monitoring      $MONITORING_LABEL
  CI/CD           $CI_LABEL ($VISIBILITY repo)
  Primary color   $T_PRIMARY_HEX
  Fonts           $FONT_LATIN (Latin) · $FONT_ARABIC (Arabic)
  UI style        $UI_STYLE
  Sign-in         $AUTH_LABEL
  Paid features   $PAYWALL_LABEL
  Push            $PUSH_LABEL
  Onboarding      $ONBOARDING
  REST API        $API$( [ "$API" = rest ] && printf ' (%s)' "$API_STYLE_LABEL")
  DI              $DI
  Deep link host  ${DEEPLINK_DOMAIN:-— (custom scheme $SCHEME:// only)}
  GitHub repo     $( [ "$CREATE_REPO" = yes ] && printf '%s' "${GITHUB_OWNER}/$PROJECT_NAME" || printf 'skip')
EOF
  echo
  confirm "Generate the project?" || die "Cancelled."
}

# ----------------------------------------------------------------------------
# 4. Generation
# ----------------------------------------------------------------------------
create_flutter_project() {
  step "Creating Flutter project"
  mkdir -p "$OUTPUT_DIR"
  fl create \
    --org "$ORG" \
    --project-name "$PROJECT_NAME" \
    --description "$DESCRIPTION" \
    --platforms android,ios \
    --empty \
    "$PROJECT_DIR" >/dev/null
  cd "$PROJECT_DIR"
  rm -f test/widget_test.dart
  # Pin the Flutter version for this project (FVM, CI and Codemagic read it).
  printf '{\n  "flutter": "%s"\n}\n' "$FLUTTER_VERSION" > .fvmrc
  if $USE_FVM; then fvm use "$FLUTTER_VERSION" --force --skip-pub-get >/dev/null 2>&1 || true; fi
  ok "flutter create (Flutter $FLUTTER_VERSION pinned in .fvmrc)"
}

set_package_id() {
  step "Setting package name / bundle ID → $PACKAGE_ID"
  local gradle=android/app/build.gradle.kts old_id main_activity old_pkg new_dir
  [ -f "$gradle" ] || die "$gradle not found (expected a Kotlin DSL Android project)."
  old_id=$(perl -ne 'print "$1" if /applicationId\s*=\s*"([^"]+)"/' "$gradle")
  T_OLD="$old_id" T_NEW="$PACKAGE_ID" perl_edit "$gradle" \
    's/(namespace\s*=\s*")\Q$ENV{T_OLD}\E(")/$1$ENV{T_NEW}$2/g; s/(applicationId\s*=\s*")\Q$ENV{T_OLD}\E(")/$1$ENV{T_NEW}$2/g'

  main_activity=$(find android/app/src/main/kotlin -name MainActivity.kt | head -n 1)
  if [ -n "$main_activity" ]; then
    old_pkg=$(perl -ne 'print "$1" if /^package\s+([\w.]+)/' "$main_activity")
    if [ "$old_pkg" != "$PACKAGE_ID" ]; then
      new_dir="android/app/src/main/kotlin/$(printf '%s' "$PACKAGE_ID" | tr '.' '/')"
      mkdir -p "$new_dir"
      T_NEW="$PACKAGE_ID" perl -pe 's/^package\s+[\w.]+/package $ENV{T_NEW}/' "$main_activity" > "$new_dir/MainActivity.kt"
      rm "$main_activity"
      find android/app/src/main/kotlin -type d -empty -delete
    fi
  fi

  local pbx=ios/Runner.xcodeproj/project.pbxproj ios_old
  if [ -f "$pbx" ]; then
    ios_old=$(perl -ne 'if (/PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);/ && $1 !~ /RunnerTests/) { print $1; exit }' "$pbx")
    T_OLD="$ios_old" T_NEW="$PACKAGE_ID" perl_edit "$pbx" \
      's/PRODUCT_BUNDLE_IDENTIFIER = \Q$ENV{T_OLD}\E(\.RunnerTests)?;/PRODUCT_BUNDLE_IDENTIFIER = $ENV{T_NEW}$1;/g'
  fi
  ok "Android: $PACKAGE_ID · iOS: $PACKAGE_ID"
}

add_dependencies() {
  step "Adding packages"
  local deps dev_deps
  # cupertino_icons: AdaptiveIcons draws CupertinoIcons on iOS; without
  # the package's font every iOS icon is a "?" box.
  deps="cupertino_icons go_router flutter_screenutil posthog_flutter package_info_plus url_launcher shared_preferences connectivity_plus in_app_review"
  case "$BACKEND" in
    # http: ClientException ("Failed host lookup") maps to NetworkFailure
    # (core/backend/backend_errors.dart); already pulled in by Supabase.
    supabase) deps="$deps supabase_flutter http" ;;
    # Firestore only; add firebase_auth / firebase_storage / firebase_messaging
    # / firebase_app_check when a feature needs them (docs/backend.md).
    firebase) deps="$deps firebase_core cloud_firestore" ;;
  esac
  dev_deps="very_good_analysis mocktail"
  case "$STATE" in
    bloc) deps="$deps flutter_bloc"; dev_deps="$dev_deps bloc_test" ;;
    riverpod) deps="$deps flutter_riverpod" ;;
  esac
  case "$MONITORING" in
    sentry) deps="$deps sentry_flutter"; dev_deps="$dev_deps sentry_dart_plugin" ;;
    clarity) deps="$deps clarity_flutter" ;;
  esac
  [ "$UI_STYLE" = glass ] && deps="$deps liquid_glass_widgets"
  # Module packages: runtime ones here, `dev:` ones with the other dev
  # dependencies — in one `pub add`, so pub picks versions that fit together
  # (e.g. build_runner next to bloc_test on the pinned Flutter).
  local module_pkg
  for module_pkg in $(module_packages); do
    case "$module_pkg" in
      dev:*) dev_deps="$dev_deps ${module_pkg#dev:}" ;;
      *) deps="$deps $module_pkg" ;;
    esac
  done
  # Minimum versions: without them pub may settle on years-old releases of
  # these two (0.9 has no `dart run flutter_launcher_icons`) to get a newer
  # transitive package.
  dev_deps="$dev_deps flutter_native_splash:^2.4.0"
  if $HAS_FLAVORS; then dev_deps="$dev_deps flutter_flavorizr"; else dev_deps="$dev_deps flutter_launcher_icons:^0.14.0"; fi

  # shellcheck disable=SC2086
  fl pub add 'flutter_localizations:{"sdk":"flutter"}' intl $deps >/dev/null
  # shellcheck disable=SC2086
  fl pub add 'dev:integration_test:{"sdk":"flutter"}' 'dev:flutter_driver:{"sdk":"flutter"}' $(printf 'dev:%s ' $dev_deps) >/dev/null

  # Enable l10n code generation.
  perl_edit pubspec.yaml 's/^flutter:[ \t]*\n/flutter:\n  generate: true\n/m'
  # Sentry: upload obfuscation symbols from CI (scripts/upload_symbols.sh).
  if [ "$MONITORING" = sentry ] && ! grep -q '^sentry:' pubspec.yaml; then
    printf '\nsentry:\n  upload_debug_symbols: true\n  upload_sources: true\n  # Linking commits needs the Sentry GitHub integration and full history.\n  commits: false\n  log_level: error\n' >> pubspec.yaml
  fi
  # very_good_analysis replaces flutter_lints.
  grep -q '^  flutter_lints:' pubspec.yaml && fl pub remove flutter_lints >/dev/null
  ok "$(printf '%s' "$deps" | wc -w | tr -d ' ') runtime + $(printf '%s' "$dev_deps" | wc -w | tr -d ' ') dev packages"
}

# Packages the chosen modules need (also used by scripts/add_module.sh
# through --module-packages).
module_packages() {
  local p=""
  case "$AUTH" in
    email|social) [ "$BACKEND" = firebase ] && p="$p firebase_auth" ;;
  esac
  if [ "$AUTH" = social ]; then
    p="$p google_sign_in"
    [ "$BACKEND" = supabase ] && p="$p sign_in_with_apple crypto"
  fi
  [ "$PAYWALL" = revenuecat ] && p="$p purchases_flutter"
  if [ "$PUSH" = fcm ]; then
    p="$p firebase_messaging"
    [ "$BACKEND" = firebase ] || p="$p firebase_core"
  fi
  # `dev:` = a dev dependency (flutter pub add dev:<name>).
  if [ "$API" = rest ]; then
    p="$p dio dev:swagger_parser"
    case "$API_STYLE" in
      freezed) p="$p freezed_annotation json_annotation dev:build_runner dev:freezed dev:json_serializable" ;;
      retrofit) p="$p retrofit freezed_annotation json_annotation dev:build_runner dev:freezed dev:json_serializable dev:retrofit_generator" ;;
    esac
  fi
  [ "$DI" = get_it ] && p="$p get_it"
  if [ "$BACKEND" = none ] && [ "$AUTH" != none ]; then p="$p flutter_secure_storage"; fi
  printf '%s\n' "${p# }"
}

# flavorizr steps we use: everything except its Dart files (the kit has its
# own), per-flavor launch screens (flutter_native_splash owns the splash) and
# Firebase/Huawei.
FLAVORIZR_PROCESSORS="assets:download,assets:extract,android:androidManifest,android:flavorizrGradle,android:buildGradle,android:dummyAssets,android:icons,ios:podfile,ios:xcconfig,ios:buildTargets,ios:schema,ios:dummyAssets,ios:icons,ios:plist,assets:clean,ide:config"

setup_fonts() {
  step "Fonts: $FONT_LATIN + $FONT_ARABIC"
  local json
  if json=$(python3 "$KIT_DIR/kit_tools/fetch_fonts.py" assets/fonts "$FONT_LATIN" "$FONT_ARABIC" 2>fonts.log); then
    # pubspec: declare the families and their license files.
    FONTS_JSON="$json" python3 - <<'PY'
import json, os, re
data = json.loads(os.environ["FONTS_JSON"])
lines = ["  assets:"] + [f"    - {p}" for p in data["licenses"]] if data["licenses"] else []
lines += ["  fonts:"]
for fam in data["families"]:
    lines.append(f"    - family: {fam['family']}")
    lines.append("      fonts:")
    for f in fam["fonts"]:
        lines.append(f"        - asset: {f['asset']}")
        lines.append(f"          weight: {f['weight']}")
spec = open("pubspec.yaml").read()
spec = re.sub(r"^flutter:\n", "flutter:\n" + "\n".join(lines) + "\n", spec, count=1, flags=re.M)
open("pubspec.yaml", "w").write(spec)
PY
    T_FONT_LICENSE_ASSETS=$(FONTS_JSON="$json" python3 -c 'import json,os; print(", ".join(repr(p) for p in json.loads(os.environ["FONTS_JSON"])["licenses"]))')
    export T_FONT_LICENSE_ASSETS
    sed 's/^/  /' fonts.log; rm -f fonts.log
    ok "Fonts bundled in assets/fonts (offline, no runtime download)"
  else
    warn "Couldn't download the fonts (see fonts.log) — the app uses system fonts. Re-run: python3 \$KIT/kit_tools/fetch_fonts.py assets/fonts \"$FONT_LATIN\" \"$FONT_ARABIC\""
    if $STRICT; then cat fonts.log; die "--strict: fonts failed."; fi
  fi
}

make_branding() {
  python3 "$KIT_DIR/kit_tools/make_branding.py" assets/branding "$PRIMARY_COLOR"
  ok "Placeholder icon + splash in $T_PRIMARY_HEX (assets/branding — replace with the Claude Design icon)"
}

setup_branding() {
  step "App icon & splash"
  cat > flutter_native_splash.yaml <<YAML
# Native splash — regenerate after changing assets/branding/splash.png:
#   dart run flutter_native_splash:create
flutter_native_splash:
  color: "$T_PRIMARY_HEX"
  image: assets/branding/splash.png
  android_12:
    color: "$T_PRIMARY_HEX"
    image: assets/branding/splash.png
YAML
  if dt run flutter_native_splash:create >branding.log 2>&1; then ok "Native splash (Android 12+ and iOS)"
  else warn "flutter_native_splash failed — see branding.log"; if $STRICT; then tail -n 30 branding.log; die "--strict: splash failed."; fi; fi

  if ! $HAS_FLAVORS; then
    cat > flutter_launcher_icons.yaml <<YAML
# App icon — regenerate after changing assets/branding/icon*.png:
#   dart run flutter_launcher_icons
flutter_launcher_icons:
  android: true
  ios: true
  image_path: assets/branding/icon.png
  adaptive_icon_background: "$T_PRIMARY_HEX"
  adaptive_icon_foreground: assets/branding/icon_foreground.png
  remove_alpha_ios: true
YAML
    if dt run flutter_launcher_icons >>branding.log 2>&1; then ok "App icon (Android adaptive + iOS)"
    else warn "flutter_launcher_icons failed — see branding.log"; if $STRICT; then tail -n 30 branding.log; die "--strict: icons failed."; fi; fi
  else
    ok "Flavor icons set by flavorizr (prod / dev / staging bands)"
  fi
  if [ -f branding.log ] && ! grep -qi 'error\|exception' branding.log; then rm -f branding.log; fi
  return 0
}

setup_flavors() {
  $HAS_FLAVORS || { info "Single environment (prod) — no flavors."; return 0; }
  step "Configuring flavors: $T_ENVS_LABEL"
  {
    printf 'app:\n  android:\n    flavorDimensions: "flavor-type"\n\nflavors:\n'
    local env suffix name icon
    for env in $ENV_LIST; do
      case "$env" in
        dev) suffix=".dev"; name="$APP_NAME Dev" ;;
        staging) suffix=".stg"; name="$APP_NAME Stg" ;;
        prod) suffix=""; name="$APP_NAME" ;;
      esac
      case "$env" in prod) icon=icon.png ;; *) icon="icon_$env.png" ;; esac
      printf '  %s:\n    app:\n      name: "%s"\n    android:\n      applicationId: "%s%s"\n      icon: "assets/branding/%s"\n    ios:\n      bundleId: "%s%s"\n      icon: "assets/branding/%s"\n' \
        "$env" "$name" "$PACKAGE_ID" "$suffix" "$icon" "$PACKAGE_ID" "$suffix" "$icon"
    done
  } > flavorizr.yaml

  if $IS_MAC && ! gem list -i xcodeproj >/dev/null 2>&1; then
    warn "Ruby gem 'xcodeproj' is missing (sudo gem install xcodeproj) — iOS flavors may fail."
  fi
  # flavorizr asks "Do you want to proceed?" and needs a terminal, even in CI:
  # run it in a pseudo-terminal and answer "y" only when that prompt appears.
  local runner="dart"; $USE_FVM && runner="fvm dart"
  local pty_helper; pty_helper=$(mktemp)
  cat > "$pty_helper" <<'PY'
import fcntl, os, pty, select, struct, sys, termios
pid, fd = pty.fork()
if pid == 0:
    # Dart's stdout.hasTerminal is false on a 0x0 terminal: give it a size.
    fcntl.ioctl(sys.stdout.fileno(), termios.TIOCSWINSZ, struct.pack("HHHH", 50, 120, 0, 0))
    os.execvp(sys.argv[1], sys.argv[1:])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 120, 0, 0))
tail = b""
while True:
    try:
        ready, _, _ = select.select([fd], [], [], 900)
        if not ready:
            break
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    sys.stdout.buffer.write(data)
    sys.stdout.flush()
    tail = (tail + data)[-300:]
    if b"(Y/n)" in tail or b"(y/N)" in tail:
        os.write(fd, b"y\n")
        tail = b""
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
PY
  # `dart run` doesn't hand the pty to the tool, so run flavorizr's entrypoint
  # directly; use its --force flag instead when this version has one.
  local help entry
  help=$($runner run flutter_flavorizr --help 2>&1 || true)
  entry=$(python3 -c 'import json,sys,os
cfg=json.load(open(".dart_tool/package_config.json"))
for p in cfg["packages"]:
    if p["name"]=="flutter_flavorizr":
        root=p["rootUri"]
        root=root[7:] if root.startswith("file://") else os.path.normpath(os.path.join(".dart_tool",root))
        print(os.path.join(root,"bin","flutter_flavorizr.dart"))' 2>/dev/null || true)
  {
    echo "== flavorizr --help"; printf '%s\n' "$help"; echo "== entry: $entry"
  } > flavorizr.log
  # shellcheck disable=SC2086
  if printf '%s' "$help" | grep -qE -- '(^|[ ,])--force'; then
    set -- $runner run flutter_flavorizr --force
  elif [ -n "$entry" ] && [ -f "$entry" ]; then
    set -- python3 "$pty_helper" $runner --packages=.dart_tool/package_config.json "$entry" -p "$FLAVORIZR_PROCESSORS"
  else
    set -- python3 "$pty_helper" $runner run flutter_flavorizr
  fi
  local run_log; run_log=$(mktemp)
  local flavorizr_ok=false
  if "$@" >"$run_log" 2>&1 && ! grep -q 'Unhandled exception' "$run_log"; then flavorizr_ok=true; fi
  { echo "== run: $*"; cat "$run_log"; } >> flavorizr.log
  # Older flavorizr without -p: run every processor instead.
  if ! $flavorizr_ok && grep -qiE 'could not find an option|unknown option|usage:' "$run_log"; then
    set -- python3 "$pty_helper" $runner --packages=.dart_tool/package_config.json "$entry"
    if "$@" >"$run_log" 2>&1 && ! grep -q 'Unhandled exception' "$run_log"; then flavorizr_ok=true; fi
    { echo "== retry without -p: $*"; cat "$run_log"; } >> flavorizr.log
  fi
  rm -f "$run_log"
  if $flavorizr_ok; then
    ok "flutter_flavorizr (Android + iOS schemes, icons, names, bundle IDs)"
    rm -f flavorizr.log
  else
    warn "flutter_flavorizr failed — see $PROJECT_DIR/flavorizr.log. Fix and re-run: dart run flutter_flavorizr"
    if $STRICT; then tail -n 40 flavorizr.log; die "--strict: flavorizr failed."; fi
  fi
  rm -f "$pty_helper"
  # Flavorizr generates its own Dart entry files; the kit provides its own.
  rm -rf lib/pages lib/app.dart lib/flavors.dart lib/main_*.dart
}

copy_tree() { # copy_tree <template dir> — copies into the project and records files
  local src=$1 rel
  [ -d "$src" ] || die "Missing template folder: $src"
  ( cd "$src" && find . -type d -name node_modules -prune -o -type f ! -name '.DS_Store' -print ) | while IFS= read -r rel; do
    rel=${rel#./}
    mkdir -p "$(dirname "$rel")"
    cp "$src/$rel" "$rel"
    printf '%s\n' "$rel" >> "$COPIED_LIST"
  done
}

# templates/modules/<module>/common is copied when the module is on, then
# templates/modules/<module>/<backend> for backend-specific files.
copy_modules() {
  local module dir other
  for module in $MODULES; do
    case "$module" in auth|paywall|push|onboarding|api|di_get_it) ;; *) continue ;; esac
    dir="$TEMPLATES/modules/$module"
    [ -d "$dir/common" ] && copy_tree "$dir/common"
    [ -d "$dir/$BACKEND" ] && copy_tree "$dir/$BACKEND"
    # modules/<module>/not_<backend>: every backend except that one.
    for other in "$dir"/not_*; do
      [ -d "$other" ] && [ "${other##*/not_}" != "$BACKEND" ] && copy_tree "$other"
    done
    # A module's variant, e.g. modules/auth/social when AUTH=social.
    [ "$module" = auth ] && [ -d "$dir/$AUTH" ] && copy_tree "$dir/$AUTH"
  done
  return 0
}

# Template files can hold blocks for one option or module:
#   // @@if auth          kept when `auth` is in $T_MODULES
#   // @@if !auth|push    `!` negates, `|` means "or"
#   // @@else
#   // @@endif
# Marker lines are always removed, whatever comment style they use (in
# JSON/ARB files they are bare lines). Blocks nest.
# shellcheck disable=SC2016
CONDITIONAL_BLOCKS='
BEGIN { %m = map { $_ => 1 } split " ", $ENV{T_MODULES}; @s = (); $on = 1; }
sub ev { for my $t (split /\|/, $_[0]) { my $n = ($t =~ s/^!//); my $v = $m{$t} ? 1 : 0; $v = 1 - $v if $n; return 1 if $v; } return 0; }
if (/\@\@if\s+(\S+)/) { my $c = ev($1); push @s, [$on, $c]; $on = $on && $c; next; }
if (/\@\@else\b/) { die "\@\@else without \@\@if" unless @s; $s[-1][1] = !$s[-1][1]; $on = $s[-1][0] && $s[-1][1]; next; }
if (/\@\@endif\b/) { die "\@\@endif without \@\@if" unless @s; $on = (pop @s)->[0]; next; }
print if $on;
END { die "missing \@\@endif" if @s; }
'

# Copies the templates for the chosen options into the current directory and
# replaces __TOKEN__ placeholders. Also used by --render-only (kit sync).
render_templates() {
  COPIED_LIST=$(mktemp)
  copy_tree "$TEMPLATES/base"
  copy_tree "$TEMPLATES/arch/$ARCHITECTURE"
  copy_tree "$TEMPLATES/backend/$BACKEND"
  copy_tree "$TEMPLATES/state/$STATE"
  copy_tree "$TEMPLATES/monitoring/$MONITORING"
  copy_tree "$TEMPLATES/ci/$CI"
  copy_tree "$TEMPLATES/ui/$UI_STYLE"
  case " $ENV_LIST " in
    *" staging "*) [ "$CI" = github ] && copy_tree "$TEMPLATES/staging/github" ;;
  esac
  copy_modules

  # Keep or drop `@@if` blocks, then replace __TOKEN__ with $T_TOKEN.
  local file
  sort -u "$COPIED_LIST" | while IFS= read -r file; do
    if grep -q '@@if ' "$file"; then
      perl -ni -e "$CONDITIONAL_BLOCKS" "$file" || die "Unbalanced @@if/@@endif in $file"
    fi
    perl -pi -e 's/__([A-Z][A-Z0-9_]*?)__/exists $ENV{"T_$1"} ? $ENV{"T_$1"} : "__$1__"/ge' "$file"
  done
  rm -f "$COPIED_LIST"
  chmod +x scripts/*.sh tool/*.sh tool/*.py .githooks/* 2>/dev/null || true
  [ "$CI" = "codemagic" ] || rm -f tool/codemagic_secrets.py
  [ "$MONITORING" = "sentry" ] || rm -f tool/sentry_project.py
  return 0
}

apply_templates() {
  step "Applying templates"
  render_templates

  # Environment files (real ones are git-ignored).
  local env
  for env in $ENV_LIST; do cp env/example.json "env/$env.json"; done

  write_vscode_launch

  write_project_metadata
  ok "Templates applied (base + $BACKEND + $ARCHITECTURE + $STATE + $MONITORING + $CI + $UI_STYLE UI${MODULE_NAMES:+ · modules: $MODULE_NAMES})"
}

# .project-kit.env: read by scripts/*.sh, and the answers kit sync replays to
# render the templates again (scripts/kit_sync.sh).
write_project_metadata() {
  local kit_commit
  kit_commit=$(git -C "$KIT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
  {
    echo "# Generated by flutter-project-kit — read by scripts/*.sh and scripts/kit_sync.sh"
    for name in APP_NAME PROJECT_NAME PACKAGE_ID DESCRIPTION ENVIRONMENTS ARCHITECTURE BACKEND STATE \
      MONITORING CI UI_STYLE AUTH PAYWALL PUSH ONBOARDING API API_STYLE DI VISIBILITY PRIMARY_COLOR FONT_LATIN FONT_ARABIC DEEPLINK_DOMAIN GITHUB_OWNER DEVELOPER_NAME \
      SUPPORT_EMAIL APPLE_TEAM_ID ENV_LIST DEFAULT_ENV HAS_FLAVORS; do
      printf '%s=%q\n' "$name" "${!name:-}"
    done
    printf 'GEN_DATE=%q\n' "$T_DATE"
    printf 'KIT_COMMIT=%q\n' "$kit_commit"
  } > .project-kit.env
}

write_vscode_launch() {
  mkdir -p .vscode
  local env first=true flavor_args
  {
    printf '{\n  "version": "0.2.0",\n  "configurations": [\n'
    for env in $ENV_LIST; do
      $first || printf ',\n'
      first=false
      flavor_args=""
      $HAS_FLAVORS && flavor_args="\"--flavor\", \"$env\", "
      printf '    {\n      "name": "%s",\n      "request": "launch",\n      "type": "dart",\n      "program": "lib/main.dart",\n      "args": [%s"--dart-define-from-file=env/%s.json"]\n    }' \
        "$APP_NAME ($env)" "$flavor_args" "$env"
    done
    printf '\n  ]\n}\n'
  } > .vscode/launch.json
}

update_gitignore() {
  cat >> .gitignore <<'EOF'

# --- flutter-project-kit ---
# Environment values (only env/example.json is committed)
env/*.json
!env/example.json
# Signing material — never commit
android/key.properties
*.jks
*.keystore
*.p8
*.p12
*.mobileprovision
# Generated
lib/l10n/gen/
coverage/
test/golden/failures/
goldens.log
flavorizr.log
analyze.log
test.log
supabase_init.log
branding.log
fonts.log
supabase/.temp/
supabase/.branches/
# Firebase CLI / emulators
.firebase/
firebase-debug.log
firestore-debug.log
firebase-debug.*.log
ui-debug.log
node_modules/
firebase/functions/lib/
firebase/functions/venv/
# FVM (the pinned version lives in .fvmrc, which is committed)
.fvm/
# EGM working files (approved specs go to docs/designs/)
/concepts_brief.md
/design_draft.md
/discussion_summary.md
EOF
}

patch_android() {
  step "Patching Android (signing, deep links, PostHog)"
  local gradle=android/app/build.gradle.kts manifest=android/app/src/main/AndroidManifest.xml

  # Release signing from android/key.properties (written by CI, or locally).
  if ! grep -q 'keystoreProperties' "$gradle"; then
    perl_edit "$gradle" 's/\A/import java.io.FileInputStream\nimport java.util.Properties\n\n/'
    perl_edit "$gradle" 's/^android \{/val keystoreProperties = Properties()\nval keystorePropertiesFile = rootProject.file("key.properties")\nif (keystorePropertiesFile.exists()) {\n    keystoreProperties.load(FileInputStream(keystorePropertiesFile))\n}\n\nandroid {/m'
    perl_edit "$gradle" 's/^([ \t]*)buildTypes \{/$1signingConfigs {\n$1    create("release") {\n$1        if (keystorePropertiesFile.exists()) {\n$1            keyAlias = keystoreProperties["keyAlias"] as String\n$1            keyPassword = keystoreProperties["keyPassword"] as String\n$1            storeFile = file(keystoreProperties["storeFile"] as String)\n$1            storePassword = keystoreProperties["storePassword"] as String\n$1        }\n$1    }\n$1}\n\n$1buildTypes {/m'
    perl_edit "$gradle" 's/[ \t]*\/\/ TODO: Add your own signing config[^\n]*\n[ \t]*\/\/ Signing with the debug keys[^\n]*\n//'
    perl_edit "$gradle" 's/signingConfig = signingConfigs\.getByName\("debug"\)/signingConfig = if (keystorePropertiesFile.exists()) {\n                signingConfigs.getByName("release")\n            } else {\n                signingConfigs.getByName("debug")\n            }/'
    grep -q 'signingConfigs.getByName("release")' "$gradle" || warn "Couldn't patch release signing in $gradle — add it manually (see docs/release.md)."
  fi

  # sentry_flutter 10+ needs Android 8.0 (API 26); Flutter's default is lower,
  # which fails the manifest merge of every Android build.
  if [ "$MONITORING" = sentry ] && ! grep -q 'maxOf(flutter.minSdkVersion, 26)' "$gradle"; then
    perl_edit "$gradle" 's/^([ \t]*)minSdk = flutter\.minSdkVersion/$1\/\/ sentry_flutter needs Android 8.0 (API 26) or newer.\n$1minSdk = maxOf(flutter.minSdkVersion, 26)/m'
    grep -q 'maxOf(flutter.minSdkVersion, 26)' "$gradle" || warn "Couldn't raise minSdk to 26 in $gradle — sentry_flutter needs it."
  fi

  # Deep links: custom scheme always, https App Links when a domain is set.
  local filters
  filters="            <intent-filter>
                <action android:name=\"android.intent.action.VIEW\" />
                <category android:name=\"android.intent.category.DEFAULT\" />
                <category android:name=\"android.intent.category.BROWSABLE\" />
                <data android:scheme=\"$SCHEME\" />
            </intent-filter>"
  if [ -n "$DEEPLINK_DOMAIN" ]; then
    filters="$filters
            <intent-filter android:autoVerify=\"true\">
                <action android:name=\"android.intent.action.VIEW\" />
                <category android:name=\"android.intent.category.DEFAULT\" />
                <category android:name=\"android.intent.category.BROWSABLE\" />
                <data android:scheme=\"https\" android:host=\"$DEEPLINK_DOMAIN\" />
            </intent-filter>"
  fi
  T_FILTERS="$filters" perl_edit "$manifest" 's/(\n[ \t]*<\/activity>)/\n$ENV{T_FILTERS}$1/'

  # Google's test devices (Firebase Test Lab, which runs Play's pre-launch
  # report): lib/core/device/test_device.dart asks MainActivity whether the
  # system setting firebase.test.lab is "true"; monitoring and analytics
  # stay off there (docs/security.md → "Monitoring: only real bugs").
  local main_activity
  main_activity=$(find android/app/src/main/kotlin -name MainActivity.kt | head -n 1)
  if [ -n "$main_activity" ] && ! grep -q 'firebase.test.lab' "$main_activity"; then
    cat > "$main_activity" <<KOTLIN
package $PACKAGE_ID

import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Google's test devices: lib/core/device/test_device.dart
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app/device")
            .setMethodCallHandler { call, result ->
                if (call.method == "isTestLab") {
                    val value = Settings.System.getString(contentResolver, "firebase.test.lab")
                    result.success("true" == value)
                } else {
                    result.notImplemented()
                }
            }
    }
}
KOTLIN
  fi

  # PostHog is initialised manually from Dart (so keys come from env/*.json).
  T_META='        <meta-data android:name="com.posthog.posthog.AUTO_INIT" android:value="false" />' \
    perl_edit "$manifest" 's/(\n[ \t]*<\/application>)/\n$ENV{T_META}$1/'
  patch_modules_android
  ok "Android patched"
}

plist_add() { # plist_add <plist> <key> <xml value>
  local plist=$1 key=$2 value=$3
  grep -q "<key>$key</key>" "$plist" && return 0
  # The closing </dict> may be indented (flavorizr rewrites Info.plist with
  # tabs); a pattern that only matched column 0 skipped every key silently.
  T_ENTRY="	<key>$key</key>
	$value" perl_edit "$plist" 's/(\n[ \t]*<\/dict>\s*\n<\/plist>)/\n$ENV{T_ENTRY}$1/'
  grep -q "<key>$key</key>" "$plist" || die "Could not add $key to $plist"
}

patch_ios() {
  step "Patching iOS (deep links, localizations, PostHog, export compliance)"
  local plist=ios/Runner/Info.plist pbx=ios/Runner.xcodeproj/project.pbxproj
  [ -f "$plist" ] || { warn "Info.plist not found — skipping iOS patches."; return 0; }

  plist_add "$plist" "FlutterDeepLinkingEnabled" "<true/>"
  plist_add "$plist" "com.posthog.posthog.AUTO_INIT" "<false/>"
  plist_add "$plist" "ITSAppUsesNonExemptEncryption" "<false/>"
  plist_add "$plist" "CFBundleLocalizations" "<array>
		<string>en</string>
		<string>ar</string>
	</array>"
  plist_add "$plist" "CFBundleURLTypes" "<array>
		<dict>
			<key>CFBundleURLSchemes</key>
			<array>
				<string>$SCHEME</string>
			</array>
		</dict>
	</array>"

  if [ -n "$DEEPLINK_DOMAIN" ]; then
    entitlement_add com.apple.developer.associated-domains "<array>
		<string>applinks:$DEEPLINK_DOMAIN</string>
	</array>"
  fi
  patch_modules_ios
  # The privacy manifest (templates/base/ios/Runner/PrivacyInfo.xcprivacy)
  # only counts when it is in Runner's Resources build phase.
  if [ -f ios/Runner/PrivacyInfo.xcprivacy ] && [ -f "$pbx" ]; then
    python3 "$KIT_DIR/kit_tools/xcode_add_resource.py" "$pbx" PrivacyInfo.xcprivacy >/dev/null \
      || warn "Couldn't add PrivacyInfo.xcprivacy to the Xcode project — drag it into Runner in Xcode (Target Membership: Runner)."
  fi
  ok "iOS patched"
}

# entitlement_add <key> <xml value> — adds a capability to
# ios/Runner/Runner.entitlements (created and linked on first use).
entitlement_add() {
  local file=ios/Runner/Runner.entitlements pbx=ios/Runner.xcodeproj/project.pbxproj
  if [ ! -f "$file" ]; then
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
      '<plist version="1.0">' '<dict>' '</dict>' '</plist>' > "$file"
  fi
  plist_add "$file" "$1" "$2"
  if [ -f "$pbx" ] && ! grep -q 'CODE_SIGN_ENTITLEMENTS' "$pbx"; then
    perl_edit "$pbx" 's/^([ \t]*)(PRODUCT_BUNDLE_IDENTIFIER = (?![^;\n]*RunnerTests)[^;\n]*;)/$1CODE_SIGN_ENTITLEMENTS = Runner\/Runner.entitlements;\n$1$2/mg'
  fi
}

# Native setup for the chosen modules. Idempotent: scripts/add_module.sh
# runs it again on an existing project (--patch-native).
patch_modules_ios() {
  local plist=ios/Runner/Info.plist
  [ -f "$plist" ] || return 0
  if [ "$AUTH" = social ]; then
    entitlement_add com.apple.developer.applesignin "<array>
		<string>Default</string>
	</array>"
    # Google Sign-In returns to the app through the reversed iOS client id.
    # tool/set_google_ios_client.sh writes the real one from env/prod.json.
    if ! grep -q 'com.googleusercontent.apps' "$plist"; then
      T_ENTRY='		<dict>
			<key>CFBundleURLName</key>
			<string>google-sign-in</string>
			<key>CFBundleURLSchemes</key>
			<array>
				<string>com.googleusercontent.apps.REPLACE-WITH-IOS-CLIENT-ID</string>
			</array>
		</dict>' perl_edit "$plist" 's/(<key>CFBundleURLTypes<\/key>\s*<array>\n)/$1$ENV{T_ENTRY}\n/'
    fi
  fi
  if [ "$PUSH" = fcm ]; then
    # APNs: Xcode switches it to production when the build is exported for
    # the App Store / TestFlight.
    entitlement_add aps-environment "<string>development</string>"
    plist_add "$plist" UIBackgroundModes "<array>
		<string>remote-notification</string>
	</array>"
  fi
  return 0
}

patch_modules_android() {
  return 0
}

init_supabase() {
  [ "$BACKEND" = supabase ] || return 0
  # supabase/config.toml enables local RLS tests (supabase test db) and CI deploys.
  if command -v supabase >/dev/null 2>&1; then
    if supabase init </dev/null >supabase_init.log 2>&1 && [ -f supabase/config.toml ]; then
      ok "supabase init (config.toml for local tests + CI deploys)"; rm -f supabase_init.log
    else
      warn "supabase init failed — see supabase_init.log (run it later: supabase init)"
    fi
  else
    info "Supabase CLI not installed — run 'supabase init' later (brew install supabase/tap/supabase)."
  fi
}

verify_project() {
  step "Generating code & verifying"
  fl pub get >/dev/null
  fl gen-l10n >/dev/null
  # REST API client from api/openapi.yaml (lib/core/api/gen/, committed).
  if [ -f swagger_parser.yaml ]; then
    if dt run swagger_parser >swagger.log 2>&1; then rm -f swagger.log; ok "API client generated from api/openapi.yaml"
    else cat swagger.log; die "swagger_parser failed (api/openapi.yaml) — see above."; fi
    # freezed / Retrofit parts (*.freezed.dart, *.g.dart), committed too.
    if [ "$API_STYLE" != plain ]; then
      if dt run build_runner build -d >build_runner.log 2>&1; then rm -f build_runner.log; ok "build_runner: $API_STYLE_LABEL"
      else tail -n 40 build_runner.log; die "build_runner failed — see above."; fi
    fi
  fi
  dt fix --apply >/dev/null 2>&1 || true
  if ! dt format . >format.log 2>&1; then
    cat format.log; die "dart format failed (syntax error in generated code) — see above."
  fi
  rm -f format.log
  # Golden baselines (test/golden/goldens/) are made here once, from the
  # generated screens; later changes update them on purpose.
  if [ -f test/golden/golden_test.dart ] && ! fl test --update-goldens test/golden >goldens.log 2>&1; then
    warn "Couldn't create the golden images — see goldens.log (flutter test --update-goldens test/golden)"
    if $STRICT; then tail -n 40 goldens.log; die "--strict: goldens failed."; fi
  fi
  rm -f goldens.log

  ANALYZE_OK=skipped; TESTS_OK=skipped
  if $SKIP_CHECKS; then info "Checks skipped (--skip-checks)"; return 0; fi
  if fl analyze >analyze.log 2>&1; then ANALYZE_OK=yes; ok "flutter analyze: no issues"; rm -f analyze.log
  else ANALYZE_OK=no; warn "flutter analyze found issues — see $PROJECT_DIR/analyze.log"; fi
  if fl test >test.log 2>&1; then TESTS_OK=yes; ok "flutter test: all passed"; rm -f test.log
  else TESTS_OK=no; warn "Some tests failed — see $PROJECT_DIR/test.log"; fi
  if $STRICT && { [ "$ANALYZE_OK" = no ] || [ "$TESTS_OK" = no ]; }; then
    [ -f analyze.log ] && cat analyze.log
    [ -f test.log ] && tail -n 80 test.log
    die "--strict: analyze/tests failed."
  fi
}

init_git() {
  step "Git"
  git init -q -b main 2>/dev/null || { git init -q; git checkout -q -b main; }
  git config core.hooksPath .githooks
  git add -A
  local identity=""
  if [ -z "$(git config user.email || true)" ]; then
    identity="-c user.name=$DEVELOPER_NAME -c user.email=$SUPPORT_EMAIL"
    warn "git user.email isn't set — first commit authored as $SUPPORT_EMAIL. Run: git config --global user.email you@example.com"
  fi
  # shellcheck disable=SC2086
  git ${identity:+-c "user.name=$DEVELOPER_NAME" -c "user.email=$SUPPORT_EMAIL"} commit -q --no-verify \
    -m "chore: bootstrap project from flutter-project-kit"
  ok "Repository initialised on main (hooks: format + analyze + conventional commits)"
}

setup_github() {
  [ "$CREATE_REPO" = "yes" ] || return 0
  $HAS_GH || { warn "GitHub CLI unavailable — skipping repo creation."; return 0; }
  step "GitHub"
  local repo="$PROJECT_NAME"
  [ -n "$GITHUB_OWNER" ] && repo="$GITHUB_OWNER/$PROJECT_NAME"
  if ! gh repo create "$repo" "--$VISIBILITY" --description "$DESCRIPTION" --source . --remote origin >/dev/null; then
    warn "gh repo create failed — create it manually and push."
    return 0
  fi
  ok "Created $repo"
  gh repo edit "$repo" --enable-squash-merge --enable-merge-commit=false --enable-rebase-merge=false \
    --delete-branch-on-merge --enable-auto-merge >/dev/null 2>&1 || true

  if [ "$CI" = "github" ] && [ "$VISIBILITY" = "public" ]; then
    gh api -X POST "repos/$repo/pages" -f build_type=workflow >/dev/null 2>&1 \
      && ok "GitHub Pages enabled (website/ deploys automatically)" \
      || warn "Couldn't enable GitHub Pages — enable it in Settings → Pages → Source: GitHub Actions."
  fi
  git push -q -u origin main && ok "Pushed main (chore commit — no store release is triggered)"

  # main only changes through PRs whose checks pass (you can still push as
  # admin in an emergency). Free private repos don't support this — skipped.
  local checks='"PR title"'
  [ "$CI" = "github" ] && checks='"Format · analyze · test", "Security scan · secrets · dependencies · database", "PR title"'
  if printf '{"required_status_checks":{"strict":true,"contexts":[%s]},"enforce_admins":false,"required_pull_request_reviews":null,"restrictions":null,"allow_force_pushes":false,"allow_deletions":false,"required_conversation_resolution":true}' "$checks" \
      | gh api -X PUT "repos/$repo/branches/main/protection" --input - >/dev/null 2>&1; then
    ok "Branch protection on main (required checks: $(printf '%s' "$checks" | tr -d '"'))"
  else
    warn "Couldn't protect main (private repos need a paid GitHub plan) — PR checks still run."
  fi

  # Secrets (GitHub secrets, or Codemagic app + variables via its API). Needs
  # your Mac: the app's Android keystore is generated and backed up in
  # ~/.app-secrets/apps/<repo>/ by tool/setup_secrets.sh.
  if [ -f "$APP_SECRETS_DIR/shared.env" ] && command -v keytool >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
    if APP_SECRETS_DIR="$APP_SECRETS_DIR" ./tool/setup_secrets.sh; then SECRETS_DONE=true
    else warn "Some secrets weren't set — re-run tool/setup_secrets.sh"; fi
  fi
}

print_next_steps() {
  step "Done 🎉  $APP_NAME is ready at $PROJECT_DIR"
  [ -n "${WARNINGS:-}" ] && printf '%sWarnings:%s\n%s\n' "$C_YELLOW" "$C_RESET" "$WARNINGS"
  cat <<EOF
Next steps (also in docs/getting_started.md):
  1. cd $PROJECT_DIR
  2. Fill env/*.json (${BACKEND_LABEL} config, PostHog key, ${MONITORING_LABEL} id) —
     tool/setup_secrets.sh fills most of it (docs/backend.md).
$( [ "$BACKEND" = firebase ] \
  && echo "  3. Firebase: tool/setup_secrets.sh creates the projects, apps, Firestore + CI key; then Actions → Firebase deploy (rules, indexes, app_versions)" \
  || echo "  3. Supabase → SQL editor → run supabase/migrations/0001_app_versions.sql (or Actions → Supabase deploy)" )
  4. Run:  ./scripts/run.sh $DEFAULT_ENV
  5. Stores (first time only): create the app in Play Console + App Store Connect,
     upload the first AAB to Play manually.
EOF
  local where="GitHub secrets"; [ "$CI" = "codemagic" ] && where="Codemagic (adds the app + group ${PROJECT_NAME}_secrets)"
  if [ "${SECRETS_DONE:-false}" != true ]; then
    echo "  6. Secrets (on your Mac, inside the clone): tool/setup_secrets.sh → $where"
    echo "     → generates + backs up this app's keystore in ~/.app-secrets/apps/$PROJECT_NAME."
  else
    echo "  6. Secrets: done → $where (keystore backed up in $APP_SECRETS_DIR/apps/$PROJECT_NAME — keep a backup!)"
  fi
  [ -n "$DEEPLINK_DOMAIN" ] && echo "  7. Deep links: enable Associated Domains for $PACKAGE_ID in the Apple Developer portal and host website/.well-known on https://$DEEPLINK_DOMAIN"
  echo
  echo "From now on: commit with conventional messages (feat:, fix:, …), open a PR, merge → the stores get a new release."
}

render_only() {
  # Templates only, no Flutter: used by kit sync to compare kit versions.
  HAS_GH=false; CREATE_REPO=no
  collect_answers >/dev/null
  derive_values
  mkdir -p "$RENDER_ONLY"
  cd "$RENDER_ONLY"
  render_templates
}

# For scripts/add_module.sh: the module packages, or the native setup
# (entitlements, Info.plist, privacy manifest) for the project's answers.
module_tasks() {
  HAS_GH=false; CREATE_REPO=no
  collect_answers >/dev/null
  derive_values
  if $MODULE_PACKAGES; then module_packages; return 0; fi
  cd "$PATCH_NATIVE"
  WARNINGS=""
  patch_modules_android
  patch_modules_ios
  if [ -f ios/Runner/PrivacyInfo.xcprivacy ] && [ -f ios/Runner.xcodeproj/project.pbxproj ]; then
    python3 "$KIT_DIR/kit_tools/xcode_add_resource.py" ios/Runner.xcodeproj/project.pbxproj PrivacyInfo.xcprivacy
  fi
  [ -z "$WARNINGS" ] || printf '%s' "$WARNINGS" >&2
}

main() {
  parse_args "$@"
  load_config
  if $MODULE_PACKAGES || [ -n "$PATCH_NATIVE" ]; then module_tasks; exit 0; fi
  if [ -n "$RENDER_ONLY" ]; then render_only; exit 0; fi
  preflight
  collect_answers
  derive_values
  print_summary
  create_flutter_project
  set_package_id
  add_dependencies
  setup_fonts
  make_branding
  setup_flavors
  setup_branding
  apply_templates
  update_gitignore
  patch_android
  patch_ios
  init_supabase
  verify_project
  init_git
  setup_github
  print_next_steps
}

main "$@"
