#!/bin/bash
set -o pipefail

# Base directory and isolated install prefix
BASE_DIR="$HOME/Desktop/cutie"
export PREFIX="$BASE_DIR/install"
export PKG_CONFIG_PATH="$PREFIX/lib/x86_64-linux-gnu/pkgconfig:$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
export CMAKE_PREFIX_PATH="$PREFIX:${CMAKE_PREFIX_PATH:-}"

USER_APPS_DIR="$HOME/.local/share/applications"
USER_ICONS_DIR="$HOME/.local/share/icons"

# All projects in dependency (build) order; menu numbers are index + 1
PROJECTS=(
    layer-shell-qt libcutiewlc libcutiestore libcutievolume libcutiefeedback
    libcutienetworking libcutiemodem libcutiedesktopfileparser
    libcutiesysteminfo libcutiewaydroid libcutiedatetime libatmosphere
    qt6-screencopy qt6-foreign-toplevel-management qt6-output-power-management
    atmospheres qml-module-cutiewlc qml-module-cutie cutie-wlc cutie-home
    cutie-launcher cutie-panel cutie-keyboard cutie-settings cutie-the-explorer
)

# Subset required for building Cutie apps
ESSENTIALS=(libcutiestore libatmosphere atmospheres libcutiefeedback qml-module-cutie)

# System components and libraries to exclude from launcher entries (substring match)
SKIP_LAUNCHER_PATTERNS=(
    cutie-wlc cutie-home cutie-launcher cutie-panel cutie-keyboard
    cutie-screenlock libcutie libatmosphere qml-module- qt6-
    layer-shell-qt atmospheres
)

# Base build tools, Qt6/Wayland dev packages, and QML runtime dependencies
BASE_PACKAGES=(
    build-essential cmake dpkg-dev pkg-config git
    qt6-base-dev qt6-base-private-dev qt6-declarative-dev
    qt6-wayland-dev qt6-wayland-dev-tools libwayland-dev
    qt6-tools-dev qt6-tools-dev-tools
    qml6-module-qt5compat-graphicaleffects
)

# --- Setup & Helpers ---

setup_prefix() {
    mkdir -p "$BASE_DIR" "$PREFIX/bin" "$PREFIX/share" "$PREFIX/lib/cmake/LayerShellQt6"

    echo 'include("${CMAKE_CURRENT_LIST_DIR}/../LayerShellQt/LayerShellQtConfig.cmake")' \
        > "$PREFIX/lib/cmake/LayerShellQt6/LayerShellQt6Config.cmake"

    # Local wrapper so launched apps find $PREFIX libs, QML modules, and plugins
    cat > "$PREFIX/bin/cutie-env" <<EOF
#!/bin/bash
export PATH="$PREFIX/bin:\$PATH"
export LD_LIBRARY_PATH="$PREFIX/lib:$PREFIX/lib/x86_64-linux-gnu:\${LD_LIBRARY_PATH:-}"
export QML_IMPORT_PATH="$PREFIX/lib/qt6/qml:\${QML_IMPORT_PATH:-}"
export QML2_IMPORT_PATH="$PREFIX/lib/qt6/qml:\${QML2_IMPORT_PATH:-}"
export QT_PLUGIN_PATH="$PREFIX/lib/qt6/plugins:\${QT_PLUGIN_PATH:-}"
export XDG_DATA_DIRS="$PREFIX/share:\${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "\$@"
EOF
    chmod +x "$PREFIX/bin/cutie-env"
}

ensure_base_tools() {
    local pkg missing=()
    local pkgs=("${BASE_PACKAGES[@]}")

    # Include qt6-wayland-private-dev only if available in this Ubuntu release
    apt-cache show qt6-wayland-private-dev >/dev/null 2>&1 && pkgs+=(qt6-wayland-private-dev)

    for pkg in "${pkgs[@]}"; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Installing missing base/Qt6 packages: ${missing[*]}..."
        sudo apt-get update && sudo apt-get install -y "${missing[@]}" || exit 1
    fi
}

repo_org() {
    case $1 in
        layer-shell-qt) echo KDE ;;
        qt6-screencopy|atmospheres|libcutiestore|\
        qt6-foreign-toplevel-management|qt6-output-power-management|cutie-panel|\
        libcutievolume|libcutiefeedback|cutie-keyboard|libcutienetworking|libcutiemodem)
            echo cutie-shell ;;
        *) echo mathew-dennis ;;
    esac
}

# Install Debian build-deps while skipping Cutie packages built from source here
install_build_deps() {
    local skip deps
    skip=$(IFS='|'; echo "${PROJECTS[*]}")
    deps=$(dpkg-checkbuilddeps 2>&1 \
        | sed -n 's/.*Unmet build dependencies: //p' \
        | sed -E 's/\([^)]*\)|\[[^]]*\]|<[^>]*>//g; s/\|[[:space:]]*[^[:space:]]+//g' \
        | tr -s ' ' '\n' | grep -vE "^($skip)|^$")

    if [ -n "$deps" ]; then
        sudo apt-get -y install $deps || echo "Note: some build dependencies could not be installed."
    fi
}

# --- Launcher & Icon Management ---

is_skipped_desktop_file() {
    local file=$1
    local name pattern
    name=$(basename "$file" | tr '[:upper:]' '[:lower:]')

    # Skip hidden/background entries
    grep -qiE '^(NoDisplay|Hidden)=true' "$file" && return 0

    for pattern in "${SKIP_LAUNCHER_PATTERNS[@]}"; do
        [[ "$name" == *"$pattern"* ]] && return 0
    done
    return 1
}

