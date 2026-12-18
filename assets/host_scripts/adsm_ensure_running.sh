set +e
export PATH="$HOME/.local/bin:$PATH"
command -v agentdock-adsm >/dev/null || exit 1
agentdock-adsm ensure-running
exit 0
