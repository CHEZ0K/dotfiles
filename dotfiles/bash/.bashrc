#
# ~/.bashrc
#

export PATH="$HOME/.local/bin:$PATH"
export NO_AT_BRIDGE=1
export QT_ACCESSIBILITY=0
export TERMINAL="footclient"

# Route agy through local HTTP/2 keepalive proxy with custom CA bundle
agy() {
    HTTP_PROXY="http://127.0.0.1:17890" \
    HTTPS_PROXY="http://127.0.0.1:17890" \
    http_proxy="http://127.0.0.1:17890" \
    https_proxy="http://127.0.0.1:17890" \
    NO_PROXY="localhost,127.0.0.1,192.168.0.0/16,10.0.0.0/8" \
    no_proxy="localhost,127.0.0.1,192.168.0.0/16,10.0.0.0/8" \
    SSL_CERT_FILE="$HOME/.local/share/agy-proxy/certs/ca-bundle.pem" \
    NODE_EXTRA_CA_CERTS="$HOME/.local/share/agy-proxy/certs/ca.crt" \
    command agy "$@"
}

# If not running interactively, don't do anything
[[ $- != *i* ]] && return

# History configuration (5000 entries, no duplicates, auto-append)
HISTSIZE=5000
HISTFILESIZE=5000
HISTCONTROL=ignoreboth:erasedups
shopt -s histappend

alias ls='ls --color=auto'
alias grep='grep --color=auto'
PS1='[\u@\h \W]\$ '

# Apply pywal colors to terminal
[[ -f "$HOME/.cache/wal/sequences" ]] && cat "$HOME/.cache/wal/sequences"

# Run fastfetch on terminal startup
if [[ $- == *i* ]] && command -v fastfetch &>/dev/null; then
    fastfetch
fi