sync_launcher_entries() {
    local src_apps="$PREFIX/share/applications"
    local src_icons="$PREFIX/share/icons"
    local app_count=0 icon_count=0

    # 1. Sync user-facing .desktop files, fixing hardcoded /usr/bin/ paths and wrapping Exec=
    if [ -d "$src_apps" ]; then
        mkdir -p "$USER_APPS_DIR"
        shopt -s nullglob
        for f in "$src_apps"/*.desktop; do
            is_skipped_desktop_file "$f" && continue
            local dest="$USER_APPS_DIR/$(basename "$f")"
            sed -e "s|/usr/bin/|$PREFIX/bin/|g" \
                -e "s|^Exec=|Exec=$PREFIX/bin/cutie-env |" "$f" > "$dest"
            chmod +x "$dest"
            ((++app_count))
        done
        shopt -u nullglob
    fi

    # 2. Symlink app icons into ~/.local/share/icons preserving folder structure
    if [ -d "$src_icons" ]; then
        while IFS= read -r -d '' icon; do
            local rel="${icon#"$src_icons/"}"
            local dest="$USER_ICONS_DIR/$rel"
            mkdir -p "$(dirname "$dest")"
            ln -sf "$icon" "$dest"
            ((++icon_count))
        done < <(find "$src_icons" -type f -print0)
    fi

    if [ "$app_count" -gt 0 ] || [ "$icon_count" -gt 0 ]; then
        command -v update-desktop-database >/dev/null && update-desktop-database "$USER_APPS_DIR" 2>/dev/null
        echo "Launcher synced: $app_count app(s), $icon_count icon symlink(s)."
    fi
}

remove_launcher_entries() {
    local removed_apps=0 removed_icons=0

    # 1. Scan ~/.local/share/applications for .desktop files pointing to $PREFIX
    if [ -d "$USER_APPS_DIR" ]; then
        shopt -s nullglob
        for f in "$USER_APPS_DIR"/*.desktop; do
            if grep -qF "$PREFIX" "$f"; then
                rm -f "$f"
                ((++removed_apps))
            fi
        done
        shopt -u nullglob
    fi

    # 2. Remove icon symlinks pointing into $PREFIX/share/icons
    if [ -d "$USER_ICONS_DIR" ]; then
        while IFS= read -r -d '' link; do
            if [[ "$(readlink "$link")" == "$PREFIX/"* ]]; then
                rm -f "$link"
                ((++removed_icons))
            fi
        done < <(find "$USER_ICONS_DIR" -type l -print0)
    fi

    command -v update-desktop-database >/dev/null && update-desktop-database "$USER_APPS_DIR" 2>/dev/null
    echo "Removed $removed_apps launcher entry(s) and $removed_icons icon symlink(s) for $PREFIX."
}

# --- Build ---

build_project() {
    local project=$1
    local org clone_args=()

    echo "=========================================="
    echo "BUILDING (PREFIX): $project"
    echo "=========================================="

    cd "$BASE_DIR" || return 1

    if [ -d "$project" ]; then
        echo "Updating $project..."
        git -C "$project" pull || return 1
    else
        org=$(repo_org "$project")
        [[ "$project" == "layer-shell-qt" ]] && clone_args=(--branch v6.4.6)
        echo "Cloning $org/$project..."
        git clone --depth=1 "${clone_args[@]}" "https://github.com/$org/$project.git" || return 1
    fi

    cd "$project" || return 1
    install_build_deps

    # Non-CMake projects (e.g., atmospheres)
    if [ ! -f CMakeLists.txt ]; then
        echo "No CMakeLists.txt found. Copying files to $PREFIX/share..."
        cp -rv ./* "$PREFIX/share/"
        return 0
    fi

    rm -rf build && mkdir build && cd build || return 1
    cmake .. \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_PREFIX_PATH="$PREFIX" \
        -DCMAKE_INSTALL_BINDIR=bin \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DKDE_INSTALL_QTPLUGINDIR="$PREFIX/lib/qt6/plugins" \
        -DKDE_INSTALL_QMLDIR="$PREFIX/lib/qt6/qml" \
        -DQT_PLUGIN_INSTALL_DIR="$PREFIX/lib/qt6/plugins" &&
    make -j"$(nproc)" &&
    make install || { echo "Build or install failed for $project."; return 1; }

    echo "Successfully built and installed $project to $PREFIX"
}

# --- Main ---

setup_prefix

echo "Welcome to Cutie Local Project Builder (Prefix: $PREFIX)"
echo "Available options:"
echo "   0: BUILD ALL IN ORDER"
echo "   e: BUILD ESSENTIALS FOR CUTIE APPS (${ESSENTIALS[*]})"
echo "   r: REMOVE LAUNCHER ICONS FOR THIS PREFIX"
for i in "${!PROJECTS[@]}"; do
    printf '  %2d: %s\n' $((i + 1)) "${PROJECTS[i]}"
done

read -rp "Please input option, project name, or number: " input

case $input in
    0|all)        set -- "${PROJECTS[@]}" ;;
    e|essentials) set -- "${ESSENTIALS[@]}" ;;
    r|remove)     remove_launcher_entries; exit 0 ;;
    *)
        [[ $input =~ ^[1-9][0-9]*$ ]] && input="${PROJECTS[input-1]}"
        printf '%s\n' "${PROJECTS[@]}" | grep -qxF -- "$input" || { echo "Invalid input."; exit 1; }
        set -- "$input"
        ;;
esac

ensure_base_tools

for p; do
    build_project "$p" || exit 1
done

sync_launcher_entries
echo "DONE! Built and installed to $PREFIX: $*"
