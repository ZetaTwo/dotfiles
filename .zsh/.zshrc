# Enable Powerlevel10k instant prompt. Should stay close to the top of ~/.zsh/.zshrc.
# Initialization code that may require console input (password prompts, [y/n]
# confirmations, etc.) must go above this block; everything else may go below.
if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
  source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

#
# Executes commands at the start of an interactive session.
#

# Source Prezto.
if [[ -s "$HOME/.zprezto/init.zsh" ]]; then
  source "$HOME/.zprezto/init.zsh"
fi

#
# Options
#

setopt PROMPT_SP

#
# Aliases
#

# Dotfiles are a bare repo in ~/.cfg with $HOME as the work tree.
alias config='/usr/bin/git --git-dir=$HOME/.cfg/ --work-tree=$HOME'

# Prefer modern replacements when they are installed.
(( $+commands[eza] )) && alias ls='eza'
(( $+commands[duf] )) && alias df='duf'
(( $+commands[dust] )) && alias du='dust'
(( $+commands[rg] )) && alias grep='rg'
(( $+commands[procs] )) && alias ps='procs'

#
# Completions
#

autoload -U +X bashcompinit && bashcompinit
(( $+commands[terraform] )) && complete -o nospace -C "$commands[terraform]" terraform

# _bun runs compinit again unless compinit is loaded, which it no longer is
# after Prezto has run it. Mark it loaded so the dump isn't rebuilt.
autoload -Uz compinit
[[ -s "$HOME/.bun/_bun" ]] && source "$HOME/.bun/_bun"

#
# Atuin
#

(( $+commands[atuin] )) && eval "$(atuin init zsh)"

# To customize prompt, run `p10k configure` or edit ~/.zsh/.p10k.zsh.
[[ ! -f ~/.zsh/.p10k.zsh ]] || source ~/.zsh/.p10k.zsh

# nvm (Node version manager)
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"

# opencode
export PATH=/home/zetatwo/.opencode/bin:$PATH
