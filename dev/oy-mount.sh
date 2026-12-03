# Sourced by dev/cargo and dev/fuzz ($root set): while dev/oy-local.sh is on, the Oy checkout it names has to be in
# the container at the path .cargo/oy-local.toml gives (relative to the repository, which is /yo there).
oy_mount=""
if [ -f "$root/.cargo/oy-local.toml" ]; then
  oy=$(sed -n 's/^oyip = { path = "\(.*\)\/protocol" }$/\1/p' "$root/.cargo/oy-local.toml")
  case "$oy" in
    /*) oy_mount="-v $oy:$oy" ;;
    ?*) oy_mount="-v $root/$oy:/yo/$oy" ;;
  esac
fi
