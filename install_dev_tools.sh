#!/usr/bin/env bash
#
# install_dev_tools.sh
#
# Installs the basic DevOps toolset on Ubuntu / Debian:
#   - Docker Engine
#   - Docker Compose (v2 plugin)
#   - Python 3.9+ (with pip)
#   - Django (via pip)
#
# Each tool is checked first and installed only if it is missing,
# so the script is safe to run multiple times.
#
# Usage:
#   chmod u+x install_dev_tools.sh
#   ./install_dev_tools.sh

set -euo pipefail

readonly MIN_PYTHON_MAJOR=3
readonly MIN_PYTHON_MINOR=9

PYTHON_BIN=""
APT_UPDATED=0

# ---------- helpers ----------------------------------------------------------

log()  { printf '\e[1;34m[INFO]\e[0m  %s\n' "$*"; }
ok()   { printf '\e[1;32m[OK]\e[0m    %s\n' "$*"; }
warn() { printf '\e[1;33m[WARN]\e[0m  %s\n' "$*"; }
die()  { printf '\e[1;31m[ERROR]\e[0m %s\n' "$*" >&2; exit 1; }

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Use sudo only when the script is not already running as root.
if [[ "${EUID}" -eq 0 ]]; then
    SUDO=""
else
    command_exists sudo || die "sudo is required when running as a non-root user."
    SUDO="sudo"
fi

apt_update_once() {
    if [[ "${APT_UPDATED}" -eq 0 ]]; then
        log "Updating apt package index..."
        ${SUDO} apt-get update -y
        APT_UPDATED=1
    fi
}

apt_install() {
    apt_update_once
    ${SUDO} env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot detect the OS: /etc/os-release not found."
    # shellcheck source=/dev/null
    . /etc/os-release
    case "${ID}" in
        ubuntu|debian) ok "Detected ${PRETTY_NAME}." ;;
        *) die "Unsupported OS '${ID}'. This script supports Ubuntu and Debian only." ;;
    esac
}

# ---------- Docker -----------------------------------------------------------

add_docker_apt_repo() {
    local keyring="/etc/apt/keyrings/docker.asc"
    local list="/etc/apt/sources.list.d/docker.list"

    if [[ -f "${list}" ]]; then
        log "Docker apt repository is already configured."
        return
    fi

    log "Adding the official Docker apt repository..."
    apt_install ca-certificates curl

    # shellcheck source=/dev/null
    . /etc/os-release
    ${SUDO} install -m 0755 -d /etc/apt/keyrings
    ${SUDO} curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o "${keyring}"
    ${SUDO} chmod a+r "${keyring}"

    echo "deb [arch=$(dpkg --print-architecture) signed-by=${keyring}] \
https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
        | ${SUDO} tee "${list}" >/dev/null

    APT_UPDATED=0  # new repo -> index must be refreshed
}

install_docker() {
    if command_exists docker; then
        ok "Docker is already installed: $(docker --version)"
        return
    fi

    log "Installing Docker..."
    add_docker_apt_repo
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin

    # Start the daemon where systemd is available (not inside containers/WSL1).
    if command_exists systemctl && [[ -d /run/systemd/system ]]; then
        ${SUDO} systemctl enable --now docker
    fi

    # Allow the current user to run docker without sudo.
    if [[ -n "${SUDO}" ]] && ! id -nG "${USER}" | grep -qw docker; then
        ${SUDO} usermod -aG docker "${USER}"
        warn "User '${USER}' added to the 'docker' group. Log out and back in to apply it."
    fi

    ok "Docker installed: $(docker --version)"
}

# ---------- Docker Compose ---------------------------------------------------

install_docker_compose() {
    if docker compose version >/dev/null 2>&1; then
        ok "Docker Compose is already installed: $(docker compose version)"
        return
    fi
    if command_exists docker-compose; then
        ok "Docker Compose (standalone) is already installed: $(docker-compose --version)"
        return
    fi

    log "Installing Docker Compose plugin..."
    add_docker_apt_repo
    apt_install docker-compose-plugin
    ok "Docker Compose installed: $(docker compose version)"
}

# ---------- Python -----------------------------------------------------------

# Returns 0 if the given interpreter is Python >= MIN_PYTHON_MAJOR.MIN_PYTHON_MINOR.
python_is_supported() {
    "$1" -c "import sys; sys.exit(0 if sys.version_info >= (${MIN_PYTHON_MAJOR}, ${MIN_PYTHON_MINOR}) else 1)" \
        >/dev/null 2>&1
}

# Finds the first suitable interpreter and stores it in PYTHON_BIN.
find_python() {
    local candidate
    for candidate in python3 python3.13 python3.12 python3.11 python3.10 python3.9; do
        if command_exists "${candidate}" && python_is_supported "${candidate}"; then
            PYTHON_BIN="$(command -v "${candidate}")"
            return 0
        fi
    done
    return 1
}

install_python() {
    if find_python; then
        ok "Python is already installed: $(${PYTHON_BIN} --version) (${PYTHON_BIN})"
    else
        log "Python ${MIN_PYTHON_MAJOR}.${MIN_PYTHON_MINOR}+ not found. Installing..."
        apt_install python3 python3-pip python3-venv

        # Older releases (e.g. Ubuntu 20.04) ship python3 < 3.9: install 3.9 explicitly.
        if ! find_python; then
            apt_install python3.9 python3.9-venv
            find_python || die "Could not install Python ${MIN_PYTHON_MAJOR}.${MIN_PYTHON_MINOR}+."
        fi
        ok "Python installed: $(${PYTHON_BIN} --version) (${PYTHON_BIN})"
    fi

    if "${PYTHON_BIN}" -m pip --version >/dev/null 2>&1; then
        ok "pip is already installed: $("${PYTHON_BIN}" -m pip --version)"
    else
        log "Installing pip..."
        apt_install python3-pip
        "${PYTHON_BIN}" -m pip --version >/dev/null 2>&1 \
            || die "pip is not available for ${PYTHON_BIN}."
        ok "pip installed: $("${PYTHON_BIN}" -m pip --version)"
    fi
}

# ---------- Django -----------------------------------------------------------

install_django() {
    local version
    if version="$("${PYTHON_BIN}" -c 'import django; print(django.get_version())' 2>/dev/null)"; then
        ok "Django is already installed: ${version}"
        return
    fi

    log "Installing Django via pip..."
    local pip_args=(install --user Django)

    # Debian 12+ / Ubuntu 23.04+ mark the system Python as "externally managed"
    # (PEP 668); pip refuses to install packages there without this flag.
    if "${PYTHON_BIN}" -m pip install --help 2>/dev/null | grep -q -- '--break-system-packages'; then
        pip_args+=(--break-system-packages)
    fi

    "${PYTHON_BIN}" -m pip "${pip_args[@]}"

    version="$("${PYTHON_BIN}" -c 'import django; print(django.get_version())')"
    ok "Django installed: ${version}"

    if ! command_exists django-admin; then
        warn "django-admin is in ~/.local/bin; add it to PATH: export PATH=\"\$HOME/.local/bin:\$PATH\""
    fi
}

# ---------- main -------------------------------------------------------------

main() {
    check_os
    install_docker
    install_docker_compose
    install_python
    install_django
    ok "All tools are installed."
}

main "$@"
