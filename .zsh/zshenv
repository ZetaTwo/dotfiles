#
# Defines environment variables.
#
# Authors:
#   Sorin Ionescu <sorin.ionescu@gmail.com>
#

# Ensure that a non-login, non-interactive shell has a defined environment.
if [[ ( "$SHLVL" -eq 1 && ! -o LOGIN ) && -s "${ZDOTDIR:-$HOME}/.zprofile" ]]; then
  source "${ZDOTDIR:-$HOME}/.zprofile"
fi

. "$HOME/.cargo/env"
. "$HOME/.atuin/bin/env"
export SDCCDIR="$HOME/tools/sdcc"
export PIN_ROOT="$HOME/tools/pin"
export BUN_INSTALL="$HOME/.bun"
