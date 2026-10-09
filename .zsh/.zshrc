#
# Executes commands at the start of an interactive session.
#
# Authors:
#   Sorin Ionescu <sorin.ionescu@gmail.com>
#

# Source Prezto.
if [[ -s "$HOME/.zprezto/init.zsh" ]]; then
  source "$HOME/.zprezto/init.zsh"
fi

# Customize to your needs...
setopt PROMPT_SP

alias config='/usr/bin/git --git-dir=$HOME/.cfg/ --work-tree=$HOME'

if command -v eza &> /dev/null; then
  alias ls='eza'
fi
if command -v duf &> /dev/null; then
  alias df='duf'
fi
if command -v dust &> /dev/null; then
  alias du='dust'
fi
if command -v rg &> /dev/null; then
  alias grep='rg'
fi
if command -v procs &> /dev/null; then
  alias ps='procs'
fi

autoload -U +X bashcompinit && bashcompinit
complete -o nospace -C /usr/bin/terraform terraform

# atuin
eval "$(atuin init zsh)"

# bun completions
[ -s "$HOME/.bun/_bun" ] && source "$HOME/.bun/_bun"

# pnpm
export PNPM_HOME="/home/zetatwo/.local/share/pnpm"
case ":$PATH:" in
  *":$PNPM_HOME:"*) ;;
  *) export PATH="$PNPM_HOME:$PATH" ;;
esac
# pnpm end
