#
# Sourced by every zsh, including scripts. Keep it minimal; environment and
# PATH belong in .zprofile.
#

# Prezto runs compinit; stop Ubuntu's /etc/zsh/zshrc from running it first.
skip_global_compinit=1

# Ensure that a non-login, non-interactive shell has a defined environment.
if [[ ( "$SHLVL" -eq 1 && ! -o LOGIN ) && -s "${ZDOTDIR:-$HOME}/.zprofile" ]]; then
  source "${ZDOTDIR:-$HOME}/.zprofile"
fi
