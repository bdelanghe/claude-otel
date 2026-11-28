# `home-manager switch --dry-run` sets DRY_RUN, and Home Manager's contract is that an activation block then only reports
# what it would do. Both of this module's blocks, run that way against a scratch home, must write nothing there; run live,
# they still write the settings file and the credential.
{ pkgs, lib, hm, home-manager, ... }:
let
  activation = (hm { programs.claudeOtel.enable = true; }).home.activation;
  # The blocks carry absolute paths under the test home (/Users/t) and macOS's own openssl and base64; point both at the build.
  retarget = lib.replaceStrings [ "/Users/t" "/usr/bin/openssl" "/usr/bin/base64" ] [ "$TESTHOME" "${pkgs.openssl}/bin/openssl" "${pkgs.coreutils}/bin/base64" ];
  script = pkgs.writeText "claude-otel-activation" ''
    source ${home-manager}/lib/bash/home-manager.sh
    ${retarget activation.claudeTelemetryEnv.data}
    ${retarget activation.openobserveAuth.data}
  '';
in
pkgs.runCommand "claude-otel-dry-run" { } ''
  export TESTHOME=$TMPDIR/home
  mkdir "$TESTHOME"
  DRY_RUN=1 bash -euo pipefail ${script}
  written=$(find "$TESTHOME" -mindepth 1)
  [ -z "$written" ] || { echo "dry run wrote:" >&2; echo "$written" >&2; exit 1; }

  bash -euo pipefail ${script}
  # One test per line: errexit skips a failure on the left of &&.
  [ -s "$TESTHOME/.claude/settings.json" ]
  [ -s "$TESTHOME/.local/state/openobserve/auth.env" ]
  touch $out
''
