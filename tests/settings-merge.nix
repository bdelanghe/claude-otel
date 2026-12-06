# The activation step that merges the telemetry env into Claude Code's settings.json, run as Home Manager runs it
# (bash, errexit, nounset, pipefail) against a scratch settings file:
# - other keys survive and the env is added;
# - an empty file (as `touch` leaves it) still gets the env;
# - a file that is not a JSON object fails the step, is left as it was, and leaves no temp file behind.
{ pkgs, hm, ... }:
let
  step = (hm { programs.claudeOtel = { enable = true; claudeSettingsFile = "./settings.json"; }; }).home.activation.claudeTelemetryEnv.data;
  # Followed by another block, as in the real activation script, so a failure the step swallows stays swallowed.
  script = pkgs.writeText "claude-telemetry-env" (step + "\ntrue # the next activation block\n");
in
pkgs.runCommand "claude-otel-settings-merge" { nativeBuildInputs = [ pkgs.jq ]; } ''
  activate() { bash -euo pipefail ${script}; }
  leftovers() { [ -z "$(find . -name 'settings.json.*')" ] || { echo "temp file left behind:" >&2; ls settings.json.* >&2; exit 1; }; }

  echo '{"model":"opus","env":{"FOO":"1"}}' > settings.json
  activate
  jq -e '.model == "opus" and .env.FOO == "1" and .env.CLAUDE_CODE_ENABLE_TELEMETRY == "1"' settings.json >/dev/null

  : > settings.json
  activate
  jq -e '.env.CLAUDE_CODE_ENABLE_TELEMETRY == "1"' settings.json >/dev/null || { echo "empty settings.json not merged: '$(cat settings.json)'" >&2; exit 1; }
  leftovers

  for bad in '{"env": ' '[1]'; do
    printf '%s' "$bad" > settings.json
    if activate; then echo "activation succeeded on settings.json = '$bad'" >&2; exit 1; fi
    [ "$(cat settings.json)" = "$bad" ]
    leftovers
  done
  touch $out
''
