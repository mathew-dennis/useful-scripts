#!/bin/bash

# Array containing all projects
ALL_PROJECTS=(
  "cutie-home"
  "cutie-launcher"
  "libcutiedesktopfileparser"
  "qml-module-cutiewlc"
  "cutie-wlc"
  "libcutiewlc"
  "cutie-settings"
  "cutie-panel"
  "libcutiesysteminfo"
  "libcutiedatetime"
  "libcutiewaydroid"
  "libcutiebluetooth"
  "libcutiescreenlock"
  "qml-module-cutie"
  "libcutiebattery"
  "cutie-system-monitor"
  "cutie-the-explorer"
  "cutie-music"
  "cutie-notes"
  "cutie-gallery"
  "libatmosphere"
  "cutie-calculator"
  "libcutiestore"
  "qt6-qpa-hwcomposer-plugin"
  "mobile-power-saver"
)

# Display chain projects list
DISPLAY_CHAIN_PROJECTS=(
  "cutie-wlc"
  "qt6-qpa-hwcomposer-plugin"
)

# Install build dependencies without ever removing installed packages
# (apt would otherwise remove droidian-base to downgrade libnl)
install_build_deps() {
  local project=$1

  if ! sudo apt-get -y --no-remove build-dep .; then
    echo "Warning: build-dep failed for $project, trying to continue..."
  fi
}

# The libnl -dev packages in the repo are older than the installed libnl
# runtime, apt would downgrade it. Extract only headers and .pc files in a
# private directory and build against the installed runtime libraries.
setup_libnl_headers() {
  local dir="$HOME/.cache/mps-libnl-dev"
  local pcdir libdir

  if ! pkg-config --exists libnl-genl-3.0 && [ ! -d "$dir/root" ]; then
    mkdir -p "$dir" || return 1
    (
      cd "$dir" || exit 1
      apt-get download libnl-3-dev libnl-genl-3-dev || exit 1
      for deb in ./*.deb; do dpkg-deb -x "$deb" root || exit 1; done
    ) || { echo "Warning: can't get libnl headers"; rm -rf "$dir"; return 1; }

    pcdir=$(dirname "$(find "$dir/root" -name libnl-3.0.pc | head -n 1)")
    sed -i "s|^prefix=/usr|prefix=$dir/root/usr|" "$pcdir"/libnl-*.pc

    # .so dev symlinks point to files that are not extracted: use system libs
    libdir=$(dirname "$pcdir")
    for so in "$libdir"/libnl-*.so; do
      ln -sf "/usr/lib/$(basename "$libdir")/$(basename "$so").200" "$so"
    done
  fi

  pcdir=$(dirname "$(find "$dir/root" -name libnl-3.0.pc 2>/dev/null | head -n 1)")
  [ -d "$pcdir" ] && export PKG_CONFIG_PATH="$pcdir:$PKG_CONFIG_PATH"
  return 0
}

# Meson tools and libnl headers matching the installed libnl runtime
install_meson_deps() {
  if ! command -v meson >/dev/null || ! command -v ninja >/dev/null; then
    sudo apt-get -y --no-remove install meson ninja-build
  fi

  setup_libnl_headers
}

# Build function
build_project() {
  local project=$1
  local base_dir=$(pwd)

  echo "Building $project ..."
  sleep .5

  if [ -d "$project" ]; then
    echo "Directory $project exists. Pulling latest changes..."
    cd "$project" || exit 1
    git pull
  else
    echo "Cloning $project repository..."
    sudo apt-get -y install git
    git clone --depth=1 "https://github.com/mathew-dennis/$project.git"
    cd "$project" || exit 1
    install_build_deps "$project"
  fi

  # Clean up old build dir if it exists from a previous pull run
  rm -rf build
  mkdir build
  cd build || exit 1

  if [ -f ../meson.build ]; then
    # Meson project
    install_meson_deps
    meson setup . .. --prefix=/usr -Dmm=false  || { echo "Meson failed for $project."; exit 1; }
    ninja || { echo "Ninja failed for $project."; exit 1; }

    # Install the project
    sudo ninja install || { echo "Installation failed for $project."; exit 1; }
  else
    # Run cmake and make
    cmake --install-prefix=/usr .. || { echo "CMake failed for $project."; exit 1; }
    make || { echo "Make failed for $project."; exit 1; }

    # Install the project
    sudo make install || { echo "Installation failed for $project."; exit 1; }
  fi

  echo "$project has been successfully built and installed!"
  echo "----------------------------------------------------"

  # Return to base directory for sequential calls
  cd "$base_dir" || exit 1
}

# Print dynamic menu
echo "Welcome to Cutie Generic Project Builder"
echo "Please input a project name or number to build"
echo "Available projects are:"
echo "   0: Build ALL projects"
echo "   d: Build display chain (cutie-wlc, qt6-qpa-hwcomposer-plugin, cutie-music, cutie-panel, cutie-home)"

for i in "${!ALL_PROJECTS[@]}"; do
  printf "%3d: %s\n" "$((i + 1))" "${ALL_PROJECTS[$i]}"
done

read -p "Please input project name or number: " input

# Handle option 0 (Build All)
if [[ "$input" == "0" || "$input" == "all" ]]; then
  echo "Starting build process for ALL projects..."
  for proj in "${ALL_PROJECTS[@]}"; do
    build_project "$proj"
  done
  echo "All projects have been successfully built and installed!"
  exit 0
fi

# Handle display chain option
if [[ "$input" == "d" || "$input" == "display-chain" ]]; then
  echo "Starting build process for display chain..."
  for proj in "${DISPLAY_CHAIN_PROJECTS[@]}"; do
    rm -rf "$proj"
    build_project "$proj"
  done
  echo "Display chain projects have been successfully built and installed!"
  exit 0
fi

# Convert numeric input to name, or pass raw string
if [[ "$input" =~ ^[0-9]+$ ]]; then
  project="${ALL_PROJECTS[$((input - 1))]}"
else
  project="$input"
fi

# Validate target against array
if [[ -z "$project" ]] || [[ " ${ALL_PROJECTS[*]} " != *" $project "* ]]; then
  echo "Invalid input. Please try again."
  exit 1
fi

# Execute build for the selected project
build_project "$project"
