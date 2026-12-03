#!/usr/bin/env bash
# Build a Debian package of the local CherryTree fork without changing its
# upstream version number or globally installing files.
set -euo pipefail

usage() {
    cat <<'HELP'
CherryTree (lokaler Fork): Debian-Paket erstellen

Aufruf (im Repository oder von einem beliebigen Verzeichnis):
  ./scripts/build-local-deb.sh

Das Skript:
  - prüft den Quellstand und liest die Paketbasis aus debian/changelog,
  - baut den lokalen CherryTree-Fork,
  - wählt automatisch die nächste noch freie lokale Paketrevision,
  - erzeugt build/cherrytree-local.deb und ein versioniertes Paket,
  - prüft die erzeugte Paketversion und zeigt die nächsten Schritte.

Kein manuelles Eintragen von Versions- oder Revisionsnummern nötig.
Es installiert nichts und aktualisiert auch nicht selbst den Git-Branch.

Beim nächsten CherryTree-Release: zuerst die persönliche
Betriebsdokumentation lesen (lokaler Einstiegspunkt: info.md).
HELP
}

die() {
    printf 'FEHLER: %s\n' "$*" >&2
    exit 1
}

require_tools() {
    local name
    for name in git dpkg-parsechangelog dpkg dpkg-deb dpkg-query cpack sha256sum cp; do
        command -v "$name" >/dev/null 2>&1 || die "Programm '$name' fehlt. Bitte installieren und erneut starten."
    done
}

check_source() {
    repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    [[ -f "$repo/build.sh" && -f "$repo/CMakeLists.txt" && -f "$repo/debian/changelog" ]] \
        || die "Kein vollständiges CherryTree-Quellrepository bei $repo gefunden."

    local branch
    branch="$(git -C "$repo" branch --show-current)"
    [[ "$branch" == 'local/project-cli' ]] \
        || die "Aktiver Branch ist '${branch:-DETACHED}', erwartet 'local/project-cli'. Bitte Branch prüfen."

    base_version="$(cd "$repo" && dpkg-parsechangelog -SVersion)"
    [[ "$base_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] \
        || die "Unerwartete Debian-Basisversion '$base_version' in debian/changelog. Bitte manuell prüfen."
    upstream_version="${base_version%-*}"
    debian_revision="${base_version##*-}"
    arch="$(dpkg --print-architecture)"

    if ! git -C "$repo" rev-parse -q --verify "refs/tags/v${upstream_version}" >/dev/null; then
        die "Tag v${upstream_version} fehlt. Bitte zuerst 'git fetch upstream --tags' ausführen."
    fi
    git -C "$repo" merge-base --is-ancestor "v${upstream_version}" HEAD \
        || die "Branch enthält v${upstream_version} nicht. Bitte zuerst gemäß Betriebsdokumentation auf das Release umstellen."

    if [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no)" ]]; then
        printf 'HINWEIS: Nicht committete Änderungen werden mitgebaut.\n' >&2
    fi
    printf 'CherryTree: %s | Debian-Basis: %s | Branch: %s | Architektur: %s\n' \
        "$upstream_version" "$base_version" "$branch" "$arch"
}

choose_revision() {
    installed_version="$(dpkg-query -W -f='${Version}' cherrytree 2>/dev/null || true)"
    # Eine ältere Quellversion niemals durch einen hohen lokalen Zähler "neuer" machen.
    local installed_base="${installed_version%%+ctproj*}"
    if [[ -n "$installed_version" ]] && dpkg --compare-versions "$base_version" lt "$installed_base"; then
        die "Installiert ist $installed_version, Quellstand nur $base_version (Downgrade). Bitte Git-Stand prüfen."
    fi

    local n=1
    while (( n <= 9999 )); do
        package_version="${base_version}+ctproj${n}"
        package_file="$repo/build/cherrytree_${package_version}_${arch}.deb"
        if [[ ! -e "$package_file" ]] && \
           { [[ -z "$installed_version" ]] || dpkg --compare-versions "$package_version" gt "$installed_version"; }; then
            local_revision="$n"
            return
        fi
        (( n += 1 ))
    done
    die 'Keine freie lokale Paketrevision bis ctproj9999 gefunden.'
}

build_package() {
    printf '\n[1/3] CherryTree bauen ...\n'
    ( cd "$repo" && ./build.sh rel notest )
    [[ -x "$repo/build/cherrytree" ]] || die 'Build lieferte kein build/cherrytree.'
    "$repo/build/cherrytree" --version 2>&1 | grep -Fq "CherryTree $upstream_version" \
        || die "Gebautes Programm meldet nicht CherryTree $upstream_version."
    "$repo/build/cherrytree" project --help >/dev/null 2>&1 \
        || die 'Gebautes Programm kennt die lokale Projekt-CLI nicht.'

    printf '\n[2/3] Paket %s erzeugen ...\n' "$package_version"
    ( cd "$repo/build" && cpack -G DEB \
        -D "CPACK_DEBIAN_PACKAGE_RELEASE=${debian_revision}+ctproj${local_revision}" \
        -D "CPACK_PACKAGE_FILE_NAME=cherrytree_${package_version}_${arch}" )

    [[ -f "$package_file" ]] || die "Paketdatei fehlt: $package_file"
    local actual_version actual_arch actual_name
    actual_version="$(dpkg-deb -f "$package_file" Version)"
    actual_arch="$(dpkg-deb -f "$package_file" Architecture)"
    actual_name="$(dpkg-deb -f "$package_file" Package)"
    [[ "$actual_name" == 'cherrytree' && "$actual_version" == "$package_version" && "$actual_arch" == "$arch" ]] \
        || die "Paketdaten unerwartet: $actual_name $actual_version $actual_arch (erwartet cherrytree $package_version $arch)."

    printf '\n[3/3] Stabile Installationsdatei bereitstellen ...\n'
    local stable="$repo/build/cherrytree-local.deb"
    cp -f -- "$package_file" "$stable"
    ( cd "$repo/build" && \
        sha256sum "$(basename "$package_file")" > "$(basename "$package_file").sha256" && \
        sha256sum cherrytree-local.deb > cherrytree-local.deb.sha256 )

    printf '\nFERTIG: %s\n' "$package_version"
    printf 'Paket: %s\n' "$package_file"
    printf 'Fester Paketpfad: %s\n' "$stable"
    [[ -z "$installed_version" ]] || printf 'Bisher installiert: %s\n' "$installed_version"
    cat <<'NEXT'

NÄCHSTE SCHRITTE (Betriebsdokumentation, Einstieg: info.md):
  1. Den Projekt-Regressionstest gemäß Betriebsdokumentation ausführen.
  2. CherryTree komplett beenden und CTB/Config sichern.
  3. Installation simulieren:
       sudo apt -s install ./build/cherrytree-local.deb
  4. Wenn die Simulation in Ordnung ist, installieren:
       sudo apt install ./build/cherrytree-local.deb
  5. Kontrolle:
       cherrytree --version
       cherrytree project --help

Falls das Paket auf 'hold' steht: Hinweise zu apt-mark in der Betriebsdokumentation beachten.
NEXT
}

main() {
    if [[ $# -eq 1 && ( "$1" == '-h' || "$1" == '--help' ) ]]; then
        usage
        return
    fi
    [[ $# -eq 0 ]] || { usage >&2; exit 2; }
    require_tools
    check_source
    choose_revision
    build_package
}

main "$@"
