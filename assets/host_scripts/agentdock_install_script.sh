set -e
export AGENTDOCK_SKIP_TMUX=1
export AGENTDOCK_SKIP_ADSM=1
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh"
curl -fsSL {{url}} | bash
