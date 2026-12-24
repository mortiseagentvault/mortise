# Sourced by the guests' builds. RUSTC_BOOTSTRAP lets the compiler build core and std for the guests' targets
# (build-std), which needs the toolchain's rust-src. The deployed programs were built with rustc 1.97.0.
export RUSTC_BOOTSTRAP=1 RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.97.0}"
case "$(rustc --version 2>/dev/null)" in
  "rustc 1.97.0 "*) ;;
  *) echo "the guests are built with rustc 1.97.0: rustup toolchain install 1.97.0 --component rust-src"; exit 1 ;;
esac
