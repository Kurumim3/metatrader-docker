#!/usr/bin/env bash
# =============================================================================
# install-mt-docker.sh — MT4/MT5 installer + manager in Docker with noVNC
#                        Instalador + gerenciador MT4/MT5 em Docker com noVNC
# =============================================================================
# EN: Interactive menu for Ubuntu/Debian VPS WITHOUT a GUI (1-2 GB RAM).
#     Uses the OFFICIAL MetaQuotes installers (no broker setup needed).
# PT: Menu interativo para VPS Ubuntu/Debian SEM interface gráfica (1-2 GB de RAM).
#     Usa os instaladores OFICIAIS da MetaQuotes (não precisa configurar corretora).
#
# Usage / Uso:
#   sudo bash install-mt-docker.sh [--lang en|pt] [command]
#     (no command)  menu / abre o menu
#     guided        full guided install / instalação guiada   (pt: guiada)
#     base          base install / instalação base
#     terminals     install/remove MT4/MT5                    (pt: terminais)
#     bots          copy EAs/indicators/sets                  (pt: robos)
#     status        status / diagnóstico
#     backup        backup now / backup agora
#     language      change language / trocar idioma           (pt: idioma)
#
# After the first run the shortcut  sudo mt-menu  is available.
# Depois da primeira execução, o atalho  sudo mt-menu  fica disponível.
#
# Settings (optional) / Configuração (opcional):
#   APP_DIR=/opt/mt-docker   base directory / diretório base
#   SSH_PORT=22              VPS SSH port (only used in messages) / porta SSH (só para as mensagens)
#   ROBOS_DIR, BACKUP_DIR    where bots and backups live / onde ficam robôs e backups
#   These can be set on the command line or in a .env (in $APP_DIR or next to the
#   script). Command line wins over .env. / Podem ser passadas na linha de comando
#   ou num .env (em $APP_DIR ou ao lado do script). A linha de comando vence o .env.
#   The Wine version is chosen during base install and saved in $APP_DIR/.env
#   (WINE_VERSION). / A versão do Wine é escolhida na instalação base e fica
#   salva em $APP_DIR/.env (WINE_VERSION).
#
# Bots/indicators folder ("EAs") is created INSIDE the cloned project folder on first run:
# A pasta "EAs" (Expert Advisors/robôs) é criada DENTRO da pasta do projeto clonado na primeira execução:
#   MT4/Experts  MT4/Indicators  (.ex4 / .mq4)
#   MT5/Experts  MT5/Indicators  (.ex5 / .mq5)
#   sets/                        (.set for MT4 and MT5 / .set de MT4 e MT5)
#
# NOTE — Line endings (CRLF): this file must use Unix (LF) line endings.
# NOTA — Fins de linha (CRLF): este arquivo precisa estar com fim de linha Unix (LF).
#   If it came from Windows / se veio do Windows:  sed -i 's/\r$//' install-mt-docker.sh
# =============================================================================
set -uo pipefail
# (no "set -e" in the menu: an error in one step returns to the menu instead of
#  closing everything. Scripts generated for the container do use set -e.)
# (sem "set -e" no menu: um erro numa etapa volta ao menu em vez de fechar tudo.
#  Os scripts gerados para dentro do container usam set -e normalmente.)

# -----------------------------------------------------------------------------
# Global configuration / Configuração global
# -----------------------------------------------------------------------------
APP_DIR="${APP_DIR:-/opt/mt-docker}"
WARP_DIR="${WARP_DIR:-/opt/warp-data}"
WARP_CONTAINER="cloudflare-warp"
WARP_NETWORK="warp-data_default"
WARP_PORT=1080
SHOW_PASSWORD=0   # 1 = show the VNC password (--show-password)
LANG_UI=""   # en | pt  (chosen on first run, saved in $APP_DIR/.lang)

# T "english" "português"  → prints the string for the current UI language.
T() { if [[ "${LANG_UI:-en}" == "pt" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# Loads a FEW host-side settings from a .env, WITHOUT exporting them and only if
# not already set (command line > .env > defaults). We deliberately do NOT source
# the whole file: exporting TZ/VNC_PASSWORD into our environment would make
# "docker compose" prefer those stale values over the .env after we edit it.
_load_env_file() {
  local f line k v
  # Scan all candidates; command-line / already-set vars win. Do NOT return after the
  # first file — $APP_DIR/.env may exist without SSH_PORT/ROBOS_DIR/BACKUP_DIR, and we
  # still want the .env next to the script.
  for f in "${ENV_FILE_OVERRIDE:-}" "$APP_DIR/.env" \
           "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "$0")")/.env"; do
    [[ -n "$f" && -r "$f" ]] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      k="${BASH_REMATCH[2]}"; v="${BASH_REMATCH[3]}"
      case "$k" in SSH_PORT|ROBOS_DIR|BACKUP_DIR) ;; *) continue ;; esac
      # quoted value: keep what is inside the quotes (a trailing comment is dropped);
      # unquoted: "#" starts a comment only after a space, as in docker compose
      if [[ "$v" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ || "$v" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
        v="${BASH_REMATCH[1]}"
      else
        v="${v%%[[:space:]]#*}"
        v="${v%"${v##*[![:space:]]}"}"
      fi
      # "+x" tests "is set": a variable set to EMPTY on the command line also blocks .env (intentional)
      if [[ -z "${!k+x}" ]]; then printf -v "$k" '%s' "$v"; fi
    done < "$f"
  done
  return 0
}
_load_env_file

COMPOSE_FILE="$APP_DIR/docker-compose.yml"
WARP_FULL_FILE="$APP_DIR/docker-compose.warp-full.yml"   # override: todo o tráfego do MT via WARP
ENV_FILE="$APP_DIR/.env"
MENU_BIN="/usr/local/bin/mt-menu"

SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SELF")" && pwd)"

# "EAs" and "backups" folders live inside the cloned project folder (git root of the script)
# and are remembered in $APP_DIR/.robos_dir so the "mt-menu" shortcut uses the same one.
# To move them: set ROBOS_DIR=/path and/or BACKUP_DIR=/path when running the script.
# Pastas "EAs" e "backups": ficam dentro da pasta do projeto clonado (raiz do git) e são
# lembradas em $APP_DIR/.robos_dir (usadas também pelo atalho "mt-menu").
MIGRACOES_PENDENTES=()   # "old|new" folders that could not be migrated (shown by avisar_migracao)
resolver_robos_dir() {
  local salvo="" base old_robos="" sb="" novo_b
  # BASE = the cloned project folder (git root of the script, or the script's own folder).
  # When run through the "mt-menu" copy (inside $APP_DIR) the base is $APP_DIR.
  # BASE = pasta do projeto clonado (raiz do git do script, ou a pasta do próprio script).
  # Pelo atalho "mt-menu" (cópia dentro de $APP_DIR) a base é $APP_DIR.
  if [[ "$SCRIPT_DIR" == "$APP_DIR" || "$SCRIPT_DIR" == "$APP_DIR"/* ]]; then
    base="$APP_DIR"
  else
    base="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
    [[ -n "$base" ]] || base="$SCRIPT_DIR"
  fi

  if [[ -z "${ROBOS_DIR:-}" ]]; then
    [[ -f "$APP_DIR/.robos_dir" ]] && salvo="$(<"$APP_DIR/.robos_dir")"
    # Old versions saved ".../robos" (often in the wrong place, e.g. /home/robos).
    # Move it to "<base>/EAs" once and use that from now on.
    # Versões antigas salvavam ".../robos" (às vezes no lugar errado, ex.: /home/robos).
    # Move uma vez para "<base>/EAs" e passa a usar essa.
    if [[ -n "$salvo" && "${salvo##*/}" == "robos" ]]; then
      if [[ ! -d "$salvo" ]]; then                  # nothing left to move / nada a mover
        old_robos="$salvo"; salvo="$base/EAs"
      elif [[ ! -e "$base/EAs" ]] && mv "$salvo" "$base/EAs" 2>/dev/null; then
        old_robos="$salvo"; salvo="$base/EAs"
      else                                          # keep using the old folder / segue na antiga
        MIGRACOES_PENDENTES+=("$salvo|$base/EAs")
      fi
    fi
    ROBOS_DIR="${salvo:-$base/EAs}"
  fi
  ROBOS_DIR="$(realpath -m "$ROBOS_DIR" 2>/dev/null || echo "$ROBOS_DIR")"

  if [[ -z "${BACKUP_DIR:-}" ]]; then
    [[ -f "$APP_DIR/.backup_dir" ]] && sb="$(<"$APP_DIR/.backup_dir")"
    # carry the old backups folder along with the migrated bots folder
    if [[ -n "$old_robos" && "$sb" == "$(dirname "$old_robos")/backups" && "$sb" != "$base/backups" ]]; then
      if [[ ! -d "$sb" ]]; then
        sb="$base/backups"
      elif [[ ! -e "$base/backups" ]] && mv "$sb" "$base/backups" 2>/dev/null; then
        sb="$base/backups"
      else
        MIGRACOES_PENDENTES+=("$sb|$base/backups")
      fi
    fi
    novo_b="$(dirname "$ROBOS_DIR")/backups"
    BACKUP_DIR="${sb:-$novo_b}"
  fi
  BACKUP_DIR="$(realpath -m "$BACKUP_DIR" 2>/dev/null || echo "$BACKUP_DIR")"
  if mkdir -p "$APP_DIR" 2>/dev/null; then
    printf '%s\n' "$ROBOS_DIR" > "$APP_DIR/.robos_dir" 2>/dev/null || true
    printf '%s\n' "$BACKUP_DIR" > "$APP_DIR/.backup_dir" 2>/dev/null || true
  fi
}
resolver_robos_dir

# -----------------------------------------------------------------------------
# Language / Idioma
# -----------------------------------------------------------------------------
norm_lang() { # norm_lang VALUE → sets LANG_UI (en|pt); returns 1 if invalid
  local l="${1,,}"
  case "$l" in
    en|en_*|en-*|english|ingles|inglês) LANG_UI="en" ;;
    pt|pt_*|pt-*|ptbr|portugues|português|br) LANG_UI="pt" ;;
    *) return 1 ;;
  esac
}

init_lang() { # loads the saved language, if any
  local l=""
  [[ -r "$APP_DIR/.lang" ]] && l="$(<"$APP_DIR/.lang")"
  [[ -n "$l" ]] && norm_lang "$l" || true
}

salvar_idioma() {
  mkdir -p "$APP_DIR" 2>/dev/null || true
  printf '%s\n' "$LANG_UI" > "$APP_DIR/.lang" 2>/dev/null || true
  # the container reads MT_LANG for its own log messages (applied on next recreate)
  if [[ -f "$ENV_FILE" ]]; then env_set MT_LANG "$LANG_UI"; fi
}

escolher_idioma() {
  local guess=1 opt
  [[ "${LC_ALL:-${LANG:-}}" == pt* ]] && guess=2
  if [[ -t 0 && -t 1 ]]; then
    echo
    echo "  ${C_BOLD}${C_CYAN}Language / Idioma${C_RESET}"
    rule
    echo
    echo "    1) English"
    echo "    2) Português (Brasil)"
    echo
    local rc
    while true; do
      rc=0; opt=""
      read -rp "  [1-2] (Enter=$guess): " opt || rc=$?
      (( rc > 128 )) || break     # Ctrl+C: ask again, do not assume the default
      echo
    done
    case "${opt:-$guess}" in
      2) LANG_UI="pt" ;;
      *) LANG_UI="en" ;;
    esac
  else
    if (( guess == 2 )); then LANG_UI="pt"; else LANG_UI="en"; fi
  fi
  salvar_idioma
  ok "$(T "Language: English" "Idioma: Português (Brasil)")"
}

usage() {
  if [[ "${LANG_UI:-en}" == "pt" ]]; then
    cat <<'EOF'
Uso: sudo bash install-mt-docker.sh [--lang en|pt] [comando]

Comandos:
  (nenhum)    abre o menu
  guiada      instalação guiada completa
  base        instalação base (Docker, swap, imagem)
  terminais   instalar/remover MT4/MT5
  robos       copiar robôs, indicadores e sets
  status      status e diagnóstico
  backup      backup agora
  idioma      trocar o idioma
  --show-password   mostra a senha VNC nas telas de acesso
  warp        gerenciar Cloudflare WARP
  terminal-add mt4|mt5 [id]   adicionar instância de terminal
  terminal-remove <id>        remover instância de terminal
  terminal-list               listar terminais
  terminal-clean <id> [...]   limpar EAs/indicadores/sets

Depois da primeira execução, o atalho  sudo mt-menu  fica disponível.
EOF
  else
    cat <<'EOF'
Usage: sudo bash install-mt-docker.sh [--lang en|pt] [command]

Commands:
  (none)      open the menu
  guided      full guided install
  base        base install (Docker, swap, image)
  terminals   install/remove MT4/MT5
  bots        copy EAs, indicators and sets
  status      status and diagnostics
  backup      backup now
  language    change the language
  --show-password   show the VNC password on the access screens
  warp        manage Cloudflare WARP
  terminal-add mt4|mt5 [id]   add a terminal instance
  terminal-remove <id>        remove a terminal instance
  terminal-list               list terminals
  terminal-clean <id> [...]   clean EAs/indicators/sets

After the first run, the shortcut  sudo mt-menu  becomes available.
EOF
  fi
}

# -----------------------------------------------------------------------------
# Visuals (plain terminal; falls back to ASCII if the locale isn't UTF-8)
# -----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[1;33m'
  C_BLUE=$'\033[0;34m'; C_CYAN=$'\033[0;36m'; C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'; C_RESET=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""; C_BOLD=""; C_DIM=""; C_RESET=""
fi

if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" =~ [Uu][Tt][Ff]-?8 ]]; then
  S_OK="✓"; S_ERR="✗"; S_WARN="⚠"; S_INFO="ℹ"; S_DOT="●"; S_ARR="›"; S_LINE="─"
  SPIN=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
else
  S_OK="+"; S_ERR="x"; S_WARN="!"; S_INFO="i"; S_DOT="*"; S_ARR=">"; S_LINE="-"
  SPIN=('|' '/' '-' '\')
fi

COLS="$(tput cols 2>/dev/null || echo 70)"
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS=70
(( COLS > 78 )) && COLS=78
(( COLS < 50 )) && COLS=50

rule() {
  local n="${1:-$COLS}" i out=""
  for ((i = 0; i < n; i++)); do out+="$S_LINE"; done
  printf '%s%s%s\n' "$C_DIM" "$out" "$C_RESET"
}

die()  { echo "${C_RED}${S_ERR}${C_RESET}  $*" >&2; exit 1; }
info() { echo "${C_BLUE}${S_INFO}${C_RESET}  $*"; }
ok()   { echo "${C_GREEN}${S_OK}${C_RESET}  $*"; }
warn() { echo "${C_YELLOW}${S_WARN}${C_RESET}  $*"; }
err()  { echo "${C_RED}${S_ERR}${C_RESET}  $*" >&2; }

title() {
  clear 2>/dev/null || true
  echo
  echo "  ${C_BOLD}${C_CYAN}$1${C_RESET}"
  rule
  echo
}

badge() { # badge ok|warn|err|off "text"
  local c
  case "$1" in
    ok)   c="$C_GREEN" ;;
    warn) c="$C_YELLOW" ;;
    err)  c="$C_RED" ;;
    *)    c="$C_DIM" ;;
  esac
  printf '%s%s%s %s' "$c" "$S_DOT" "$C_RESET" "$2"
}

require_root() {
  [[ $EUID -eq 0 ]] || die "$(T "run as root: sudo bash $SELF" "execute como root: sudo bash $SELF")"
}

# Migration warnings are collected at startup (before the language is known)
avisar_migracao() {
  local m
  for m in ${MIGRACOES_PENDENTES[@]+"${MIGRACOES_PENDENTES[@]}"}; do
    warn "$(T "Could not move ${m%|*} to ${m#*|} (destination exists or no permission). Still using ${m%|*}." "Não foi possível mover ${m%|*} para ${m#*|} (o destino já existe ou falta permissão). Continuo usando ${m%|*}.")"
  done
}

pause() {
  local __rc
  while true; do
    echo
    __rc=0
    read -rp "  ${C_DIM}$(T "ENTER to go back..." "ENTER para voltar...")${C_RESET} " _ || __rc=$?
    # Ctrl+C / signal → just re-prompt (do not leave the menu or crash)
    (( __rc > 128 )) && { echo; continue; }
    break
  done
}

confirm() {
  local ans __rc=0
  read -rp "  $1 $(T "[y/N]" "[s/N]") " ans || __rc=$?
  (( __rc > 128 )) && return 1
  ans="${ans,,}"
  [[ "$ans" == "s" || "$ans" == "sim" || "$ans" == "y" || "$ans" == "yes" ]]
}

# Reads one line into VAR. Returns 0 = ok, 1 = EOF (terminal closed / Ctrl+D),
# 2 = interrupted (Ctrl+C). Menus use this so they never spin in an endless loop.
ask() { # ask VAR "prompt"
  local __rc=0
  read -rp "$2" "$1" || __rc=$?
  (( __rc == 0 )) && return 0
  echo
  (( __rc > 128 )) && return 2
  return 1
}

# Wait for ENTER while the user copies text. Ctrl+C only re-prompts (never exits).
# Aguarda ENTER enquanto o usuário copia. Ctrl+C só reexibe o prompt (nunca sai).
aguardar_copia() {
  local __rc msg
  msg="${1:-$(T "Copy the lines above (select with the mouse). Ctrl+C here does nothing — press ENTER when done." "Copie as linhas acima (selecione com o mouse). Ctrl+C aqui não faz nada — ENTER quando terminar.")}"
  while true; do
    echo
    echo "  ${C_DIM}${msg}${C_RESET}"
    __rc=0
    read -rp "  ${C_BOLD}$(T "ENTER to continue..." "ENTER para continuar...")${C_RESET} " _ || __rc=$?
    (( __rc > 128 )) && { echo; continue; }
    break
  done
}

# Ctrl+C doesn't close the menu: it only interrupts the current task
trap 'echo' INT
# Only restore cursor if the terminal actually supports it (avoids "unknown terminal type")
trap '[[ -t 1 ]] && tput cnorm 2>/dev/null || true' EXIT
_tput() { tput "$@" 2>/dev/null || true; }

# Runs a command in the background showing a spinner, elapsed time and the last log line.
# usage: run_spin "message" /path/log command args...
run_spin() {
  local msg="$1" logf="$2"; shift 2
  mkdir -p "$(dirname "$logf")" 2>/dev/null || true
  : > "$logf"
  "$@" >"$logf" 2>&1 &
  local pid=$! start=$SECONDS i=0 el last w
  trap 'kill "$pid" 2>/dev/null; _tput cnorm' INT
  if [[ -t 1 ]]; then
    _tput civis
    w=$(( COLS - ${#msg} - 16 )); (( w < 10 )) && w=10
    while kill -0 "$pid" 2>/dev/null; do
      el=$((SECONDS - start))
      last="$(tail -n1 "$logf" 2>/dev/null | tr -d '\r' | tr -cd '[:print:]' | cut -c1-"$w")"
      printf '\r\033[K  %s%s%s %s %s[%02d:%02d]%s %s%s%s' \
        "$C_CYAN" "${SPIN[i % ${#SPIN[@]}]}" "$C_RESET" "$msg" \
        "$C_DIM" $((el / 60)) $((el % 60)) "$C_RESET" "$C_DIM" "$last" "$C_RESET"
      i=$((i + 1))
      sleep 0.2
    done
    printf '\r\033[K'
    _tput cnorm
  else
    info "$msg ..."
  fi
  local rc=0
  wait "$pid" || rc=$?
  trap 'echo' INT
  el=$((SECONDS - start))
  if (( rc == 0 )); then
    ok "$msg ${C_DIM}($((el / 60))m$((el % 60))s)${C_RESET}"
  else
    err "$msg $(T "failed (exit code $rc). Last log lines:" "falhou (código $rc). Últimas linhas do log:")"
    tail -n 15 "$logf" 2>/dev/null | sed 's/^/      /' >&2
    echo "      ${C_DIM}$(T "full log" "log completo"): $logf${C_RESET}" >&2
  fi
  return "$rc"
}

# -----------------------------------------------------------------------------
# Utilities / Utilidades
# -----------------------------------------------------------------------------
detect_ssh_port() {
  local p
  if [[ -n "${SSH_PORT:-}" ]]; then printf '%s' "$SSH_PORT"; return; fi
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    p="$(echo "$SSH_CONNECTION" | awk '{print $4}')"
    [[ "$p" =~ ^[0-9]+$ ]] && { printf '%s' "$p"; return; }
  fi
  if command -v sshd >/dev/null 2>&1; then
    p="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')"
    [[ "$p" =~ ^[0-9]+$ ]] && { printf '%s' "$p"; return; }
  fi
  printf '22'
  return 1   # guessed
}
SSH_PORT_INCERTA=0
SSH_PORT="$(detect_ssh_port)" || SSH_PORT_INCERTA=1

# Shown next to the commands that use the port (a warning at startup would be cleared away)
avisar_porta_ssh() {
  (( SSH_PORT_INCERTA )) || return 0
  warn "$(T "Could not detect the SSH port; assuming 22. If yours differs, fix the command (or set SSH_PORT)." "Não consegui detectar a porta SSH; usando 22. Se a sua for outra, ajuste o comando (ou defina SSH_PORT).")"
}

server_ip() {
  local ip=""
  ip="$(curl -4fsS --max-time 4 https://ifconfig.me 2>/dev/null || true)"
  [[ "$ip" =~ ^[0-9.]+$ ]] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  printf '%s' "${ip:-$(T "VPS_IP" "IP_DA_VPS")}"
}

env_get() { # env_get KEY  (strips optional CRLF / quotes)
  [[ -f "$ENV_FILE" ]] || return 0
  local val
  val="$(grep -E "^$1=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
  printf '%s' "$val"
}

env_set() { # env_set KEY VALUE  (safe for any character; normalizes line endings)
  local k="$1" v="$2" tmp
  # umask 077: if .env does not exist yet, it is created already restricted (600)
  (
    umask 077
    tmp="$(mktemp)"
    grep -v "^${k}=" "$ENV_FILE" 2>/dev/null | tr -d '\r' > "$tmp" || true
    printf '%s=%s\n' "$k" "$v" >> "$tmp"
    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"
  )
  chmod 600 "$ENV_FILE" 2>/dev/null || true
}

container_name() {
  local n; n="$(env_get CONTAINER_NAME)"
  printf '%s' "${n:-mt}"
}

# "env -u TZ": a TZ exported in the host shell would override the .env value
# Modo "tráfego total via WARP": ativo só se a flag está no .env E o arquivo override existe
warp_full_ativo() { [[ -f "$WARP_FULL_FILE" && "$(env_get MT_VIA_WARP)" == "true" ]]; }
dc() {
  local -a f=(-f "$COMPOSE_FILE")
  if warp_full_ativo; then f+=(-f "$WARP_FULL_FILE"); fi
  env -u TZ -u MT_VIA_WARP -u WARP_ENABLED docker compose "${f[@]}" "$@"
}
# Igual ao dc, mas com limite de tempo ("timeout" não consegue chamar funções do shell)
dc_t() { # dc_t SEGUNDOS args...
  local t="$1"; shift
  local -a f=(-f "$COMPOSE_FILE")
  if warp_full_ativo; then f+=(-f "$WARP_FULL_FILE"); fi
  timeout "$t" env -u TZ -u MT_VIA_WARP -u WARP_ENABLED docker compose "${f[@]}" "$@"
}

container_running() {
  local cn; cn="$(container_name)"
  [[ "$(docker inspect -f '{{.State.Running}}' "$cn" 2>/dev/null)" == "true" ]]
}

warpgw_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' mt-warp-gw 2>/dev/null)" == "true" ]]
}

compose_min_ok() { # Docker Compose >= 2.24.4 (necessário para "!reset")
  local cv; cv="$(docker compose version --short 2>/dev/null | tr -d 'v' | cut -d- -f1)"
  [[ -n "$cv" ]] || return 1
  local IFS=. ; local -a a=($cv) b=(2 24 4); local i
  for i in 0 1 2; do
    (( ${a[i]:-0} > ${b[i]} )) && return 0
    (( ${a[i]:-0} < ${b[i]} )) && return 1
  done
  return 0
}

need_base() {
  if [[ ! -f "$COMPOSE_FILE" ]]; then
    err "$(T "Base not installed yet. Use option 1 (or A) first." "Base ainda não instalada. Use a opção 1 (ou A) primeiro.")"
    return 1
  fi
}

# Waits for the container's supervisord to answer (the socket existing is enough)
wait_supervisor() {
  local i
  for i in $(seq 1 30); do
    dc exec -T mt test -S /tmp/supervisor.sock >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

wait_healthy() {
  local cn st="unknown" i
  cn="$(container_name)"
  for i in $(seq 1 36); do
    st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cn" 2>/dev/null || echo missing)"
    [[ "$st" == "healthy" ]] && return 0
    if [[ "$st" == "missing" ]]; then printf '\r\033[K'; return 1; fi
    printf '\r\033[K  %s %s %s (%ds)' "${SPIN[i % ${#SPIN[@]}]}" "$(T "waiting for healthcheck..." "aguardando healthcheck...")" "$st" $((i * 5))
    sleep 5
  done
  printf '\r\033[K'
  return 1
}


# -----------------------------------------------------------------------------
# Cloudflare WARP (Opcional) / Optional Cloudflare WARP
# Confinado ao Docker. Nunca altera rotas do host (SSH seguro).
# -----------------------------------------------------------------------------
warp_dc()      { env -u TZ docker compose -f "$WARP_DIR/docker-compose.yml" "$@"; }
warp_running() { docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$WARP_CONTAINER"; }

warp_ip() { # prints the WARP container IP on $WARP_NETWORK; returns 1 (and prints nothing) if unknown
  local ip
  ip="$(docker inspect -f "{{with index .NetworkSettings.Networks \"$WARP_NETWORK\"}}{{.IPAddress}}{{end}}" \
        "$WARP_CONTAINER" 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    # second source: the network's own list of attached containers (IPv4Address is "a.b.c.d/nn")
    ip="$(docker network inspect -f "{{range .Containers}}{{if eq .Name \"$WARP_CONTAINER\"}}{{.IPv4Address}}{{end}}{{end}}" \
          "$WARP_NETWORK" 2>/dev/null || true)"
    ip="${ip%%/*}"
  fi
  [[ -n "$ip" ]] || return 1
  printf '%s' "$ip"
}

erro_sem_ip_warp() {
  err "$(T "Could not find the IP of the WARP container on network $WARP_NETWORK. Is WARP running? (menu 4 → 9)" "Não encontrei o IP do container WARP na rede $WARP_NETWORK. O WARP está rodando? (menu 4 → 9)")"
}

url_instalador() {
  case "$1" in
    mt4) printf '%s' "https://download.mql5.com/cdn/web/metaquotes.software.corp/mt4/mt4oldsetup.exe" ;;
    *)   printf '%s' "https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe" ;;
  esac
}

warp_conectar_mt() {
  warp_full_ativo && return 0   # no modo total o mt já usa a rede do gateway
  local cn; cn="$(container_name)"
  docker inspect "$cn" >/dev/null 2>&1 || return 0
  docker network connect "$WARP_NETWORK" "$cn" 2>&1 | grep -vi 'already exists' >&2 || true
}

warp_testar() {
  local i
  for i in $(seq 1 12); do
    if curl -fsS --max-time 8 -x "socks5h://127.0.0.1:$WARP_PORT" \
         https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'; then
      return 0
    fi
    sleep 5
  done
  return 1
}

iniciar_warp() {
  command -v docker >/dev/null 2>&1 || { err "$(T "Docker missing" "Docker ausente")"; return 1; }
  mkdir -p "$APP_DIR" "$WARP_DIR"
  if ! warp_running; then
    cat > "$WARP_DIR/docker-compose.yml" <<'EOF'
name: warp-data
services:
  cloudflare-warp:
    image: zhengxiongzhao/warp-svc:latest-micro
    container_name: cloudflare-warp
    restart: unless-stopped
    ports:
      - "127.0.0.1:1080:1080"   # Restrito ao host, não expõe SOCKS para a internet
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    devices:
      - /dev/net/tun:/dev/net/tun
EOF
    run_spin "$(T "Starting Cloudflare WARP" "Iniciando Cloudflare WARP")" \
      "$APP_DIR/data/logs/host-warp.log" warp_dc up -d || return 1
    sleep 5
  fi
  warp_conectar_mt
  if warp_testar; then
    local ip; ip="$(warp_ip)" || ip="?"
    ok "$(T "WARP tunnel is up (container IP: $ip)" "Túnel WARP ativo (IP do container: $ip)")"
  else
    warn "$(T "WARP container started, but the tunnel did not confirm (warp=on)." "Container WARP iniciou, mas o túnel não confirmou (warp=on).")"
  fi
  env_set WARP_ENABLED true
}

parar_warp() {
  docker stop "$WARP_CONTAINER" >/dev/null 2>&1 || true
  env_set WARP_ENABLED false
  ok "$(T "WARP stopped (RAM freed)" "WARP parado (RAM liberada)")"
}

download_via_warp() {
  local url="$1" dest="$2" size
  warp_running || iniciar_warp || return 1
  mkdir -p "$(dirname "$dest")"
  info "$(T "Downloading via WARP: $url" "Baixando via WARP: $url")"
  if ! curl -fL --retry 3 --connect-timeout 20 --max-time 600 \
         -x "socks5h://127.0.0.1:$WARP_PORT" -o "$dest.part" "$url"; then
    rm -f "$dest.part"; err "$(T "download via WARP failed" "falha no download via WARP")"; return 1
  fi
  size="$(stat -c %s "$dest.part" 2>/dev/null || echo 0)"
  if (( size < 200000 )) || [[ "$(head -c2 "$dest.part")" != "MZ" ]]; then
    rm -f "$dest.part"; err "$(T "invalid file (${size} bytes, not a Windows executable)" "arquivo inválido (${size} bytes, não é executável Windows)")"; return 1
  fi
  mv -f "$dest.part" "$dest"
  chown 1000:1000 "$dest" 2>/dev/null || true
  chmod 644 "$dest"
  ok "$(T "Download finished" "Download concluído"): $dest"
}

# Configura o proxy no registro do Wine (Best-effort)
_wine_proxy_set() {
  local en="$1" id="$2" pfx="/home/mt/prefix/$2"
  local key='HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  [[ -f "$APP_DIR/data/prefix-$id/.mt_prefix_ready" ]] || return 0
  local ip=""
  if [[ "$en" == "1" ]]; then ip="$(warp_ip)" || { erro_sem_ip_warp; return 1; }; fi
  dc exec -T -e WINEPREFIX="$pfx" mt timeout 60 wine reg add "$key" /v ProxyEnable /t REG_DWORD /d "$en" /f >/dev/null 2>&1 || return 1
  if [[ "$en" == "1" ]]; then
    dc exec -T -e WINEPREFIX="$pfx" mt timeout 60 wine reg add "$key" /v ProxyServer /t REG_SZ /d "socks5://$ip:$WARP_PORT" /f >/dev/null 2>&1 || return 1
  fi
  dc exec -T -e WINEPREFIX="$pfx" mt wineserver -k >/dev/null 2>&1 || true
}

configurar_wine_proxy() {
  local en="${1:-1}" id
  if [[ "$en" == "1" ]] && warp_full_ativo; then
    warn "$(T "Full WARP mode is active: the SOCKS proxy in Wine is not needed (and would not be reachable)." "O modo WARP total está ativo: o proxy SOCKS no Wine não é necessário (e não seria alcançável).")"
    return 0
  fi
  container_running || { warn "$(T "Container is not running" "Container não está rodando")"; return 1; }
  if [[ "$en" == "1" ]]; then warp_ip >/dev/null || { erro_sem_ip_warp; return 1; }; fi
  info "$(T "Configuring the proxy in the Wine registry..." "Configurando o proxy no registro do Wine...")"
  for id in mt4 mt5; do
    [[ -f "$APP_DIR/data/prefix-$id/.mt_prefix_ready" ]] || continue
    dc exec -T mt mt-sv stop "$id" >/dev/null 2>&1 || true
    _wine_proxy_set "$en" "$id" || warn "$(T "${id^^}: could not update the registry" "${id^^}: não consegui atualizar o registro")"
    [[ -s "$APP_DIR/data/prefix-$id/.mt_exe_path" ]] && dc exec -T mt mt-sv start "$id" >/dev/null 2>&1 || true
  done
  ok "$(T "Wine proxy updated." "Proxy do Wine atualizado.")"
  info "$(T "Note: Wine's WinINet barely supports SOCKS. The reliable use is downloading installers." "Obs.: o WinINet do Wine mal suporta SOCKS. O uso confiável é baixar instaladores.")"
}

mostrar_instrucoes_proxy_gui() {
  local addr
  addr="$(warp_ip)" || { erro_sem_ip_warp; return 0; }
  addr="$addr:$WARP_PORT"
  echo
  echo "  ${C_BOLD}${C_YELLOW}${S_WARN} $(T "ACTION NEEDED ON THE NOVNC SCREEN" "AÇÃO NECESSÁRIA NA TELA DO NOVNC") ${S_WARN}${C_RESET}"
  rule
  echo "  $(T "If the \"Proxy Server\" window shows up in the MT installer:" "Se a janela \"Proxy Server\" aparecer no instalador do MT:")"
  echo
  echo "    1. $(T "In the Server field type exactly:" "No campo Server digite exatamente:")  ${C_CYAN}$addr${C_RESET}"
  echo "    2. $(T "In the menu on the right (set to HTTP), switch to:" "No menu à direita (que está em HTTP), mude para:") ${C_CYAN}SOCKS5${C_RESET}"
  echo "    3. $(T "Leave Login and Password empty." "Deixe Login e Password vazios.")"
  echo "    4. $(T "Click OK." "Clique em OK.")"
  echo
  echo "  ${C_DIM}$(T "(If the window does not show up, Wine applied the proxy by itself. Ignore this.)" "(Se a janela não aparecer, o Wine aplicou o proxy sozinho. Ignore isso.)")${C_RESET}"
  rule
  echo
}

# -----------------------------------------------------------------------------
# Modo WARP TOTAL (opcional): TODO o tráfego do container mt sai pela Cloudflare WARP.
# O mt passa a usar a rede de um container "gateway" WARP (network_mode: service:),
# que roda o WARP em modo túnel. Separado do WARP SOCKS acima. O host/SSH não muda.
# -----------------------------------------------------------------------------
warp_full_gerar_arquivo() {
  mkdir -p "$APP_DIR/data/warp-gw"
  cat > "$WARP_FULL_FILE" <<'WARPFULL'
# Gerado pelo mt-menu — não edite; use o menu (Manutenção → WARP).
services:
  warpgw:
    image: ${WARP_GW_IMAGE:-caomingjun/warp:latest}
    container_name: mt-warp-gw
    restart: unless-stopped
    mem_limit: 256m
    device_cgroup_rules:
      - 'c 10:200 rwm'
    devices:
      - /dev/net/tun:/dev/net/tun
    cap_add:
      - NET_ADMIN
      - MKNOD
      - AUDIT_WRITE
    sysctls:
      - net.ipv6.conf.all.disable_ipv6=0
      - net.ipv4.conf.all.src_valid_mark=1
    environment:
      - WARP_SLEEP=2
      - WARP_ENABLE_NAT=1
      - BETA_FIX_HOST_CONNECTIVITY=1
    ports:
      - "${BIND_ADDR:-127.0.0.1}:${NOVNC_PORT:-6080}:6080"
    volumes:
      - ./data/warp-gw:/var/lib/cloudflare-warp
    healthcheck:
      test: ["CMD-SHELL", "(curl -fsS --max-time 5 https://www.cloudflare.com/cdn-cgi/trace || wget -qO- -T 5 https://www.cloudflare.com/cdn-cgi/trace) 2>/dev/null | grep -Eq '^warp=(on|plus)'"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s
  mt:
    network_mode: "service:warpgw"
    depends_on:
      warpgw:
        condition: service_healthy
    hostname: !reset null
    ports: !reset []
WARPFULL
}

# Confere se a saída do container mt é a Cloudflare WARP (warp=on / warp=plus)
warp_full_testar() {
  local i out
  for i in $(seq 1 12); do
    if dc exec -T mt bash -c 'command -v curl >/dev/null' 2>/dev/null; then
      out="$(dc exec -T mt curl -fsS --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    else
      out="$(dc exec -T mt wget -qO- -T 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
    fi
    if grep -qE '^warp=(on|plus)$' <<< "$out"; then
      grep -E '^(ip|loc|warp)=' <<< "$out" | sed 's/^/    /'
      return 0
    fi
    sleep 5
  done
  return 1
}

ativar_warp_total() {
  need_base || return 1
  require_root
  if warp_full_ativo; then info "$(T "Full WARP mode is already active." "O modo WARP total já está ativo.")"; return 0; fi

  # "!reset" no compose exige Docker Compose >= 2.24.4
  if ! compose_min_ok; then
    local cv; cv="$(docker compose version --short 2>/dev/null || echo none)"
    err "$(T "Docker Compose >= 2.24.4 is required (found: $cv). Update Docker first." "É preciso Docker Compose >= 2.24.4 (encontrado: $cv). Atualize o Docker antes.")"
    return 1
  fi
  if [[ ! -e /dev/net/tun ]]; then
    modprobe tun 2>&1 | sed 's/^/    /' || true
  fi
  [[ -e /dev/net/tun ]] || { err "$(T "/dev/net/tun not found on the host (VPS without TUN support?)." "/dev/net/tun não existe no host (VPS sem suporte a TUN?).")"; return 1; }

  echo
  warn "$(T "ALL traffic of the MT container (broker connection, downloads, updates) will go through Cloudflare WARP." "TODO o tráfego do container MT (corretora, downloads, atualizações) vai passar pela Cloudflare WARP.")"
  warn "$(T "This adds latency (matters for scalping/EAs), the exit IP is a shared Cloudflare IP (some brokers dislike that)," "Isso adiciona latência (importa para scalping/EAs), o IP de saída é um IP compartilhado da Cloudflare (algumas corretoras não gostam)")"
  warn "$(T "uses ~100–250 MB RAM, and MT4/MT5 + noVNC restart. Check your broker's terms before running live accounts." "usa ~100–250 MB de RAM e o MT4/MT5 + noVNC reiniciam. Confira as regras da sua corretora antes de usar contas reais.")"
  confirm "$(T "Enable full WARP mode?" "Ativar o modo WARP total?")" || { info "$(T "cancelled" "cancelado")"; return 0; }

  # SOCKS WARP (cloudflare-warp) + full mode = duplicate RAM (~100–250 MB each)
  if warp_running; then
    warn "$(T "The SOCKS WARP container (cloudflare-warp) is still running and would use extra RAM alongside full mode." "O container WARP SOCKS (cloudflare-warp) ainda está rodando e consumiria RAM extra junto com o modo total.")"
    if confirm "$(T "Stop the SOCKS WARP container now?" "Parar o container WARP SOCKS agora?")"; then
      parar_warp
    else
      warn "$(T "Leaving SOCKS WARP running (duplicate RAM usage)." "Mantendo o WARP SOCKS rodando (consumo duplicado de RAM).")"
    fi
  fi

  # o proxy SOCKS no registro do Wine não é alcançável pela nova rede: remove antes de trocar
  if container_running; then configurar_wine_proxy 0 >/dev/null 2>&1 || true; fi

  warp_full_gerar_arquivo
  env_set MT_VIA_WARP true
  if ! run_spin "$(T "Recreating containers (downloads the WARP gateway image)" "Recriando containers (baixa a imagem do gateway WARP)")" \
         "$APP_DIR/data/logs/host-warp-full.log" dc_t 600 up -d --force-recreate; then
    err "$(T "Failed. Reverting to normal mode..." "Falhou. Revertendo ao modo normal...")"
    env_set MT_VIA_WARP false
    if ! dc up -d --force-recreate --remove-orphans >/dev/null 2>&1; then
      err "$(T "Rollback failed. Run manually: cd $APP_DIR && docker compose up -d --force-recreate" "Rollback falhou. Rode manualmente: cd $APP_DIR && docker compose up -d --force-recreate")"
    fi
    [[ "$(env_get WARP_ENABLED)" == "true" ]] && warp_conectar_mt
    return 1
  fi

  info "$(T "Waiting for the container and the WARP tunnel..." "Aguardando o container e o túnel WARP...")"
  wait_supervisor || warn "$(T "supervisord did not respond yet; check the logs" "supervisord ainda não respondeu; veja os logs")"
  if warp_full_testar; then
    ok "$(T "MT container is exiting through Cloudflare WARP" "O container MT está saindo pela Cloudflare WARP")"
  else
    warn "$(T "Could not confirm warp=on from inside the MT container." "Não consegui confirmar warp=on de dentro do container MT.")"
    warn "$(T "Check: docker logs mt-warp-gw   — or revert with the 'Disable full WARP mode' option." "Veja: docker logs mt-warp-gw   — ou reverta na opção 'Desativar modo WARP total'.")"
  fi
  info "$(T "noVNC keeps the same address (SSH tunnel to 127.0.0.1:6080)." "O noVNC continua no mesmo endereço (túnel SSH para 127.0.0.1:6080).")"
}

desativar_warp_total() {
  need_base || return 1
  require_root
  if ! warp_full_ativo; then info "$(T "Full WARP mode is not active." "O modo WARP total não está ativo.")"; return 0; fi
  confirm "$(T "Disable full WARP mode? (MT4/MT5 restart and use the VPS IP again)" "Desativar o modo WARP total? (MT4/MT5 reiniciam e voltam a usar o IP da VPS)")" || { info "$(T "cancelled" "cancelado")"; return 0; }
  env_set MT_VIA_WARP false
  # warpgw deixa de fazer parte do compose ativo: --remove-orphans o remove
  if run_spin "$(T "Recreating containers in normal mode" "Recriando containers no modo normal")" \
       "$APP_DIR/data/logs/host-warp-full.log" dc up -d --force-recreate --remove-orphans; then
    [[ "$(env_get WARP_ENABLED)" == "true" ]] && warp_conectar_mt
    ok "$(T "Normal mode restored." "Modo normal restaurado.")"
  else
    err "$(T "Failed to recreate; see $APP_DIR/data/logs/host-warp-full.log" "Falha ao recriar; veja $APP_DIR/data/logs/host-warp-full.log")"
    return 1
  fi
}

# State of one terminal for the dashboard (pure: everything comes in as arguments)
term_state() { # term_state <id> <installed 0|1> <container_up 0|1> <status line>
  local id="$1" installed="$2" up="$3" line="$4"
  if (( ! installed )); then
    badge off "${id^^} $(T "not installed" "não instalado")"; return
  fi
  if (( up )); then
    case "$line" in
      *RUNNING*)  badge ok  "${id^^} $(T "running" "rodando")" ;;
      *STARTING*) badge warn "${id^^} $(T "starting" "iniciando")" ;;
      *)          badge err "${id^^} $(T "stopped" "parado")" ;;
    esac
  else
    badge off "${id^^} $(T "installed (container stopped)" "instalado (container parado)")"
  fi
}

painel() {
  local d c mem
  if command -v docker >/dev/null 2>&1; then d="$(badge ok "Docker")"; else d="$(badge off "$(T "Docker missing" "Docker ausente")")"; fi
  if [[ ! -f "$COMPOSE_FILE" ]]; then
    c="$(badge off "$(T "base not installed" "base não instalada")")"
  elif container_running; then
    local st; st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$(container_name)" 2>/dev/null || echo ?)"
    case "$st" in
      healthy)  c="$(badge ok "$(T "container healthy" "container saudável")")" ;;
      starting) c="$(badge warn "$(T "container starting" "container iniciando")")" ;;
      *)        c="$(badge warn "container: $st")" ;;
    esac
  else
    c="$(badge err "$(T "container stopped" "container parado")")"
  fi
  mem="$(awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2}END{printf "%d/%d MB", a/1024, t/1024}' /proc/meminfo) $(T "free" "livres")"
  echo "  $d    $c    ${C_DIM}RAM $mem${C_RESET}"
  if [[ -f "$COMPOSE_FILE" ]]; then
    local line="" p id up=0 installed status="" row name rest
    if container_running; then
      up=1
      status="$(dc exec -T mt mt-sv status 2>/dev/null || true)"
    fi
    while IFS= read -r -d '' p; do
      id="${p##*/prefix-}"
      installed=0; [[ -s "$p/.mt_exe_path" ]] && installed=1
      row=""
      while read -r name rest; do
        [[ "$name" == "$id" ]] && { row="$rest"; break; }
      done <<< "$status"
      line+="  $(term_state "$id" "$installed" "$up" "$row")"
    done < <(find "$APP_DIR/data" -maxdepth 1 -type d -name 'prefix-*' -print0 2>/dev/null | sort -z)
    [[ -n "$line" ]] && echo "$line"
  fi
}

# -----------------------------------------------------------------------------
# Access info / Informações de acesso
# -----------------------------------------------------------------------------
mostrar_acesso() {
  local pw cn tz ip
  pw="$(env_get VNC_PASSWORD)"; pw="${pw:0:8}"; cn="$(container_name)"; tz="$(env_get TZ)"
  ip="$(server_ip)"
  echo "  ${C_BOLD}$(T "MetaTrader access (noVNC)" "Acesso ao MetaTrader (noVNC)")${C_RESET}"
  rule
  echo "  Container:   $cn"
  echo "  $(T "Timezone (TZ):" "Fuso (TZ):  ") ${tz:-?}"
  if (( SHOW_PASSWORD )); then
    echo "  $(T "VNC password:" "Senha VNC:   ") ${C_YELLOW}${pw:-$(T "(see .env)" "(veja .env)")}${C_RESET}"
  else
    echo "  $(T "VNC password:" "Senha VNC:   ") ******** ${C_DIM}($(T "hidden; reveal: menu 6 or --show-password" "oculta; para ver: menu 6 ou --show-password"))${C_RESET}"
  fi
  echo "  ${C_DIM}$(T "The password is stored in $ENV_FILE" "A senha fica em $ENV_FILE")${C_RESET}"
  echo
  echo "  $(T "noVNC is closed to the internet (127.0.0.1 only). To access it," "O noVNC fica fechado para a internet (só 127.0.0.1). Para acessar,")"
  echo "  $(T "open an SSH tunnel" "abra um túnel SSH") ${C_BOLD}$(T "on your computer" "no seu computador")${C_RESET} (Windows/Mac/Linux):"
  echo
  avisar_porta_ssh
  echo "    ${C_CYAN}ssh -N -p $SSH_PORT -L 6080:127.0.0.1:6080 root@$ip${C_RESET}"
  echo
  echo "  $(T "and open in your browser:" "e abra no navegador:")"
  echo
  echo "    ${C_CYAN}http://localhost:6080/vnc.html?autoconnect=1&resize=scale${C_RESET}"
  echo
  echo "  ${C_DIM}$(T "Tip: keep the tunnel terminal open while you use noVNC." "Dica: o terminal do túnel precisa ficar aberto enquanto você usa o noVNC.")${C_RESET}"
}

# Asks before revealing. The caller declares "local SHOW_PASSWORD" so it does not stick.
perguntar_senha() {
  (( SHOW_PASSWORD )) && return 0
  confirm "$(T "Show the VNC password on screen?" "Mostrar a senha VNC na tela?")" && SHOW_PASSWORD=1
  return 0
}

# Clear the screen and show ONLY the access block, then wait for ENTER (Ctrl+C safe).
# Limpa a tela e mostra SÓ o bloco de acesso, depois aguarda ENTER (seguro com Ctrl+C).
mostrar_acesso_limpo() {
  local SHOW_PASSWORD="$SHOW_PASSWORD"
  perguntar_senha
  clear 2>/dev/null || true
  echo
  mostrar_acesso
  echo
  rule
  aguardar_copia
}

# -----------------------------------------------------------------------------
# Timezone / Fuso horário
# -----------------------------------------------------------------------------
escolher_tz() {
  local atual opt chosen="America/Sao_Paulo" bad=0
  atual="$(env_get TZ)"; atual="${atual:-America/Sao_Paulo}"
  echo "  ${C_BOLD}$(T "Container timezone" "Fuso horário do container")${C_RESET} ${C_DIM}($(T "current" "atual"): $atual)${C_RESET}"
  echo "    1) America/Sao_Paulo  ($(T "Brazil default" "padrão BR"))"
  echo "    2) UTC"
  echo "    3) $(T "Use this machine's timezone" "Usar o da máquina")"
  echo "    4) $(T "Other (type it, e.g. Europe/London)" "Outro (digitar, ex: Europe/London)")"
  echo "    5) $(T "Keep the current one" "Manter o atual")"
  read -rp "  $(T "Option" "Opção") [1-5] (Enter=5): " opt || true
  case "${opt:-5}" in
    1) chosen="America/Sao_Paulo" ;;
    2) chosen="UTC" ;;
    3)
      chosen=""
      if [[ -f /etc/timezone ]]; then chosen="$(tr -d '[:space:]' < /etc/timezone)"
      elif command -v timedatectl >/dev/null 2>&1; then chosen="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
      fi
      if [[ -z "$chosen" ]]; then
        chosen="America/Sao_Paulo"
        warn "$(T "could not detect this machine's timezone; using America/Sao_Paulo" "não foi possível detectar o fuso da máquina; usando America/Sao_Paulo")"
      fi ;;
    4)
      read -rp "  $(T "Type the TZ: " "Digite o TZ: ")" chosen || true
      chosen="${chosen:-$atual}" ;;
    *) chosen="$atual" ;;
  esac
  # The host may not have tzdata installed (the container does), so only check the
  # zoneinfo file when the directory exists; always check the name's format.
  if [[ ! "$chosen" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]]; then
    bad=1
  elif [[ "$chosen" != "UTC" && -d /usr/share/zoneinfo && ! -e "/usr/share/zoneinfo/$chosen" ]]; then
    bad=1
  fi
  if (( bad )); then
    warn "$(T "TZ '$chosen' is not valid; keeping $atual" "TZ '$chosen' não é válido; mantendo $atual")"
    chosen="$atual"
  fi
  env_set TZ "$chosen"
  ok "TZ=$chosen"
}

# -----------------------------------------------------------------------------
# Wine version / Versão do Wine
# -----------------------------------------------------------------------------
escolher_wine() {
  local atual def=1 opt v br
  atual="$(env_get WINE_VERSION)"; atual="${atual:-10.0.0.0~jammy-1}"
  [[ "$atual" == 11.* ]] && def=2
  echo "  ${C_BOLD}$(T "Wine version" "Versão do Wine")${C_RESET} ${C_DIM}($(T "current" "atual"): ${atual%%~*})${C_RESET}"
  echo "    1) Wine 10  ${C_GREEN}($(T "recommended" "recomendado"))${C_RESET}  ${C_DIM}— $(T "works with the official MetaQuotes installer" "funciona com o instalador oficial da MetaQuotes")${C_RESET}"
  echo "    2) Wine 11.20 (devel)  ${C_DIM}— $(T "newer; the official MetaQuotes installer may fail" "mais novo; o instalador oficial da MetaQuotes pode falhar")${C_RESET}"
  read -rp "  $(T "Option" "Opção") [1-2] (Enter=$def): " opt || true
  case "${opt:-$def}" in
    2) v="11.20~jammy-1"; br="devel" ;;   # 11.20 is a development release (11.0 was the stable one)
    *) v="10.0.0.0~jammy-1"; br="stable" ;;
  esac
  env_set WINE_VERSION "$v"
  env_set WINE_BRANCH "$br"
  ok "Wine ${v%%~*} (WINE_BRANCH=$br, WINE_VERSION=$v)"
}

# chown only what is not 1000:1000 yet (Wine prefixes are large)
garantir_dono() { find "$@" \( ! -uid 1000 -o ! -gid 1000 \) -exec chown -h 1000:1000 {} + 2>/dev/null || true; }

# -----------------------------------------------------------------------------
# Project file generation / Geração dos arquivos do projeto
# -----------------------------------------------------------------------------
# Validates a compose file of this project (VNC_PASSWORD is a dummy: .env may not exist yet)
compose_valido() {
  command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 || return 0
  env -u TZ VNC_PASSWORD=validation docker compose --project-directory "$APP_DIR" -f "$1" config -q
}

# gerar_arquivos rewrites compose and supervisord.conf: put the extra terminals back.
# Works on copies and only replaces the real files after validation.
reregistrar_terminais_extras() {
  local id prio=70 compose="$APP_DIR/docker-compose.yml" conf="$APP_DIR/docker/supervisord.conf"
  cp "$compose" "$compose.tmp" && cp "$conf" "$conf.tmp" || return 1
  local dir
  while IFS= read -r dir; do
    id="${dir##*/prefix-}"
    [[ "$id" == "mt4" || "$id" == "mt5" ]] && continue   # already in the heredocs
    if [[ ! "$id" =~ ^mt[45][a-z0-9]{1,12}$ ]]; then
      warn "$(T "ignoring $dir: the name does not match mt4/mt5 + 1 to 12 letters or digits, so it is NOT registered as a terminal" "ignorando $dir: o nome não segue mt4/mt5 + 1 a 12 letras ou números, então NÃO é registrado como terminal")"
      continue
    fi
    [[ -s "$dir/.mt_exe_path" ]] || continue             # not installed
    grep -qF "./data/prefix-$id:" "$compose.tmp" \
      || sed -i "/- \.\/data\/prefix-mt5:\/home/a\\      - ./data/prefix-$id:/home/mt/prefix/$id" "$compose.tmp"
    if ! grep -qF "./data/prefix-$id:" "$compose.tmp"; then
      warn "$(T "$id: could not add its volume to docker-compose.yml" "$id: não consegui adicionar o volume ao docker-compose.yml")"
      continue
    fi
    grep -qF "[program:$id]" "$conf.tmp" && continue
    cat >> "$conf.tmp" <<EOF

[program:$id]
command=/opt/mt/bin/run-terminal $id
environment=DISPLAY=":99"
priority=$prio
autorestart=true
startsecs=15
startretries=10
stopsignal=TERM
stopwaitsecs=60
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
EOF
    prio=$((prio + 1))
  done < <(find "$APP_DIR/data" -maxdepth 1 -type d -name 'prefix-*' 2>/dev/null | sort)
  if ! compose_valido "$compose.tmp"; then
    rm -f "$compose.tmp" "$conf.tmp"
    err "$(T "docker-compose.yml failed validation" "o docker-compose.yml não passou na validação")"
    return 1
  fi
  # "cat >" keeps the inode (supervisord.conf is bind-mounted)
  cat "$compose.tmp" > "$compose" && cat "$conf.tmp" > "$conf"
  rm -f "$compose.tmp" "$conf.tmp"
}

gerar_arquivos() {
  mkdir -p "$APP_DIR"/{docker/bin,docker/lib,scripts,data/{prefix-mt4,prefix-mt5,logs,installers}}

  cat > "$APP_DIR/.dockerignore" <<'EOF'
data/
backups/
scripts/
EAs/
.env
*.log
EOF

  cat > "$APP_DIR/Dockerfile" <<'EOF'
FROM ubuntu:22.04

ARG DEBIAN_FRONTEND=noninteractive
ARG WINE_BRANCH=stable
# Wine 10 is pinned and recommended: on Wine 11 the official MetaQuotes installer
# may fail ("A debugger has been found running"). Empty = always the latest.
ARG WINE_VERSION=10.0.0.0~jammy-1
# Pin Winetricks to a tagged release for reproducible builds; update deliberately after testing.
ARG WINETRICKS_VERSION=20260125
ARG MT_UID=1000
ARG MT_GID=1000

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=America/Sao_Paulo \
    DISPLAY=:99 \
    WINEDEBUG=-all \
    MALLOC_ARENA_MAX=2 \
    PATH="/opt/mt/bin:${PATH}"

RUN set -eux; \
    dpkg --add-architecture i386; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates wget gnupg; \
    mkdir -pm755 /etc/apt/keyrings; \
    wget -qO /etc/apt/keyrings/winehq-archive.key https://dl.winehq.org/wine-builds/winehq.key; \
    wget -qNP /etc/apt/sources.list.d/ https://dl.winehq.org/wine-builds/ubuntu/dists/jammy/winehq-jammy.sources; \
    apt-get update; \
    V=""; if [ -n "${WINE_VERSION}" ]; then V="=${WINE_VERSION}"; fi; \
    apt-get install -y --no-install-recommends \
        "winehq-${WINE_BRANCH}${V}" "wine-${WINE_BRANCH}${V}" \
        "wine-${WINE_BRANCH}-i386${V}" "wine-${WINE_BRANCH}-amd64${V}" \
        xvfb x11vnc x11-utils fluxbox \
        novnc websockify supervisor \
        cabextract unzip p7zip-full \
        procps tzdata fonts-liberation \
        libgnutls30 libgnutls30:i386 \
        libfreetype6 libfreetype6:i386 \
        libfontconfig1 libfontconfig1:i386 \
        winbind; \
    ln -sf vnc.html /usr/share/novnc/index.html; \
    apt-get autoremove -y; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/* /tmp/*

RUN { wget -qO /usr/local/bin/winetricks \
      "https://raw.githubusercontent.com/Winetricks/winetricks/${WINETRICKS_VERSION}/src/winetricks" \
    || { echo "WARN: using winetricks master"; wget -qO /usr/local/bin/winetricks \
      "https://raw.githubusercontent.com/Winetricks/winetricks/master/src/winetricks"; }; } && \
    head -n1 /usr/local/bin/winetricks | grep -q '^#!' && \
    chmod 755 /usr/local/bin/winetricks

RUN groupadd -g "${MT_GID}" mt && \
    useradd -m -u "${MT_UID}" -g mt -s /bin/bash mt && \
    mkdir -p /home/mt/prefix/mt4 /home/mt/prefix/mt5 /home/mt/logs /home/mt/installers /tmp/.X11-unix && \
    chmod 1777 /tmp/.X11-unix && \
    chown -R mt:mt /home/mt

COPY docker/bin/ /opt/mt/bin/
COPY docker/lib/ /opt/mt/lib/
COPY docker/supervisord.conf /etc/supervisor/mt.conf
RUN chmod 755 /opt/mt/bin/* && chmod 644 /opt/mt/lib/common.sh /etc/supervisor/mt.conf

USER mt
WORKDIR /home/mt
EXPOSE 6080
STOPSIGNAL SIGTERM
ENTRYPOINT ["/opt/mt/bin/mt-entrypoint"]
EOF

  cat > "$APP_DIR/docker-compose.yml" <<'EOF'
name: mt-docker

services:
  mt:
    build:
      context: .
      args:
        WINE_BRANCH: ${WINE_BRANCH:-stable}
        WINE_VERSION: ${WINE_VERSION:-10.0.0.0~jammy-1}
    image: ${IMAGE_NAME:-mt-trader:local}
    container_name: ${CONTAINER_NAME:-mt}
    hostname: mt-docker
    restart: unless-stopped
    init: true
    stop_signal: SIGTERM
    stop_grace_period: 60s

    ports:
      - "${BIND_ADDR:-127.0.0.1}:${NOVNC_PORT:-6080}:6080"

    environment:
      TZ: "${TZ:-America/Sao_Paulo}"
      MT_LANG: "${MT_LANG:-en}"
      RESOLUTION: "${RESOLUTION:-1024x600x16}"
      VNC_PASSWORD: "${VNC_PASSWORD:?VNC_PASSWORD is not set / não definida; run scripts/setup-host.sh}"
      EA_DEPS_MT4: "${EA_DEPS_MT4:-corefonts vcrun2019 winhttp gdiplus msxml6}"
      EA_DEPS_MT5: "${EA_DEPS_MT5:-corefonts vcrun2019 winhttp gdiplus msxml6}"
      MT4_ARCH: "${MT4_ARCH:-win64}"

    volumes:
      - ./data/prefix-mt4:/home/mt/prefix/mt4
      - ./data/prefix-mt5:/home/mt/prefix/mt5
      - ./data/logs:/home/mt/logs
      - ./data/installers:/home/mt/installers:ro
      - ./docker/supervisord.conf:/etc/supervisor/mt.conf:ro
      - ./docker/lib/common.sh:/opt/mt/lib/common.sh:ro

    # /tmp in RAM (tmpfs): /tmp/vnc.pass (VNC password) is never written to disk.
    # Also holds supervisor.sock and the temporary installer; counts toward mem_limit only while used.
    tmpfs:
      - /tmp:size=128m,mode=1777,uid=1000,gid=1000

    shm_size: ${SHM_SIZE:-128m}
    mem_limit: ${MEM_LIMIT:-800m}
    memswap_limit: ${MEMSWAP_LIMIT:-2800m}
    cpus: ${CPUS:-1.0}
    pids_limit: ${PIDS_LIMIT:-1024}
    ulimits:
      nofile:
        soft: 65536
        hard: 65536

    cap_drop: [ALL]
    security_opt:
      - no-new-privileges:true

    healthcheck:
      test: ["CMD", "bash", "-c", "xdpyinfo -display :99 >/dev/null 2>&1 && (exec 3<>/dev/tcp/127.0.0.1/5900) 2>/dev/null && (exec 3<>/dev/tcp/127.0.0.1/6080) 2>/dev/null"]
      interval: 60s
      timeout: 10s
      retries: 3
      start_period: 120s

    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF

  cat > "$APP_DIR/docker/lib/common.sh" <<'EOF'
#!/usr/bin/env bash
LOG_DIR="${LOG_DIR:-/home/mt/logs}"
LOG_FILE="$LOG_DIR/mt-docker.log"
export WINEDEBUG="${WINEDEBUG:--all}"
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-winemenubuilder.exe=d}"
export DISPLAY="${DISPLAY:-:99}"

# L "english" "português" → message in the language set by MT_LANG (en|pt)
MT_LANG="${MT_LANG:-en}"
L() { if [[ "$MT_LANG" == pt* ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

log() {
  local lvl="$1" comp="$2"; shift 2
  local line
  line="$(date '+%Y-%m-%dT%H:%M:%S%z') [$lvl] [$comp] $*"
  echo "$line"
  echo "$line" >> "$LOG_FILE" 2>/dev/null || true
}
die() { log ERROR "$1" "${*:2}"; exit 1; }

retry() {
  local n="$1" d="$2" i; shift 2
  for ((i = 1; i <= n; i++)); do
    if "$@"; then return 0; fi
    log WARN retry "$(L "attempt $i/$n failed: $*" "tentativa $i/$n falhou: $*")"
    sleep $((d * i))
  done
  return 1
}

mem_limit_mb() {
  local v=max
  if   [[ -r /sys/fs/cgroup/memory.max ]]; then v="$(</sys/fs/cgroup/memory.max)"
  elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then v="$(</sys/fs/cgroup/memory/memory.limit_in_bytes)"
  fi
  if [[ "$v" == "max" || ! "$v" =~ ^[0-9]+$ || ${#v} -gt 12 ]]; then
    awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo
  else
    echo $(( v / 1048576 ))
  fi
}

# pgrep limited to THIS WINEPREFIX (exact match: the mt4 prefix must not match mt4b)
prefix_pgrep() {
  local name="$1" pid cwd
  for pid in $(pgrep -fi "$name" 2>/dev/null || true); do
    cwd="$(readlink -f "/proc/$pid/cwd" 2>/dev/null || true)"
    [[ "$cwd" == "$WINEPREFIX" || "$cwd" == "$WINEPREFIX"/* ]] && return 0
    grep -qzxF "WINEPREFIX=$WINEPREFIX" "/proc/$pid/environ" 2>/dev/null && return 0
  done
  return 1
}

load_terminal() {
  local default_deps="corefonts vcrun2019 winhttp gdiplus msxml6"
  local id="${1:-}"
  case "$id" in
    mt4|mt4[a-z0-9]*)
      MT_ID="$id"; MT_NAME="MetaTrader 4"; MT_ARCH="${MT4_ARCH:-win64}"; MT_EXE_NAME="terminal.exe"
      # The current mt4setup.exe installs MT5; the real MT4 installer is mt4oldsetup.exe
      # (the same one MetaQuotes' own mt4ubuntu.sh downloads). A broker installer placed
      # in /home/mt/installers/ still takes priority (see --installer / host menu).
      MT_URL="https://download.mql5.com/cdn/web/metaquotes.software.corp/mt4/mt4oldsetup.exe"
      MT_DEPS="${EA_DEPS_MT4:-$default_deps}" ;;
    mt5|mt5[a-z0-9]*)
      MT_ID="$id"; MT_NAME="MetaTrader 5"; MT_ARCH="win64"; MT_EXE_NAME="terminal64.exe"
      MT_URL="https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe"
      MT_DEPS="${EA_DEPS_MT5:-$default_deps}" ;;
    *) die lib "$(L "invalid terminal: '${1:-}'" "terminal inválido: '${1:-}'")" ;;
  esac
  export WINEPREFIX="/home/mt/prefix/$MT_ID"
  export WINEARCH="$MT_ARCH"
  MT_MARKER="$WINEPREFIX/.mt_exe_path"
}

find_exe() {
  # Prefer the expected name; for MT4 also accept terminal64.exe only as a last resort
  # (so we can warn that the official installer delivered MT5 instead of MT4).
  local found
  found="$(find "$WINEPREFIX/drive_c" -maxdepth 6 -type f -iname "$MT_EXE_NAME" \
       -not -ipath '*/windows/*' -print -quit 2>/dev/null || true)"
  if [[ -n "$found" ]]; then
    printf '%s' "$found"
    return 0
  fi
  if [[ "$MT_ID" == "mt4" ]]; then
    found="$(find "$WINEPREFIX/drive_c" -maxdepth 6 -type f -iname 'terminal64.exe' \
         -not -ipath '*/windows/*' -print -quit 2>/dev/null || true)"
    if [[ -n "$found" ]]; then
      log WARN install "$(L \
        "found terminal64.exe instead of terminal.exe — the installer delivered MT5. Use mt4oldsetup.exe or a broker MT4 installer (place it in data/installers/ and re-run with --installer)" \
        "encontrado terminal64.exe em vez de terminal.exe — o instalador entregou o MT5. Use o mt4oldsetup.exe ou um instalador MT4 de corretora (coloque em data/installers/ e rode com --installer)")"
    fi
  fi
  printf '%s' "$found"
}
EOF

  cat > "$APP_DIR/docker/bin/mt-entrypoint" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /opt/mt/lib/common.sh
COMP="entrypoint"

log INFO "$COMP" "$(L "starting (uid=$(id -u))" "iniciando (uid=$(id -u))")"

for d in /home/mt/logs /home/mt/prefix/*; do
  [[ -d "$d" ]] || continue
  [[ -w "$d" ]] || die "$COMP" "$(L \
    "no write permission on $d. On the host run: chown -R 1000:1000 <APP_DIR>/data" \
    "sem permissão de escrita em $d. No host: chown -R 1000:1000 <APP_DIR>/data")"
done

[[ -n "${VNC_PASSWORD:-}" ]] || die "$COMP" "$(L "VNC_PASSWORD is empty. Run scripts/setup-host.sh" "VNC_PASSWORD vazia. Rode scripts/setup-host.sh")"
(( ${#VNC_PASSWORD} >= 8 )) || die "$COMP" "$(L "VNC_PASSWORD needs at least 8 characters" "VNC_PASSWORD precisa de pelo menos 8 caracteres")"
if (( ${#VNC_PASSWORD} > 8 )); then
  log WARN "$COMP" "$(L "VNC_PASSWORD has ${#VNC_PASSWORD} chars; x11vnc only uses the first 8" "VNC_PASSWORD tem ${#VNC_PASSWORD} chars; x11vnc usa só os 8 primeiros")"
  VNC_PASSWORD="${VNC_PASSWORD:0:8}"
fi
( umask 077; printf '%s\n' "$VNC_PASSWORD" > /tmp/vnc.pass )
chmod 600 /tmp/vnc.pass 2>/dev/null || true
unset VNC_PASSWORD

# /tmp is a tmpfs (compose), so the image's /tmp/.X11-unix is hidden: recreate it
mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix 2>/dev/null || true
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99 /tmp/supervisor.sock /tmp/supervisord.pid

LIMIT="$(mem_limit_mb)"
log INFO "$COMP" "$(L "effective memory limit: ${LIMIT}MB" "limite de memória efetivo: ${LIMIT}MB")"
(( LIMIT >= 700 )) || log WARN "$COMP" "$(L "memory < 700MB: MT5 + Wine may hit OOM" "memória < 700MB: MT5 + Wine podem sofrer OOM")"

export RESOLUTION="${RESOLUTION:-1024x600x16}"
log INFO "$COMP" "$(L "starting supervisord (resolution $RESOLUTION)" "iniciando supervisord (resolução $RESOLUTION)")"
exec supervisord -c /etc/supervisor/mt.conf
EOF

  cat > "$APP_DIR/docker/bin/mt-sv" <<'EOF'
#!/usr/bin/env bash
exec supervisorctl -s unix:///tmp/supervisor.sock "$@"
EOF

  cat > "$APP_DIR/docker/bin/run-terminal" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /opt/mt/lib/common.sh

ID="${1:?usage: run-terminal mt4|mt5}"
load_terminal "$ID"
COMP="run-$ID"
WPID=""

stop() {
  # Still waiting for the installation: nothing to shut down (and we must not
  # start Wine here, it would create a prefix from scratch).
  if [[ -z "$WPID" ]]; then
    log INFO "$COMP" "$(L "SIGTERM received before $MT_NAME started: exiting" "SIGTERM recebido antes de iniciar $MT_NAME: saindo")"
    exit 0
  fi
  log INFO "$COMP" "$(L "SIGTERM received: shutting $MT_NAME down gracefully" "SIGTERM recebido: encerrando $MT_NAME com graça")"
  WINEPREFIX="$WINEPREFIX" wine taskkill /IM "$MT_EXE_NAME" 2>/dev/null || true
  kill -TERM "$WPID" 2>/dev/null || true
  # Keep well under supervisord stopwaitsecs so we finish before SIGKILL
  for _ in $(seq 1 25); do
    kill -0 "$WPID" 2>/dev/null || break
    sleep 1
  done
  # Always kill wineserver for this prefix (avoids orphans and hung -w)
  WINEPREFIX="$WINEPREFIX" wineserver -k 2>/dev/null || true
  wait "$WPID" 2>/dev/null || true
  timeout 15 env WINEPREFIX="$WINEPREFIX" wineserver -w 2>/dev/null || true
  exit 0
}
trap stop TERM INT

n=0
until [[ -s "$MT_MARKER" ]]; do
  if (( n % 30 == 0 )); then
    log WARN "$COMP" "$(L "$MT_NAME is not installed. Run: docker compose exec mt mt-install $ID" "$MT_NAME não instalado. Rode: docker compose exec mt mt-install $ID")"
  fi
  n=$((n + 1))
  sleep 10 & wait $!
done

EXE="$(<"$MT_MARKER")"
[[ -f "$EXE" ]] || die "$COMP" "$(L "executable not found: $EXE (reinstall: mt-install $ID --force)" "executável não existe: $EXE (reinstale: mt-install $ID --force)")"

log INFO "$COMP" "$(L "starting $MT_NAME: $EXE" "iniciando $MT_NAME: $EXE")"
cd "$(dirname "$EXE")"
wine "$EXE" /portable &
WPID=$!

rc=0
wait "$WPID" || rc=$?
# LiveUpdate: the original process exits after launching the updated binary.
# Wait until no terminal remains for this prefix before exiting, so supervisor
# does not start a second concurrent instance.
for _ in $(seq 1 30); do
  if ! prefix_pgrep "$MT_EXE_NAME"; then
    break
  fi
  # If a new instance appeared under the same prefix, treat as LiveUpdate success
  # and keep waiting for it to settle rather than exiting immediately.
  sleep 2
done
timeout 20 env WINEPREFIX="$WINEPREFIX" wineserver -w 2>/dev/null || true
log WARN "$COMP" "$(L "$MT_NAME exited (rc=$rc); supervisor will restart it" "$MT_NAME encerrou (rc=$rc); supervisor vai reiniciar")"
sleep 5
exit "$rc"
EOF

  cat > "$APP_DIR/docker/bin/mt-install" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /opt/mt/lib/common.sh
COMP="install"

usage() {
  L "Usage: mt-install mt4|mt5 [--force] [--skip-deps] [--installer PATH]" \
    "Uso: mt-install mt4|mt5 [--force] [--skip-deps] [--installer CAMINHO]"
  echo
}

ID="${1:-}"
[[ "$ID" == "-h" || "$ID" == "--help" ]] && { usage; exit 0; }
[[ -n "$ID" ]] || { usage; exit 1; }
shift
FORCE=0; SKIP_DEPS=0; LOCAL_INSTALLER=""
while (($#)); do
  case "$1" in
    --force) FORCE=1 ;;
    --skip-deps) SKIP_DEPS=1 ;;
    --installer) LOCAL_INSTALLER="${2:?}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "$COMP" "$(L "unknown option: $1" "opção desconhecida: $1")" ;;
  esac
  shift
done

load_terminal "$ID"

RUNFLAG=/tmp/mt-install.running
if [[ -f "$RUNFLAG" ]] && kill -0 "$(cat "$RUNFLAG")" 2>/dev/null; then
  die "$COMP" "$(L "another installation is in progress" "outra instalação em andamento")"
fi
echo $$ > "$RUNFLAG"
INSTALLER="/tmp/mt-setup-$ID.exe"
# Helper: kill wineserver for this prefix and wait (with timeout) so we never hang.
wineserver_kill_wait() {
  WINEPREFIX="$WINEPREFIX" wineserver -k 2>/dev/null || true
  timeout 30 env WINEPREFIX="$WINEPREFIX" wineserver -w 2>/dev/null || true
}

cleanup() {
  rm -f "$RUNFLAG" "$INSTALLER"
  if ! prefix_pgrep "${MT_EXE_NAME:-terminal}"; then
    wineserver_kill_wait
  fi
}
trap cleanup EXIT
trap 'log ERROR "$COMP" "$(L "installation failed (see the messages above)" "a instalação falhou (veja as mensagens acima)")"' ERR

LIMIT="$(mem_limit_mb)"
(( LIMIT >= 600 )) || die "$COMP" "$(L "memory limit (${LIMIT}MB) < 600MB" "limite de memória (${LIMIT}MB) < 600MB")"
xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 || die "$COMP" "$(L "display $DISPLAY unavailable" "display $DISPLAY indisponível")"

if [[ -s "$MT_MARKER" && $FORCE -eq 0 ]]; then
  log INFO "$COMP" "$(L "$MT_NAME already installed: nothing to do" "$MT_NAME já instalado: nada a fazer")"
  exit 0
fi
if (( FORCE )) && prefix_pgrep "$MT_EXE_NAME"; then
  die "$COMP" "$(L "$MT_NAME is running. Stop it: mt-sv stop $ID" "$MT_NAME em execução. Pare: mt-sv stop $ID")"
fi
if (( FORCE )); then rm -f "$MT_MARKER"; fi

if [[ ! -f "$WINEPREFIX/.mt_prefix_ready" ]]; then
  log INFO "$COMP" "$(L "creating $MT_ARCH prefix" "criando prefixo $MT_ARCH")"
  WINEDLLOVERRIDES="mscoree,mshtml=d;winemenubuilder.exe=d" timeout 300 wineboot --init
  wineserver_kill_wait
  touch "$WINEPREFIX/.mt_prefix_ready"
fi

if (( SKIP_DEPS == 0 )); then
  mkdir -p "$WINEPREFIX/.deps"
  failed=()
  for dep in $MT_DEPS; do
    if [[ -f "$WINEPREFIX/.deps/$dep" ]]; then
      log INFO deps "$(L "$dep already installed" "$dep já instalado")"; continue
    fi
    log INFO deps "$(L "installing $dep" "instalando $dep")"
    if retry 2 10 timeout 2400 winetricks -q "$dep"; then
      touch "$WINEPREFIX/.deps/$dep"
    elif retry 1 5 timeout 2400 winetricks --force -q "$dep"; then
      # SHA256 of Microsoft redistributables changes; --force bypasses the checksum
      touch "$WINEPREFIX/.deps/$dep"
      log WARN deps "$(L "$dep installed with --force (checksum mismatch)" "$dep instalado com --force (checksum divergente)")"
    else
      failed+=("$dep")
      log ERROR deps "$(L "failed: $dep" "falhou: $dep")"
      log WARN deps "$(L "if Microsoft's URL changed, try updating WINETRICKS_VERSION in the Dockerfile" "se a URL da Microsoft mudou, tente atualizar WINETRICKS_VERSION no Dockerfile")"
    fi
    wineserver_kill_wait
  done
  if [[ ! -f "$WINEPREFIX/.deps/win10" ]]; then
    if winetricks -q win10; then touch "$WINEPREFIX/.deps/win10"; fi
    wineserver_kill_wait
  fi
  if ((${#failed[@]} > 0)); then
    log WARN deps "$(L "failed: ${failed[*]}" "falharam: ${failed[*]}")"
  fi
fi

if [[ -n "$LOCAL_INSTALLER" ]]; then
  [[ -f "$LOCAL_INSTALLER" ]] || die "$COMP" "$(L "installer not found: $LOCAL_INSTALLER" "instalador não encontrado: $LOCAL_INSTALLER")"
  cp "$LOCAL_INSTALLER" "$INSTALLER"
else
  log INFO "$COMP" "$(L "downloading $MT_URL" "baixando $MT_URL")"
  retry 3 5 wget --timeout=30 --tries=1 -q -O "$INSTALLER" "$MT_URL" || die "$COMP" "$(L "download failed" "download falhou")"
fi
size="$(stat -c %s "$INSTALLER")"
(( size >= 200000 )) || die "$COMP" "$(L "installer too small (${size} bytes)" "instalador pequeno demais (${size} bytes)")"
[[ "$(head -c2 "$INSTALLER")" == "MZ" ]] || die "$COMP" "$(L "header is not a Windows executable (MZ)" "cabeçalho não é executável Windows (MZ)")"

log INFO "$COMP" "$(L "running the installer (watch it through noVNC)" "executando instalador (acompanhe pelo noVNC)")"
timeout 900 wine "$INSTALLER" /auto >> "$LOG_DIR/setup-$ID.log" 2>&1 &
SETUP_PID=$!
terminal_seen=0
MSG_STARTED="$(L "terminal started; waiting 90s for MQL/data extraction" "terminal iniciou; aguardando 90s para extração MQL/bases")"
# Also watch for the alternate name (official mt4setup may launch terminal64.exe)
_alt_name=""
[[ "$MT_ID" == "mt4" ]] && _alt_name="terminal64.exe"
for ((i = 0; i < 180; i++)); do
  if prefix_pgrep "$MT_EXE_NAME" || { [[ -n "$_alt_name" ]] && prefix_pgrep "$_alt_name"; }; then
    log INFO "$COMP" "$MSG_STARTED"
    sleep 90
    terminal_seen=1
    break
  fi
  if ! kill -0 "$SETUP_PID" 2>/dev/null; then
    log INFO "$COMP" "$(L "installer exited; waiting up to 60s for the terminal" "instalador encerrou; aguardando terminal por até 60s")"
    for ((j = 0; j < 12; j++)); do
      if prefix_pgrep "$MT_EXE_NAME" || { [[ -n "$_alt_name" ]] && prefix_pgrep "$_alt_name"; }; then
        log INFO "$COMP" "$MSG_STARTED"
        sleep 90
        terminal_seen=1
        break 2
      fi
      sleep 5
    done
    break
  fi
  sleep 5
done
(( terminal_seen )) || log WARN "$COMP" "$(L "terminal not detected in time" "terminal não detectado no prazo")"

if kill -0 "$SETUP_PID" 2>/dev/null; then
  kill -TERM "$SETUP_PID" 2>/dev/null || true
  sleep 3
  wait "$SETUP_PID" 2>/dev/null || true
fi

EXE="$(find_exe || true)"
if [[ -z "$EXE" ]]; then
  find "$WINEPREFIX/drive_c" -iname 'terminal*.exe' 2>/dev/null | head -20 >> "$LOG_DIR/setup-$ID.log" || true
  if [[ "$MT_ID" == "mt4" ]]; then
    die "$COMP" "$(L \
      "terminal.exe not found. The installer may have delivered MT5. Place mt4oldsetup.exe or a real MT4 broker installer in /home/mt/installers/ and re-run: mt-install mt4 --installer /home/mt/installers/YOURFILE.exe (see $LOG_DIR/setup-$ID.log)" \
      "terminal.exe não encontrado. O instalador pode ter entregado o MT5. Coloque o mt4oldsetup.exe ou um instalador real de MT4 de corretora em /home/mt/installers/ e rode: mt-install mt4 --installer /home/mt/installers/SEUARQUIVO.exe (veja $LOG_DIR/setup-$ID.log)")"
  fi
  die "$COMP" "$(L "$MT_EXE_NAME not found (see $LOG_DIR/setup-$ID.log)" "$MT_EXE_NAME não encontrado (veja $LOG_DIR/setup-$ID.log)")"
fi

# Always kill leftover Wine processes for this prefix so wineserver -w cannot hang forever
if prefix_pgrep "$MT_EXE_NAME" || { [[ -n "$_alt_name" ]] && prefix_pgrep "$_alt_name"; }; then
  log INFO "$COMP" "$(L "closing the leftover terminal to hand over to the supervisor" "fechando terminal órfão para entrega ao supervisor")"
  WINEPREFIX="$WINEPREFIX" wine taskkill /IM "$MT_EXE_NAME" 2>/dev/null || true
  [[ -n "$_alt_name" ]] && WINEPREFIX="$WINEPREFIX" wine taskkill /IM "$_alt_name" 2>/dev/null || true
  for _ in $(seq 1 20); do
    prefix_pgrep "$MT_EXE_NAME" || { [[ -n "$_alt_name" ]] && prefix_pgrep "$_alt_name"; } || break
    sleep 1
  done
fi
# Unconditional kill+wait (with timeout) — prevents the infinite wineserver -w deadlock
wineserver_kill_wait
sleep 2
echo "$EXE" > "$MT_MARKER"
chmod 700 "$WINEPREFIX"
rm -rf "$HOME/.cache/winetricks" "$HOME/.cache/fontconfig"
log INFO "$COMP" "$(L "$MT_NAME installed: $EXE" "$MT_NAME instalado: $EXE")"
log INFO "$COMP" "$(L "to start it now (manual install): mt-sv start $ID" "para iniciar agora (instalação manual): mt-sv start $ID")"
EOF

  cat > "$APP_DIR/docker/supervisord.conf" <<'EOF'
[supervisord]
nodaemon=true
logfile=/dev/stdout
logfile_maxbytes=0
pidfile=/tmp/supervisord.pid
loglevel=info

[unix_http_server]
file=/tmp/supervisor.sock
chmod=0700

[rpcinterface:supervisor]
supervisor.rpcinterface_factory=supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///tmp/supervisor.sock

[program:xvfb]
command=bash -c "rm -f /tmp/.X99-lock /tmp/.X11-unix/X99; exec Xvfb :99 -screen 0 %(ENV_RESOLUTION)s -ac -nolisten tcp -noreset"
priority=10
autorestart=true
startsecs=3
stopwaitsecs=10
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:fluxbox]
command=bash -c "for i in $(seq 1 30); do xdpyinfo -display :99 >/dev/null 2>&1 && exec fluxbox; sleep 1; done; exit 1"
environment=DISPLAY=":99"
priority=20
autorestart=true
startsecs=3
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:x11vnc]
command=bash -c "for i in $(seq 1 30); do xdpyinfo -display :99 >/dev/null 2>&1 && exec x11vnc -display :99 -forever -rfbport 5900 -localhost -passwdfile /tmp/vnc.pass -noxdamage -nolookup -quiet; sleep 1; done; exit 1"
priority=30
autorestart=true
startsecs=3
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:novnc]
command=websockify --web=/usr/share/novnc 6080 127.0.0.1:5900
priority=40
autorestart=true
startsecs=3
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

; mt4/mt5 use autostart=false (nothing to run before installation). This one-shot
; starts the installed ones every time the container comes up (reboot, update...).
[program:autostart]
command=bash -c "for id in mt4 mt5; do if [ -s /home/mt/prefix/$id/.mt_exe_path ]; then supervisorctl -s unix:///tmp/supervisor.sock start $id; fi; done"
priority=45
autorestart=false
startsecs=0
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:mt4]
command=/opt/mt/bin/run-terminal mt4
environment=DISPLAY=":99"
priority=50
autostart=false
autorestart=true
startsecs=15
startretries=10
stopsignal=TERM
stopwaitsecs=60
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:mt5]
command=/opt/mt/bin/run-terminal mt5
environment=DISPLAY=":99"
priority=60
autostart=false
autorestart=true
startsecs=15
startretries=10
stopsignal=TERM
stopwaitsecs=60
stopasgroup=true
killasgroup=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
EOF

  cat > "$APP_DIR/scripts/setup-host.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077   # any file created here (.env, swap, etc.) is born restricted
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$APP_DIR/.env"

# UI language (saved by the main script in $APP_DIR/.lang)
LANG_UI="en"
if [[ -r "$APP_DIR/.lang" ]]; then LANG_UI="$(<"$APP_DIR/.lang")"; fi
[[ "$LANG_UI" == "pt" ]] || LANG_UI="en"
L() { if [[ "$LANG_UI" == "pt" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

log() { echo "$(date '+%Y-%m-%dT%H:%M:%S%z') [$1] [setup-host] ${*:2}"; }
die() { log ERROR "$*"; exit 1; }

[[ $EUID -eq 0 ]] || die "$(L "run as root: sudo $0" "execute como root: sudo $0")"
command -v docker >/dev/null 2>&1 || die "$(L "Docker not found" "Docker não encontrado")"
docker compose version >/dev/null 2>&1 || die "$(L "Docker Compose v2 not found" "Docker Compose v2 não encontrado")"

TOTAL_MB="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)"
SWAP_MB="$(awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo)"
AVAIL_MB="$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)"
CORES="$(nproc)"
# Automatic sizing (512 MB to 16+ GB) / Dimensionamento automático
RSS_PER_TERM=350          # MT5+Wine (worst case / pior caso)
CONTAINER_BASE=200        # Xvfb+VNC+supervisor+wineserver
TARGET_TERMS=5
HOST_RESERVE=$(( TOTAL_MB * 20 / 100 ))
(( HOST_RESERVE >= 256 )) || HOST_RESERVE=256
CAPACITY_MB=$(( TOTAL_MB - HOST_RESERVE ))

RSS_TARGET=$(( TARGET_TERMS * RSS_PER_TERM + CONTAINER_BASE ))
if (( CAPACITY_MB >= RSS_TARGET + 512 )); then
  SWAP_TARGET=1024
else
  SWAP_TARGET=$(( RSS_TARGET - CAPACITY_MB + 1024 ))
fi
DISK_FREE_MB="$(df -Pm / | awk 'NR==2{print $4}')"
(( SWAP_TARGET <= DISK_FREE_MB / 4 )) || SWAP_TARGET=$(( DISK_FREE_MB / 4 ))
(( SWAP_TARGET >= 1024 )) || SWAP_TARGET=1024
(( SWAP_TARGET <= 4096 )) || SWAP_TARGET=4096
log INFO "RAM=${TOTAL_MB}MB available=${AVAIL_MB}MB swap=${SWAP_MB}MB cpus=${CORES}"

if (( AVAIL_MB < 800 )); then
  log WARN "$(L "MemAvailable=${AVAIL_MB}MB < 800MB: the VPS is overloaded right now; the container may start slowly or hit a temporary OOM" "MemAvailable=${AVAIL_MB}MB < 800MB: VPS sobrecarregada agora; container pode iniciar lento ou sofrer OOM temporário")"
fi

make_swapfile() { # make_swapfile MB [dd]
  local mb="$1" mode="${2:-fast}"
  rm -f /swapfile
  if [[ "$mode" == "fast" ]]; then
    fallocate -l "${mb}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="$mb" status=none
  else
    dd if=/dev/zero of=/swapfile bs=1M count="$mb" status=none
  fi
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
}
if (( SWAP_TARGET > 0 && SWAP_MB < SWAP_TARGET - 100 )); then
  NEED=$(( SWAP_TARGET - SWAP_MB ))
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
    log WARN "$(L "/swapfile is already active but small (${SWAP_MB}MB); not recreating it while in use" "/swapfile já está ativo mas é pequeno (${SWAP_MB}MB); não vou recriá-lo em uso")"
  else
    log INFO "$(L "creating ${NEED}MB of swap" "criando swap de ${NEED}MB")"
    # An inactive existing file may be stale/undersized. Recreate it; never
    # remove or truncate /swapfile while it is active (checked above).
    if [[ -f /swapfile ]]; then rm -f /swapfile; fi
    SWAP_OK=0
    if make_swapfile "$NEED" && swapon /swapfile 2>/dev/null; then
      SWAP_OK=1
    else
      # fallocate-made swapfiles don't work on some filesystems: retry with dd.
      swapoff /swapfile >/dev/null 2>&1 || true
      rm -f /swapfile
      if make_swapfile "$NEED" dd && swapon /swapfile 2>/dev/null; then
        SWAP_OK=1
      else
        rm -f /swapfile
        log WARN "$(L "could not create/activate swapfile (OpenVZ/LXC or unsupported filesystem?)" "não foi possível criar/ativar swapfile (OpenVZ/LXC ou sistema de arquivos incompatível?)")"
      fi
    fi
    # only persist in fstab when swap really works (a broken entry only causes boot noise)
    if (( SWAP_OK )); then
      grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi
    SWAP_MB="$(awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo)"
  fi
fi

if   (( TOTAL_MB <= 1024 )); then SWAPPINESS=60
elif (( TOTAL_MB <= 2048 )); then SWAPPINESS=40
elif (( TOTAL_MB <= 4096 )); then SWAPPINESS=30
else SWAPPINESS=20; fi
cat > /etc/sysctl.d/99-mt-docker.conf <<SYS
vm.swappiness=$SWAPPINESS
vm.vfs_cache_pressure=50
SYS
sysctl -q -p /etc/sysctl.d/99-mt-docker.conf >/dev/null 2>&1 || log WARN "$(L "sysctl not applied" "sysctl não aplicado")"

MEM_MB=$CAPACITY_MB
# mt-install refuses to run below 600MB: keep that floor (the rest goes to swap)
(( MEM_MB >= 600 )) || MEM_MB=600
MAX_CONTAINER_SWAP=$(( SWAP_TARGET * 3 / 4 ))
MEMSWAP_MB=$(( MEM_MB + MAX_CONTAINER_SWAP ))

USABLE_MB=$(( CAPACITY_MB + SWAP_TARGET ))
TERM_CAP=$(( (USABLE_MB - CONTAINER_BASE) / RSS_PER_TERM ))
(( TERM_CAP >= 1 )) || TERM_CAP=1
(( TERM_CAP <= 5 )) || TERM_CAP=5
MIN_PIDS=$(( TERM_CAP * 512 + 512 ))
if (( TERM_CAP >= 4 )); then SHM=256; else SHM=128; fi

# "comfortably" = fits in RAM alone (TERM_CAP above also counts swap)
COMFORT=$(( (CAPACITY_MB - CONTAINER_BASE) / RSS_PER_TERM ))
(( COMFORT >= 1 )) || COMFORT=1
if (( COMFORT < 3 && TOTAL_MB <= 1024 )); then
  log WARN "$(L "VPS ${TOTAL_MB}MB runs $COMFORT terminal(s) comfortably; 3+ requires 2GB+ RAM" "VPS ${TOTAL_MB}MB roda $COMFORT terminal(is) com conforto; 3+ requer 2GB+ de RAM")"
fi
CPUS="$(LC_ALL=C awk -v n="$CORES" 'BEGIN{ if (n<=1) print "1.0"; else printf "%.1f", n-0.5 }')"

mkdir -p "$APP_DIR"/data/{prefix-mt4,prefix-mt5,logs,installers}
find "$APP_DIR/data" \( ! -uid 1000 -o ! -gid 1000 \) -exec chown -h 1000:1000 {} +
chmod 700 "$APP_DIR"/data/prefix-mt4 "$APP_DIR"/data/prefix-mt5
chmod 750 "$APP_DIR"/data/logs "$APP_DIR"/data/installers
chmod 755 "$APP_DIR"/scripts/*.sh

touch "$ENV_FILE"; chmod 600 "$ENV_FILE"

get_kv()     { grep -E "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" || true; }
set_kv() {
  if grep -qE "^$1=" "$ENV_FILE"; then
    local esc; esc="$(printf '%s' "$2" | sed 's/[&|\\]/\\&/g')"   # escape & | \ for sed
    sed -i "s|^$1=.*|$1=$esc|" "$ENV_FILE"
  else
    echo "$1=$2" >> "$ENV_FILE"
  fi
}
default_kv() { grep -qE "^$1=" "$ENV_FILE" || echo "$1=$2" >> "$ENV_FILE"; }

default_kv MEM_LIMIT "${MEM_MB}m"
default_kv MEMSWAP_LIMIT "${MEMSWAP_MB}m"
default_kv CPUS "$CPUS"
default_kv SHM_SIZE "${SHM}m"
default_kv PIDS_LIMIT "$MIN_PIDS"
default_kv IMAGE_NAME "mt-trader:local"
default_kv CONTAINER_NAME "mt"
default_kv TZ "America/Sao_Paulo"
default_kv BIND_ADDR "127.0.0.1"
default_kv NOVNC_PORT "6080"
default_kv RESOLUTION "1024x600x16"
default_kv EA_DEPS_MT4 'corefonts vcrun2019 winhttp gdiplus msxml6'
default_kv EA_DEPS_MT5 'corefonts vcrun2019 winhttp gdiplus msxml6'
# older versions wrote these values wrapped in quotes: strip them
sed -i -E "s/^(EA_DEPS_MT[45])=[\"'](.*)[\"']\$/\1=\2/" "$ENV_FILE"
default_kv MT4_ARCH "win64"
default_kv WARP_ENABLED "false"
set_kv MT_LANG "$LANG_UI"
# win32 breaks 64-bit installers ("Bad EXE format"); win64 runs both
[[ "$(get_kv MT4_ARCH)" == "win32" ]] && set_kv MT4_ARCH win64

# VNC password: at least 8 characters, and only the first 8 count (x11vnc)
VPW="$(get_kv VNC_PASSWORD)"
if (( ${#VPW} < 8 )); then
  [[ -z "$VPW" ]] || log WARN "$(L "VNC password shorter than 8 characters; generating a new one" "senha VNC com menos de 8 caracteres; gerando outra")"
  PW="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-8)"
  set_kv VNC_PASSWORD "$PW"
  log INFO "$(L "VNC password generated and saved in $ENV_FILE" "senha VNC gerada e salva em $ENV_FILE")"
  # the password goes to the terminal only, never through log() or a redirected stdout
  if { : > /dev/tty; } 2>/dev/null; then
    echo "    $(L "VNC password (WRITE IT DOWN NOW)" "Senha VNC (ANOTE AGORA)"): $PW" > /dev/tty
  fi
elif (( ${#VPW} > 8 )) && [[ "${VPW:0:8}" =~ ^[A-Za-z0-9_.@+=-]{8}$ ]]; then
  set_kv VNC_PASSWORD "${VPW:0:8}"
  log INFO "$(L "VNC password trimmed to the 8 characters that are actually used" "senha VNC reduzida aos 8 caracteres que de fato valem")"
else
  log INFO "$(L "existing VNC password kept" "senha VNC existente preservada")"
fi

# Daily cleanup: logs older than 15 days are deleted; logs over 50MB are truncated
CRON_MARKER="# mt-docker-log-cleanup"
CRON_CMD="0 3 * * * find ${APP_DIR}/data -type f -name '*.log' -mtime +15 -delete; find ${APP_DIR}/data/logs -type f -name '*.log' -size +50M -exec truncate -s 0 {} + ${CRON_MARKER}"
if command -v crontab >/dev/null 2>&1; then
  { crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" || true; echo "$CRON_CMD"; } | crontab -
  log INFO "$(L "log-cleanup cron installed/updated (daily at 03:00)" "cron de limpeza de logs instalado/atualizado (diário 03:00)")"
else
  log WARN "$(L "crontab not available; automatic log cleanup not configured" "crontab não disponível; limpeza automática de logs não configurada")"
fi

log INFO "$(L "limits" "limites"): mem=${MEM_MB}m memswap=${MEMSWAP_MB}m cpus=${CPUS} shm=${SHM}m"
log INFO "$(L "done" "pronto")"
EOF

  cat > "$APP_DIR/scripts/backup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LANG_UI="en"
if [[ -r "$ROOT/.lang" ]]; then LANG_UI="$(<"$ROOT/.lang")"; fi
[[ "$LANG_UI" == "pt" ]] || LANG_UI="en"
L() { if [[ "$LANG_UI" == "pt" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
log() { echo "$(date '+%Y-%m-%dT%H:%M:%S%z') [$1] [backup] ${*:2}"; }

KEEP="${BACKUP_KEEP:-0}"
[[ "$KEEP" =~ ^[0-9]+$ ]] || { log ERROR "$(L "BACKUP_KEEP must be a non-negative integer" "BACKUP_KEEP deve ser um inteiro não negativo")"; exit 1; }
DEST="${BACKUP_DIR:-}"
if [[ -z "$DEST" && -s "$ROOT/.backup_dir" ]]; then DEST="$(<"$ROOT/.backup_dir")"; fi
DEST="${DEST:-$ROOT/backups}"
mkdir -p -- "$DEST"
[[ -d "$DEST" && -w "$DEST" ]] || { log ERROR "$(L "backup destination is not writable" "destino do backup não permite gravação")"; exit 1; }
TS="$(date +%Y%m%d-%H%M%S)"
OUT="$DEST/mt-backup-$TS.tar.gz"
TMP_OUT="$(mktemp "$DEST/.mt-backup-$TS.XXXXXX.partial")"
TARERR="$(mktemp)"
cleanup() { [[ -z "${TMP_OUT:-}" ]] || rm -f -- "$TMP_OUT"; rm -f -- "$TARERR"; }
trap cleanup EXIT INT TERM

# Files can vanish while the terminals run, so du gets 3 attempts before giving up.
NEED=""
for attempt in 1 2 3; do
  if NEED="$(du -sm data 2>/dev/null | cut -f1)"; then break; fi
  NEED=""
  if (( attempt < 3 )); then sleep 2; fi
done
[[ "$NEED" =~ ^[0-9]+$ ]] || { log ERROR "$(L "could not measure the size of data/ (du failed); backup cancelled" "não foi possível medir o tamanho de data/ (du falhou); backup cancelado")"; exit 1; }
FREE="$(df -Pm "$DEST" | awk 'NR==2{print $4}')"; FREE="${FREE:-0}"
# Worst-case archives can be close to the uncompressed size. Keep 128 MiB headroom.
if (( FREE < NEED + 128 )); then
  log ERROR "$(L "insufficient free space: ${FREE}MB available; data uses ${NEED}MB and 128MB safety margin is required" "espaço insuficiente: ${FREE}MB livres; dados usam ${NEED}MB e é necessária margem de segurança de 128MB")"
  exit 1
fi

TARGETS=()
for pdir in data/prefix-*; do
  [[ -d "$pdir" ]] || continue
  p="${pdir#data/}"
  [[ -d "data/$p/drive_c" ]] || continue
  TARGETS+=("$p/drive_c")
  for extra in system.reg user.reg userdef.reg .mt_exe_path .mt_prefix_ready .deps dosdevices; do
    if [[ -e "data/$p/$extra" || -L "data/$p/$extra" ]]; then TARGETS+=("$p/$extra"); fi
  done
done
if ((${#TARGETS[@]} == 0)); then
  log ERROR "$(L "no prefix found; refusing to report an empty backup as successful" "nenhum prefixo encontrado; não vou declarar backup vazio como sucesso")"
  exit 1
fi

umask 077
log INFO "backup → $OUT (${TARGETS[*]})"
# Any tar warning/error is treated as failure: a partial backup must never be published.
if ! tar -C data -czf "$TMP_OUT" --exclude='Tester' --exclude='tester' "${TARGETS[@]}" 2>"$TARERR"; then
  log ERROR "$(L "tar failed; incomplete archive discarded" "tar falhou; arquivo incompleto descartado")"
  tail -n 10 "$TARERR" >&2 || true
  exit 1
fi
if ! gzip -t "$TMP_OUT" || ! tar -tzf "$TMP_OUT" >/dev/null; then
  log ERROR "$(L "archive integrity validation failed" "falha na validação de integridade do arquivo")"
  tail -n 10 "$TARERR" >&2 || true
  exit 1
fi
[[ -s "$TMP_OUT" ]] || { log ERROR "$(L "archive is empty" "arquivo vazio")"; exit 1; }
chmod 600 "$TMP_OUT"
# Avoid overwriting a same-second backup; append a collision-safe suffix if needed.
if [[ -e "$OUT" ]]; then OUT="$DEST/mt-backup-$TS-$(date +%N).tar.gz"; fi
mv -- "$TMP_OUT" "$OUT"
TMP_OUT=""
chown 1000:1000 "$OUT" 2>/dev/null || true
chmod 600 "$OUT"
if ! (cd "$DEST" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256"); then
  rm -f -- "$OUT" "$OUT.sha256"
  log ERROR "$(L "could not write backup checksum; backup discarded" "não foi possível gravar checksum; backup descartado")"
  exit 1
fi
chmod 600 "$OUT.sha256"
log INFO "ok: $(du -h "$OUT" | cut -f1)  $OUT"
if (( KEEP > 0 )); then
  mapfile -t OLD_BACKUPS < <(find "$DEST" -maxdepth 1 -type f -name 'mt-backup-*.tar.gz' -printf '%T@ %p\n' | sort -nr | awk -v k="$KEEP" 'NR>k{sub(/^[^ ]+ /, ""); print}')
  for old in "${OLD_BACKUPS[@]}"; do
    rm -f -- "$old" "$old.sha256"
    log INFO "$(L "removed old backup" "removido backup antigo"): $old"
  done
fi
EOF

  cat > "$APP_DIR/scripts/update.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
LANG_UI="en"
if [[ -r "$ROOT/.lang" ]]; then LANG_UI="$(<"$ROOT/.lang")"; fi
[[ "$LANG_UI" == "pt" ]] || LANG_UI="en"
L() { if [[ "$LANG_UI" == "pt" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
log() { echo "$(date '+%Y-%m-%dT%H:%M:%S%z') [$1] [update] ${*:2}"; }

log INFO "$(L "backup before the update" "backup antes da atualização")"
"$ROOT/scripts/backup.sh"
# Do not update unless a fresh, integrity-checked backup was produced.
LATEST="$(find "${BACKUP_DIR:-$(cat "$ROOT/.backup_dir" 2>/dev/null || printf '%s' "$ROOT/backups")}" -maxdepth 1 -type f -name 'mt-backup-*.tar.gz' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)"
[[ -n "$LATEST" && -s "$LATEST" && -s "$LATEST.sha256" ]] || { log ERROR "$(L "no validated backup found; update cancelled" "backup validado não encontrado; atualização cancelada")"; exit 1; }
(cd "$(dirname "$LATEST")" && sha256sum -c "$(basename "$LATEST").sha256") >/dev/null || { log ERROR "$(L "backup checksum failed; update cancelled" "checksum do backup falhou; atualização cancelada")"; exit 1; }

log INFO "$(L "rebuilding the image" "reconstruindo imagem")"
CARGS=(-f docker-compose.yml)
if [[ -f docker-compose.warp-full.yml ]] && grep -qx 'MT_VIA_WARP=true' .env 2>/dev/null; then CARGS+=(-f docker-compose.warp-full.yml); fi
env -u TZ docker compose "${CARGS[@]}" build --pull
env -u TZ docker compose "${CARGS[@]}" up -d

# Wait up to 3 minutes for the service healthcheck; fail visibly if it never recovers.
CN="$(grep -E '^CONTAINER_NAME=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
CN="${CN:-mt}"
for i in $(seq 1 36); do
  CID="$(docker compose "${CARGS[@]}" ps -q "$CN" 2>/dev/null || true)"
  if [[ -z "$CID" ]]; then sleep 5; continue; fi
  STATE="$(docker inspect -f '{{.State.Status}}' "$CID" 2>/dev/null || true)"
  HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CID" 2>/dev/null || true)"
  if [[ "$STATE" == "running" && ( "$HEALTH" == "healthy" || "$HEALTH" == "none" ) ]]; then
    # Also check that the supervisor socket is available when the container has it.
    if docker exec "$CID" test -S /tmp/supervisor.sock >/dev/null 2>&1 || [[ "$HEALTH" == "none" ]]; then
      log INFO "$(L "container is running and healthy" "container está em execução e saudável")"
      log INFO "$(L "finished" "concluído")"
      exit 0
    fi
  fi
  sleep 5
done
log ERROR "$(L "update completed but the container did not become healthy within 180 seconds; inspect docker compose logs" "atualização terminou, mas o container não ficou saudável em 180 segundos; verifique docker compose logs")"
docker compose "${CARGS[@]}" ps >&2 || true
docker compose "${CARGS[@]}" logs --tail 80 >&2 || true
exit 1
EOF

  reregistrar_terminais_extras || return 1

  chmod 755 "$APP_DIR"/docker/bin/* "$APP_DIR"/scripts/*.sh
  chmod 644 "$APP_DIR"/docker/lib/common.sh "$APP_DIR"/docker/supervisord.conf \
            "$APP_DIR"/Dockerfile "$APP_DIR"/docker-compose.yml "$APP_DIR"/.dockerignore
}

# Installs the "mt-menu" shortcut (a copy of this script in $APP_DIR/scripts)
# Instala o atalho "mt-menu" (cópia deste script em $APP_DIR/scripts)
instalar_atalho() {
  local alvo="$APP_DIR/scripts/mt-menu.sh"
  mkdir -p "$APP_DIR/scripts" 2>/dev/null || true
  if [[ "$SELF" != "$alvo" ]]; then
    cp -f "$SELF" "$alvo" 2>/dev/null && chmod 755 "$alvo" || return 0
  fi
  # Multi-terminal helpers are embedded in this script (ensure_terminal_scripts)
  ensure_terminal_scripts 2>/dev/null || true
  printf '#!/usr/bin/env bash\nexec bash %q "$@"\n' "$alvo" > "$MENU_BIN" 2>/dev/null \
    && chmod 755 "$MENU_BIN" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# Step 1 — Base install / Etapa 1 — Instalação base
# -----------------------------------------------------------------------------
etapa_instalar_base() {
  title "$(T "1 · Base installation" "1 · Instalação base")"
  require_root

  case "$(. /etc/os-release 2>/dev/null; echo "${ID:-?}")" in
    ubuntu|debian) ;;
    *) warn "$(T "This system is not Ubuntu/Debian; the script was designed for them." "Sistema não é Ubuntu/Debian; o script foi pensado para eles.")" ;;
  esac

  if ! command -v curl >/dev/null 2>&1; then
    info "$(T "Installing curl..." "Instalando curl...")"
    apt-get update -qq && apt-get install -y -qq curl ca-certificates \
      || { err "$(T "could not install curl" "não consegui instalar curl")"; return 1; }
  fi

  if ! command -v docker >/dev/null 2>&1; then
    run_spin "$(T "Installing Docker (get.docker.com)" "Instalando Docker (get.docker.com)")" /tmp/mt-docker-install.log \
      bash -c 'set -euo pipefail; f="$(mktemp /tmp/get-docker.XXXXXX.sh)"; trap "rm -f \"\$f\"" EXIT; curl -fsSL --retry 3 --connect-timeout 10 https://get.docker.com -o "$f"; test -s "$f"; sh -n "$f"; DEBIAN_FRONTEND=noninteractive sh "$f"' || return 1
  fi
  command -v systemctl >/dev/null 2>&1 && systemctl enable --now docker >/dev/null 2>&1
  docker compose version >/dev/null 2>&1 || { err "$(T "Docker Compose v2 not found" "Docker Compose v2 não encontrado")"; return 1; }
  docker info >/dev/null 2>&1 || { err "$(T "Docker daemon is not running: systemctl start docker" "Docker daemon não está rodando: systemctl start docker")"; return 1; }
  ok "$(T "Docker OK (enabled at boot)" "Docker OK (habilitado no boot)")"

  mkdir -p "$APP_DIR"
  local free_gb
  # --output=avail avoids the wrapped-line problem of plain "df" with long device names
  free_gb="$(df -BG --output=avail "$APP_DIR" 2>/dev/null | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}')"
  if [[ -z "$free_gb" || "$free_gb" == "0" ]]; then
    warn "$(T "could not measure free disk space; continuing" "não foi possível medir o espaço livre; seguindo")"
  elif (( free_gb < 10 )); then
    err "$(T "not enough space in $APP_DIR: ${free_gb}GB free (minimum 10GB)" "espaço insuficiente em $APP_DIR: ${free_gb}GB livres (mínimo 10GB)")"; return 1
  else
    ok "$(T "Disk space: ${free_gb}GB free" "Espaço em disco: ${free_gb}GB livres")"
  fi

  info "$(T "Generating files in $APP_DIR" "Gerando arquivos em $APP_DIR")"
  gerar_arquivos || { err "$(T "failed to generate files" "falha ao gerar arquivos")"; return 1; }
  salvar_idioma

  info "$(T "Configuring the host (swap, limits, .env, cron)..." "Configurando host (swap, limites, .env, cron)...")"
  # Run from a stable cwd: if the shell's current directory was deleted (common
  # when the script is run from a temp/clone path that vanishes), bash prints
  # "getcwd: cannot access parent directories" on every child. Harmless but noisy.
  # Roda a partir de um cwd estável: se o diretório atual do shell foi apagado
  # (comum ao rodar o script de um path temporário/clone que some), o bash
  # imprime "getcwd: cannot access parent directories" em todo filho. Inofensivo, mas barulhento.
  ( cd "$APP_DIR" && bash "$APP_DIR/scripts/setup-host.sh" ) 2>&1 | sed 's/^/    /'
  if [[ "${PIPESTATUS[0]}" -ne 0 ]]; then err "$(T "setup-host failed" "setup-host falhou")"; return 1; fi
  echo
  escolher_tz
  echo
  escolher_wine
  # Wine 10 is recommended; Wine 11 builds, but the official installer may fail on it
  if [[ "$(env_get WINE_VERSION)" == 11.* ]]; then
    warn "$(T "With Wine 11 the official MetaQuotes installer may fail. If it does, run option 1 again and choose Wine 10." "Com o Wine 11 o instalador oficial da MetaQuotes pode falhar. Se falhar, rode a opção 1 de novo e escolha o Wine 10.")"
  fi
  instalar_atalho

  echo
  cd "$APP_DIR" || return 1
  if ! run_spin "$(T "Building the Docker image (5–15 min the first time)" "Construindo imagem Docker (5–15 min na 1ª vez)")" "$APP_DIR/data/logs/host-build.log" \
    bash -c "cd \"$APP_DIR\" && timeout 1800 env -u TZ docker compose --progress plain -f \"$COMPOSE_FILE\" build"; then
    # otherwise .env keeps 11.x and every "base" run repeats the same failing build
    if [[ "$(env_get WINE_VERSION)" == 11.* ]]; then
      warn "$(T "Wine 11 build failed. Reverting to Wine 10..." "Build do Wine 11 falhou. Revertendo para Wine 10...")"
      env_set WINE_VERSION "10.0.0.0~jammy-1"
      env_set WINE_BRANCH "stable"
      run_spin "$(T "Building the Docker image (5–15 min the first time)" "Construindo imagem Docker (5–15 min na 1ª vez)")" "$APP_DIR/data/logs/host-build.log" \
        bash -c "cd \"$APP_DIR\" && timeout 1800 env -u TZ docker compose --progress plain -f \"$COMPOSE_FILE\" build" || return 1
    else
      return 1
    fi
  fi
  if ! dc up -d >"$APP_DIR/data/logs/host-up.log" 2>&1; then
    err "$(T "docker compose up failed:" "docker compose up falhou:")"
    tail -n 10 "$APP_DIR/data/logs/host-up.log" | sed 's/^/      /' >&2
    return 1
  fi

  if wait_healthy; then
    printf '\r\033[K'; ok "$(T "Container healthy" "Container saudável")"
  else
    printf '\r\033[K'; warn "$(T "Healthcheck did not become healthy in time. See: mt-menu → 4 (Status & maintenance)" "Healthcheck não ficou saudável no prazo. Veja: mt-menu → 4 (Status e manutenção)")"
  fi

  if [[ "$(env_get WARP_ENABLED)" != "true" ]]; then
    echo
    if confirm "$(T "Install Cloudflare WARP now? Useful if your VPS IP is blocked by MetaQuotes." "Deseja instalar o Cloudflare WARP agora? Útil se o IP da sua VPS tiver bloqueios de rede.")"; then
      if iniciar_warp; then
        ok "$(T "WARP ready. It will be used to download installers." "WARP pronto. Será usado para baixar instaladores.")"
      fi
    fi
  fi

  echo
  ok "${C_BOLD}$(T "Base installation finished" "Instalação base concluída")${C_RESET}"
  echo
  # Clear and show only access info so the user can copy without scrolling through logs.
  # Limpa e mostra só o acesso para o usuário copiar sem rolar logs.
  mostrar_acesso_limpo
  echo
  echo "  ${C_BOLD}$(T "Next step:" "Próximo passo:")${C_RESET} $(T "option 2 (install MT4/MT5), then option 3 (bots)." "opção 2 (instalar MT4/MT5), depois opção 3 (robôs).")"
  echo "  ${C_DIM}$(T "Shortcut to come back to this menu: sudo mt-menu" "Atalho para voltar a este menu: sudo mt-menu")${C_RESET}"
}

# -----------------------------------------------------------------------------
# Step 2 — Install MT4 + MT5 / Etapa 2 — Instalar MT4 + MT5
# -----------------------------------------------------------------------------
instalar_terminal() { # instalar_terminal mt4|mt5 [--keep-stopped]
  local id="$1" keep_stopped=0 args=() rc=0 log="$APP_DIR/data/logs/host-install-$1.log"
  shift || true
  [[ "${1:-}" == "--keep-stopped" ]] && keep_stopped=1

  # MT4 with a win32 prefix can't run the 64-bit installer ("Bad EXE format").
  # If MT4 isn't installed yet, migrate to win64 and recreate the prefix.
  if [[ "$id" == "mt4" && ! -s "$APP_DIR/data/prefix-mt4/.mt_exe_path" ]]; then
    local migrou=0
    if [[ "$(env_get MT4_ARCH)" != "win64" ]]; then env_set MT4_ARCH win64; migrou=1; fi
    if grep -qs '^#arch=win32' "$APP_DIR/data/prefix-mt4/system.reg"; then
      warn "$(T "Old MT4 prefix is win32; recreating it as win64..." "Prefixo antigo do MT4 é win32; recriando como win64...")"
      dc exec -T mt mt-sv stop mt4 >/dev/null 2>&1 || true
      find "$APP_DIR/data/prefix-mt4" -mindepth 1 -delete 2>/dev/null
      migrou=1
    fi
    if (( migrou )); then
      dc up -d --force-recreate >/dev/null 2>&1
      wait_supervisor || { err "$(T "container did not come back" "container não voltou")"; return 1; }
    fi
  fi

  if [[ -s "$APP_DIR/data/prefix-$id/.mt_exe_path" ]]; then
    warn "$(T "${id^^} is already installed." "${id^^} já está instalado.")"
    if confirm "$(T "Reinstall (--force)?" "Reinstalar (--force)?")"; then args+=(--force); else return 0; fi
  fi

  # Prefer a local installer from data/installers/ (e.g. a broker's); otherwise the
  # official MetaQuotes download is used (mt4oldsetup.exe for MT4).
  local local_inst="" cand
  for cand in "$APP_DIR/data/installers/${id}setup.exe" \
              "$APP_DIR/data/installers/${id}.exe" \
              "$APP_DIR/data/installers/"*${id}*.exe; do
    [[ -f "$cand" ]] || continue
    [[ "$(head -c2 "$cand" 2>/dev/null)" == "MZ" ]] || { warn "$(T "ignoring non-PE file: $cand" "ignorando arquivo não-PE: $cand")"; continue; }
    local_inst="$cand"
    break
  done
  if [[ -z "$local_inst" && "$(env_get WARP_ENABLED)" == "true" ]]; then
    if download_via_warp "$(url_instalador "$id")" "$APP_DIR/data/installers/${id}setup.exe"; then
      local_inst="$APP_DIR/data/installers/${id}setup.exe"
    else
      warn "$(T "Download via WARP failed." "Download via WARP falhou.")"
      env_set WARP_ENABLED false
      confirm "$(T "Try without WARP?" "Tentar sem WARP?")" || return 1
    fi
  fi
  if [[ -n "$local_inst" ]]; then
    info "$(T "Using local installer: $local_inst" "Usando instalador local: $local_inst")"
    # Path inside the container (volume mount is read-only)
    args+=(--installer "/home/mt/installers/$(basename "$local_inst")")
  fi

  echo
  info "$(T "Installing ${id^^} — takes 10 to 30 min. Watch it through noVNC (SSH tunnel shown just above)." "Instalando ${id^^} — leva de 10 a 30 min. Acompanhe pelo noVNC (túnel SSH mostrado logo acima).")"
  if [[ "$(env_get WARP_ENABLED)" == "true" ]]; then
    warp_full_ativo || mostrar_instrucoes_proxy_gui
  fi
  dc exec -T mt mt-sv stop "$id" >/dev/null 2>&1 || true
  sleep 2

  run_spin "$(T "Installing ${id^^}" "Instalando ${id^^}")" "$log" \
    dc exec -T mt mt-install "$id" ${args[@]+"${args[@]}"} || rc=$?

  # If interrupted/failed, kill any orphaned mt-install still holding the lock inside the container
  if (( rc != 0 )); then
    dc exec -T mt bash -c 'f=/tmp/mt-install.running; if [[ -f "$f" ]]; then kill "$(cat "$f")" 2>/dev/null || true; rm -f "$f"; fi' >/dev/null 2>&1 || true
  fi

  if (( rc != 0 )) && [[ ! -s "$APP_DIR/data/prefix-$id/.mt_exe_path" ]] \
     && [[ -z "$local_inst" && "$(env_get WARP_ENABLED)" != "true" ]] \
     && grep -qiE 'download (failed|falhou)' "$log" 2>/dev/null; then
    warn "$(T "The download failed. This usually means the MetaQuotes server is blocking your IP." "O download falhou. Isso geralmente indica bloqueio de IP pelo servidor da MetaQuotes.")"
    if confirm "$(T "Enable WARP and try again?" "Deseja ativar o WARP e tentar novamente?")"; then
      if iniciar_warp && download_via_warp "$(url_instalador "$id")" "$APP_DIR/data/installers/${id}setup.exe"; then
        args+=(--installer "/home/mt/installers/${id}setup.exe")
        rc=0
        run_spin "$(T "Installing ${id^^} (via WARP)" "Instalando ${id^^} (via WARP)")" "$log" \
          dc exec -T mt mt-install "$id" ${args[@]+"${args[@]}"} || rc=$?
        if (( rc != 0 )); then
          dc exec -T mt bash -c 'f=/tmp/mt-install.running; [[ -f "$f" ]] && { kill "$(cat "$f")" 2>/dev/null || true; rm -f "$f"; }' >/dev/null 2>&1 || true
        fi
      else
        env_set WARP_ENABLED false
      fi
    fi
  fi

  # Only start the terminal if installation produced the marker (and caller did not ask to keep stopped)
  if [[ -s "$APP_DIR/data/prefix-$id/.mt_exe_path" ]]; then
    if [[ "$(env_get WARP_ENABLED)" == "true" ]] && ! warp_full_ativo; then
      _wine_proxy_set 1 "$id" || true
    fi
    if (( keep_stopped == 0 )); then
      dc exec -T mt mt-sv start "$id" >/dev/null 2>&1 || true
    fi
    if (( rc == 0 )); then
      ok "$(T "${id^^} installed and starting" "${id^^} instalado e iniciando")"
    else
      warn "$(T "${id^^} finished with errors but marker exists; check logs" "${id^^} terminou com erros mas o marcador existe; veja os logs")"
    fi
  else
    (( rc )) || rc=1
    err "$(T "${id^^} failed. Detailed log: $APP_DIR/data/logs/setup-$id.log" "${id^^} falhou. Log detalhado: $APP_DIR/data/logs/setup-$id.log")"
  fi
  return "$rc"
}

# Removes a terminal: stops the program, kills the prefix's wineserver and deletes the
# whole prefix (terminal, account, EAs, Wine dependencies). Reinstalling redoes everything.
remover_terminal() { # remover_terminal mt4|mt5
  local id="$1" dir="$APP_DIR/data/prefix-$1"
  if container_running; then
    dc exec -T mt mt-sv stop "$id" >/dev/null 2>&1 || true
    dc exec -T -e WINEPREFIX="/home/mt/prefix/$id" mt wineserver -k >/dev/null 2>&1 || true
    sleep 2
  fi
  find "$dir" -mindepth 1 -delete 2>/dev/null
  if [[ -z "$(ls -A "$dir" 2>/dev/null)" ]]; then
    ok "$(T "${id^^} removed" "${id^^} removido")"
  else
    err "$(T "could not delete everything in $dir" "não consegui apagar tudo em $dir")"
    return 1
  fi
}

# Installed terminals (default and extra): mt4, mt5, mt5b, ...
terminais_instalados() {
  local p
  while IFS= read -r p; do
    [[ -s "$p/.mt_exe_path" ]] && printf '%s\n' "${p##*/prefix-}"
  done < <(find "$APP_DIR/data" -maxdepth 1 -type d -name 'prefix-*' 2>/dev/null | sort)
}

# selecionar_terminais "question" id...  → fills SELECIONADOS; returns 1 if nothing chosen
SELECIONADOS=()
selecionar_terminais() {
  local pergunta="$1" resp tok i=1 id def=""
  shift
  local -a ids=("$@") toks=()
  SELECIONADOS=()
  echo
  echo "  ${C_BOLD}${pergunta}${C_RESET}"
  for id in "${ids[@]}"; do echo "    $i) ${id}"; i=$((i + 1)); done
  if ((${#ids[@]} > 1)); then echo "    A) $(T "All" "Todos")"; else def=1; fi
  echo "    0) $(T "Cancel" "Cancelar")"
  read -rp "  $(T "Numbers separated by comma" "Números separados por vírgula")${def:+ (Enter=$def)}: " resp || return 1
  resp="${resp:-$def}"
  resp="${resp,,}"
  if [[ "$resp" == "a" ]]; then SELECIONADOS=("${ids[@]}"); return 0; fi
  IFS=', ' read -ra toks <<< "$resp"
  for tok in ${toks[@]+"${toks[@]}"}; do
    [[ -z "$tok" ]] && continue
    [[ "$tok" == "0" ]] && { SELECIONADOS=(); return 1; }
    if [[ ! "$tok" =~ ^[1-9][0-9]?$ ]] || (( tok > ${#ids[@]} )); then
      warn "$(T "invalid option: $tok" "opção inválida: $tok")"; SELECIONADOS=(); return 1
    fi
    id="${ids[tok-1]}"
    [[ " ${SELECIONADOS[*]-} " == *" $id "* ]] || SELECIONADOS+=("$id")
  done
  ((${#SELECIONADOS[@]} > 0))
}

adicionar_terminal() {
  local tipo id
  echo
  echo "  ${C_BOLD}$(T "Extra terminal of which type?" "Terminal extra de qual tipo?")${C_RESET} ${C_DIM}($(T "copied from the default one, which must be installed" "copiado do terminal padrão, que precisa estar instalado"))${C_RESET}"
  echo "    1) MT4"
  echo "    2) MT5"
  echo "    0) $(T "Back" "Voltar")"
  read -rp "  $(T "Option" "Opção") [0-2]: " tipo || true
  case "${tipo:-}" in
    1) tipo=mt4 ;;
    2) tipo=mt5 ;;
    *) return 0 ;;
  esac
  read -rp "  $(T "Optional id, e.g. ${tipo}b (Enter=auto)" "Id opcional, ex.: ${tipo}b (Enter=auto)"): " id || true
  ensure_terminal_scripts
  bash "$APP_DIR/scripts/terminal-add.sh" "$tipo" ${id:+"$id"}
}

desinstalar_terminais() {
  local id p
  local -a existentes=()
  # default terminals only if they hold data; extra ones even if half-created
  while IFS= read -r p; do
    id="${p##*/prefix-}"
    if [[ ( "$id" == "mt4" || "$id" == "mt5" ) && -z "$(ls -A "$p" 2>/dev/null)" ]]; then continue; fi
    existentes+=("$id")
  done < <(find "$APP_DIR/data" -maxdepth 1 -type d -name 'prefix-*' 2>/dev/null | sort)
  ((${#existentes[@]} > 0)) || { info "$(T "no terminal to remove" "nenhum terminal para remover")"; return 0; }

  selecionar_terminais "$(T "Which terminal to remove?" "Qual terminal remover?")" "${existentes[@]}" \
    || { info "$(T "cancelled" "cancelado")"; return 0; }

  echo
  warn "$(T "This will DELETE ${SELECIONADOS[*]}: the terminal, the logged-in account, EAs/indicators and" "Vai APAGAR ${SELECIONADOS[*]}: o terminal, a conta logada, os EAs/indicadores e as")"
  warn "$(T "settings. Files in $ROBOS_DIR and your backups are NOT affected." "configurações. Os arquivos em $ROBOS_DIR e os backups NÃO são afetados.")"
  confirm "$(T "Confirm removing ${SELECIONADOS[*]}?" "Confirmar a remoção de ${SELECIONADOS[*]}?")" || { info "$(T "cancelled" "cancelado")"; return 0; }

  ensure_terminal_scripts
  for id in "${SELECIONADOS[@]}"; do
    case "$id" in
      mt4|mt5) remover_terminal "$id" ;;
      *)       bash "$APP_DIR/scripts/terminal-remove.sh" "$id" ;;
    esac
  done
}

etapa_instalar_terminais() {
  title "$(T "2 · MT4 / MT5 terminals" "2 · Terminais MT4 / MT5")"
  require_root
  need_base || return 1

  # the container runs as uid 1000; wrong ownership in data/ causes a restart loop
  garantir_dono "$APP_DIR/data"
  chmod 700 "$APP_DIR/data/prefix-mt4" "$APP_DIR/data/prefix-mt5" 2>/dev/null

  local acao
  echo "  ${C_BOLD}$(T "What would you like to do?" "O que deseja fazer?")${C_RESET}"
  echo "    1) $(T "Install MT4 / MT5 (default)" "Instalar MT4 / MT5 (padrão)")"
  echo "    2) $(T "Add an extra terminal (multi)" "Adicionar terminal extra (multi)")"
  echo "    3) $(T "Remove terminal" "Remover terminal")"
  echo "    4) $(T "List terminals" "Listar terminais")"
  echo "    0) $(T "Back" "Voltar")"
  read -rp "  $(T "Option" "Opção") [0-4] (Enter=1): " acao || true
  case "${acao:-1}" in
    1) ;;
    2)
      container_running || dc up -d >/dev/null 2>&1
      wait_supervisor || { err "$(T "supervisord did not respond; check the logs (menu 4)" "supervisord não respondeu; veja os logs (menu 4)")"; return 1; }
      adicionar_terminal; return $? ;;
    3) desinstalar_terminais; return $? ;;
    4) ensure_terminal_scripts; echo; bash "$APP_DIR/scripts/terminal-list.sh"; return $? ;;
    *) return 0 ;;
  esac
  echo

  if ! container_running; then
    info "$(T "Container stopped — starting..." "Container parado — iniciando...")"
    dc up -d >/dev/null 2>&1
  fi
  info "$(T "Waiting for internal services..." "Aguardando serviços internos...")"
  wait_supervisor || { err "$(T "supervisord did not respond; check the logs (menu 4)" "supervisord não respondeu; veja os logs (menu 4)")"; return 1; }

  # Show access details BEFORE the long install so the user can open the SSH
  # tunnel and watch noVNC without interrupting the guided flow (or any install).
  # Mostra o acesso ANTES da instalação longa para o usuário abrir o túnel SSH
  # e acompanhar pelo noVNC sem interromper a instalação guiada (ou qualquer instalação).
  local SHOW_PASSWORD="$SHOW_PASSWORD"
  perguntar_senha
  clear 2>/dev/null || true
  echo
  info "$(T "Open the SSH tunnel NOW if you want to watch the installer through noVNC. The install continues here; you do not need option 7." "Abra o túnel SSH AGORA se quiser acompanhar o instalador pelo noVNC. A instalação continua aqui; não precisa da opção 7.")"
  echo
  mostrar_acesso
  aguardar_copia "$(T "Copy the tunnel command above (mouse select). Ctrl+C here does nothing — ENTER when ready to install." "Copie o comando do túnel acima (selecione com o mouse). Ctrl+C aqui não faz nada — ENTER quando estiver pronto para instalar.")"

  echo
  echo "  ${C_BOLD}$(T "Which terminal to install?" "Qual terminal instalar?")${C_RESET} ${C_DIM}($(T "local installer in data/installers/ preferred; else MetaQuotes" "preferência: instalador local em data/installers/; senão MetaQuotes"))${C_RESET}"
  echo "    1) MT4"
  echo "    2) MT5"
  echo "    3) $(T "Both (MT4 first, then MT5 — MT4 kept stopped during MT5 to save RAM)" "Ambos (MT4 primeiro, depois MT5 — MT4 fica parado durante o MT5 para economizar RAM)")"
  echo "    0) $(T "Back" "Voltar")"
  local escolha
  read -rp "  $(T "Option" "Opção") [0-3]: " escolha || true
  case "${escolha:-}" in
    1) instalar_terminal mt4 ;;
    2) instalar_terminal mt5 ;;
    3)
      # Keep MT4 stopped while installing MT5 to avoid OOM on 1 GB VPS
      if ! instalar_terminal mt4 --keep-stopped; then
        err "$(T "MT4 installation failed; MT5 was NOT installed. Fix MT4 and run option 3 again (or option 2 for MT5 only)." "A instalação do MT4 falhou; o MT5 NÃO foi instalado. Corrija o MT4 e rode a opção 3 de novo (ou a 2 só para o MT5).")"
        [[ -s "$APP_DIR/data/prefix-mt4/.mt_exe_path" ]] && dc exec -T mt mt-sv start mt4 >/dev/null 2>&1
        return 1
      fi
      echo
      info "$(T "MT4 left stopped; waiting 20s then installing MT5..." "MT4 deixado parado; aguardando 20s e instalando MT5...")"
      sleep 20
      local rc5=0 t
      instalar_terminal mt5 --keep-stopped || rc5=$?
      echo
      info "$(T "Starting the installed terminals..." "Iniciando os terminais instalados...")"
      for t in mt4 mt5; do
        [[ -s "$APP_DIR/data/prefix-$t/.mt_exe_path" ]] && dc exec -T mt mt-sv start "$t" >/dev/null 2>&1
      done
      if (( rc5 )); then err "$(T "MT5 installation failed." "A instalação do MT5 falhou.")"; return "$rc5"; fi
      ok "$(T "MT4 and MT5 started" "MT4 e MT5 iniciados")"
      ;;
    0) return 0 ;;
    *) warn "$(T "invalid option" "opção inválida")" ;;
  esac
}

# -----------------------------------------------------------------------------
# Step 3 — Bots / Indicators / Etapa 3 — Robôs / Indicadores
# -----------------------------------------------------------------------------
# The terminal's MQL folder ON THE HOST. Since the terminal runs with /portable, its
# data lives next to terminal.exe — we use the marker's path, not "the first MQL4 that
# find returns" (which could be the AppData folder, ignored in portable mode).
mql_dest() { # mql_dest mt4|mt5 Experts|Indicators|Presets
  local id="$1" kind="$2" host_prefix marker exe_c exe_h dir mql
  host_prefix="$APP_DIR/data/prefix-$id"
  marker="$host_prefix/.mt_exe_path"
  [[ -s "$marker" ]] || return 1
  exe_c="$(<"$marker")"
  exe_c="${exe_c//\\//}"                 # backslashes -> slashes
  exe_c="${exe_c#[A-Za-z]:}"              # drop a leading drive letter (Z:)
  exe_h="${exe_c/#"/home/mt/prefix/$id"/$host_prefix}"
  [[ -f "$exe_h" ]] || return 1
  dir="$(dirname "$exe_h")"
  if [[ "$id" == mt4* ]]; then mql="MQL4"; else mql="MQL5"; fi
  mkdir -p "$dir/$mql/$kind"
  chown 1000:1000 "$dir/$mql" "$dir/$mql/$kind" 2>/dev/null || true
  printf '%s' "$dir/$mql/$kind"
}

# Folder structure where you drop the files; menu option 3 reads from here.
criar_estrutura_robos() {
  mkdir -p "$ROBOS_DIR"/{MT4,MT5}/{Experts,Indicators} "$ROBOS_DIR/sets" "$BACKUP_DIR" 2>/dev/null || true
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    chown -R "$SUDO_USER:" "$ROBOS_DIR" 2>/dev/null || true
    chown "$SUDO_USER:" "$BACKUP_DIR" 2>/dev/null || true
  fi
}

limpar_terminal() {
  local id
  local -a instalados=()
  mapfile -t instalados < <(terminais_instalados)
  ((${#instalados[@]} > 0)) || { err "$(T "no terminal installed (option 2)." "nenhum terminal instalado (opção 2).")"; return 1; }
  selecionar_terminais "$(T "Clean which terminal?" "Limpar qual terminal?")" "${instalados[@]}" \
    || { info "$(T "cancelled" "cancelado")"; return 0; }
  ensure_terminal_scripts
  for id in "${SELECIONADOS[@]}"; do
    echo
    echo "  ${C_BOLD}== $id ==${C_RESET}"
    bash "$APP_DIR/scripts/terminal-clean.sh" "$id" || true
  done
}

etapa_instalar_robos() {
  title "$(T "3 · Bots, Indicators and Sets" "3 · Robôs, Indicadores e Sets")"
  require_root
  need_base || return 1
  criar_estrutura_robos

  local acao
  echo "    1) $(T "Send bots / indicators / sets to a terminal" "Enviar robôs / indicadores / sets para um terminal")"
  echo "    2) $(T "Clean bots / indicators / sets from a terminal" "Limpar robôs / indicadores / sets de um terminal")"
  echo "    0) $(T "Back" "Voltar")"
  read -rp "  $(T "Option" "Opção") [0-2] (Enter=1): " acao || true
  echo
  case "${acao:-1}" in
    1) ;;
    2) limpar_terminal; return $? ;;
    *) return 0 ;;
  esac

  echo "  $(T "Put the files in the right folder, then run this option:" "Coloque os arquivos na pasta certa e depois rode esta opção:")"
  echo
  echo "    ${C_CYAN}$ROBOS_DIR/MT4/Experts${C_RESET}       ${C_DIM}$(T "MT4 bots (.ex4)" "robôs do MT4 (.ex4)")${C_RESET}"
  echo "    ${C_CYAN}$ROBOS_DIR/MT4/Indicators${C_RESET}    ${C_DIM}$(T "MT4 indicators (.ex4)" "indicadores do MT4 (.ex4)")${C_RESET}"
  echo "    ${C_CYAN}$ROBOS_DIR/MT5/Experts${C_RESET}       ${C_DIM}$(T "MT5 bots (.ex5)" "robôs do MT5 (.ex5)")${C_RESET}"
  echo "    ${C_CYAN}$ROBOS_DIR/MT5/Indicators${C_RESET}    ${C_DIM}$(T "MT5 indicators (.ex5)" "indicadores do MT5 (.ex5)")${C_RESET}"
  echo "    ${C_CYAN}$ROBOS_DIR/sets${C_RESET}              ${C_DIM}$(T ".set files (MT4 and MT5 in the same folder)" "arquivos .set (MT4 e MT5 na mesma pasta)")${C_RESET}"
  echo
  avisar_porta_ssh
  echo "  ${C_DIM}$(T "From your PC:" "Do seu PC:") scp -P $SSH_PORT MyBot.ex5 root@$(server_ip):$ROBOS_DIR/MT5/Experts/${C_RESET}"
  echo

  local f
  # warnings: file in the wrong place
  while IFS= read -r -d '' f; do
    warn "$(T "ignored (MT5 extension in the MT4 folder)" "ignorado (extensão do MT5 na pasta do MT4)"): ${f#"$ROBOS_DIR"/}"
  done < <(find "$ROBOS_DIR/MT4" -maxdepth 2 -type f \( -iname '*.ex5' -o -iname '*.mq5' \) -print0 2>/dev/null)
  while IFS= read -r -d '' f; do
    warn "$(T "ignored (MT4 extension in the MT5 folder)" "ignorado (extensão do MT4 na pasta do MT5)"): ${f#"$ROBOS_DIR"/}"
  done < <(find "$ROBOS_DIR/MT5" -maxdepth 2 -type f \( -iname '*.ex4' -o -iname '*.mq4' \) -print0 2>/dev/null)
  while IFS= read -r -d '' f; do
    warn "$(T "loose in the root (move it to MT4/ or MT5/)" "solto na raiz (mova para MT4/ ou MT5/)"): $(basename "$f")"
  done < <(find "$ROBOS_DIR" -maxdepth 1 -type f \( -iname '*.ex4' -o -iname '*.ex5' -o -iname '*.mq4' -o -iname '*.mq5' \) -print0 2>/dev/null)

  local id tipo kind src destino base alvo
  local -a pats files sets=() instalados=() alvos=() mudaram=()
  local total=0 novos=0 iguais=0 falhas=0 ignorados=0

  total="$( { find "$ROBOS_DIR/MT4/Experts" "$ROBOS_DIR/MT4/Indicators" -maxdepth 1 -type f \( -iname '*.ex4' -o -iname '*.mq4' \) -print
              find "$ROBOS_DIR/MT5/Experts" "$ROBOS_DIR/MT5/Indicators" -maxdepth 1 -type f \( -iname '*.ex5' -o -iname '*.mq5' \) -print
              find "$ROBOS_DIR/sets" -maxdepth 1 -type f -iname '*.set' -print; } 2>/dev/null | wc -l)"
  if (( total == 0 )); then
    warn "$(T "No files found in the folders above." "Nenhum arquivo encontrado nas pastas acima.")"
    return 0
  fi

  mapfile -t instalados < <(terminais_instalados)
  ((${#instalados[@]} > 0)) || { err "$(T "$total file(s) waiting, but no terminal is installed (option 2)." "$total arquivo(s) aguardando, mas nenhum terminal está instalado (opção 2).")"; return 1; }
  selecionar_terminais "$(T "Send the files to which terminal(s)?" "Transferir os arquivos para qual(is) terminal(is)?")" "${instalados[@]}" \
    || { info "$(T "cancelled; nothing was copied" "cancelado; nada foi copiado")"; return 0; }
  alvos=("${SELECIONADOS[@]}")
  echo

  # MT4/ files only go to mt4* terminals, MT5/ files only to mt5* terminals
  for tipo in mt4 mt5; do
    if [[ "$tipo" == "mt4" ]]; then
      pats=(\( -iname '*.ex4' -o -iname '*.mq4' \))
    else
      pats=(\( -iname '*.ex5' -o -iname '*.mq5' \))
    fi
    for kind in Experts Indicators; do
      src="$ROBOS_DIR/${tipo^^}/$kind"
      files=()
      while IFS= read -r -d '' f; do files+=("$f"); done \
        < <(find "$src" -maxdepth 1 -type f "${pats[@]}" -print0 2>/dev/null | sort -z)
      ((${#files[@]} > 0)) || continue

      if [[ " ${alvos[*]}" != *" $tipo"* ]]; then
        warn "$(T "${tipo^^}/$kind: ${#files[@]} file(s) not sent (no ${tipo^^} terminal selected)" "${tipo^^}/$kind: ${#files[@]} arquivo(s) não enviado(s) (nenhum terminal ${tipo^^} selecionado)")"
        ignorados=$((ignorados + ${#files[@]}))
        continue
      fi
      for id in "${alvos[@]}"; do
        [[ "$id" == "$tipo"* ]] || continue
        destino="$(mql_dest "$id" "$kind" || true)"
        if [[ -z "$destino" ]]; then
          err "$(T "$id: terminal folder not found" "$id: pasta do terminal não encontrada")"
          falhas=$((falhas + ${#files[@]}))
          continue
        fi
        for f in "${files[@]}"; do
          base="$(basename "$f")"
          if [[ -f "$destino/$base" ]] && cmp -s "$f" "$destino/$base"; then
            iguais=$((iguais + 1))
          elif cp -f "$f" "$destino/$base"; then
            chown 1000:1000 "$destino/$base"; chmod 644 "$destino/$base"
            ok "$base ${S_ARR} $id/$kind"
            novos=$((novos + 1))
            mudaram+=("$id")
          else
            err "$(T "failed to copy $base" "falha ao copiar $base")"
            falhas=$((falhas + 1))
          fi
        done
      done
    done
  done

  # ---- Sets (.set): one folder for MT4 and MT5 ----
  # One terminal selected: all sets go to it. More than one: ask for each set.
  while IFS= read -r -d '' f; do sets+=("$f"); done \
    < <(find "$ROBOS_DIR/sets" -maxdepth 1 -type f -iname '*.set' -print0 2>/dev/null | sort -z)
  for f in ${sets[@]+"${sets[@]}"}; do
    base="$(basename "$f")"
    if ((${#alvos[@]} == 1)); then
      SELECIONADOS=("${alvos[@]}")
    elif ! selecionar_terminais "$(T "Set $base goes to:" "O set $base vai para:")" "${alvos[@]}"; then
      info "$(T "left in sets/" "deixado em sets/"): $base"
      ignorados=$((ignorados + 1))
      continue
    fi
    for alvo in "${SELECIONADOS[@]}"; do
      destino="$(mql_dest "$alvo" Presets || true)"
      if [[ -z "$destino" ]]; then
        err "$(T "$alvo: terminal folder not found" "$alvo: pasta do terminal não encontrada")"
        falhas=$((falhas + 1))
      elif [[ -f "$destino/$base" ]] && cmp -s "$f" "$destino/$base"; then
        iguais=$((iguais + 1))
      elif cp -f "$f" "$destino/$base"; then
        chown 1000:1000 "$destino/$base"; chmod 644 "$destino/$base"
        ok "$base ${S_ARR} $alvo/Presets"
        novos=$((novos + 1))
        mudaram+=("$alvo")
      else
        err "$(T "failed to copy $base" "falha ao copiar $base")"
        falhas=$((falhas + 1))
      fi
    done
  done

  echo
  info "$(T "Copies: $novos new/updated, $iguais already identical, $falhas failed; $ignorados file(s) not sent." "Cópias: $novos nova(s)/atualizada(s), $iguais já estavam iguais, $falhas falha(s); $ignorados arquivo(s) não enviado(s).")"
  if (( novos > 0 )); then
    mapfile -t mudaram < <(printf '%s\n' "${mudaram[@]}" | sort -u)
    if container_running && confirm "$(T "Restart ${mudaram[*]} so the Navigator picks up the new files?" "Reiniciar ${mudaram[*]} para o Navigator reconhecer os novos arquivos?")"; then
      for id in "${mudaram[@]}"; do
        dc exec -T mt mt-sv restart "$id" >/dev/null 2>&1 || warn "$(T "$id: restart failed" "$id: falha ao reiniciar")"
      done
      ok "$(T "Restart requested: ${mudaram[*]}" "Reinício solicitado: ${mudaram[*]}")"
    fi
    echo
    echo "  ${C_DIM}$(T "In MetaTrader: Navigator → Expert Advisors / Indicators (or right click → Refresh)." "No MetaTrader: Navigator → Expert Advisors / Indicators (ou botão direito → Atualizar).")${C_RESET}"
    echo "  ${C_DIM}$(T "Remember to enable \"Algo Trading\" / \"Allow automated trading\" in the terminal." "Lembre de ativar \"Algo Trading\" / \"Permitir negociação automatizada\" no terminal.")${C_RESET}"
  fi
}

# -----------------------------------------------------------------------------
# Step 4 — Status / Diagnostics / Etapa 4 — Status / Diagnóstico
# -----------------------------------------------------------------------------
explicar_mt_parado() {
  local cn st rc net
  cn="$(container_name)"
  st="$(docker inspect -f '{{.State.Status}}' "$cn" 2>/dev/null || echo missing)"
  rc="$(docker inspect -f '{{.RestartCount}}' "$cn" 2>/dev/null || echo '?')"
  net="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$cn" 2>/dev/null || echo '?')"
  echo "  mt: status=$st restarts=$rc network=$net"
  if warp_full_ativo; then
    local gw_st gw_rc
    gw_st="$(docker inspect -f '{{.State.Status}}' mt-warp-gw 2>/dev/null || echo missing)"
    gw_rc="$(docker inspect -f '{{.RestartCount}}' mt-warp-gw 2>/dev/null || echo '?')"
    echo "  warpgw: status=$gw_st restarts=$gw_rc"
    if [[ "$gw_st" != "running" || "$gw_rc" != "0" ]]; then
      err "$(T "The WARP gateway is not stable — the MT container cannot share its network." "O gateway WARP não está estável — o container MT não consegue compartilhar a rede.")"
      echo "  $(T "Check:" "Veja:") docker logs --tail 40 mt-warp-gw"
      echo "  $(T "Revert with:" "Reverta com:") sudo mt-menu → 4 → WARP → 6"
    fi
  fi
}

status_resumo() {
  # Compact status block used by the unified Status & Maintenance menu
  local cn; cn="$(container_name)"
  painel
  echo
  if container_running; then
    echo "  ${C_BOLD}$(T "Services" "Serviços")${C_RESET}"
    dc exec -T mt mt-sv status 2>/dev/null | sed 's/^/    /' || warn "  $(T "could not query supervisord" "não foi possível consultar o supervisord")"
    echo
    docker stats --no-stream --format '  CPU {{.CPUPerc}}   RAM {{.MemUsage}} ({{.MemPerc}})   PIDs {{.PIDs}}' "$cn" 2>/dev/null || true
    free -m | awk 'NR==1||/Mem|Swap/' | sed 's/^/  /'
    df -h --output=used,size,pcent "$APP_DIR" 2>/dev/null | awk -v d="$(T "Disk:" "Disco:")" -v u="$(T "used of" "usados de")" 'NR==2{printf "  %s %s %s %s (%s)\n", d, $1, u, $2, $3}'
    echo
    echo "  ${C_DIM}$(T "Last log lines" "Últimas linhas do log"):${C_RESET}"
    dc exec -T mt tail -5 /home/mt/logs/mt-docker.log 2>/dev/null | cut -c1-$((COLS - 2)) | sed 's/^/    /' || true
  else
    warn "$(T "Container is not running." "Container não está rodando.")"
    explicar_mt_parado
  fi
}

etapa_status() {
  # Kept for CLI "status" and backward compatibility
  title "$(T "Status and diagnostics" "Status e diagnóstico")"
  require_root
  need_base || return 1
  status_resumo
  echo
  mostrar_acesso
}


# Run dc and, on failure, print the last lines of its output (for Operation / Maintenance menus).
_dc_show() {
  local out rc=0
  out="$(dc "$@" 2>&1)" || rc=$?
  if (( rc != 0 )); then
    err "$(T "failed (exit $rc)" "falhou (código $rc)")"
    printf '%s\n' "$out" | tail -n 20 | sed 's/^/    /' >&2
    return "$rc"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Step 5 — Operation / Etapa 5 — Operação
# -----------------------------------------------------------------------------
etapa_operacao() {
  need_base || { pause; return; }
  local op rc
  while true; do
    title "$(T "5 · Operation" "5 · Operação")"
    painel; echo
    echo "    1) $(T "Restart the whole container" "Reiniciar o container inteiro")"
    echo "    2) $(T "Stop the container" "Parar o container")"
    echo "    3) $(T "Start the container" "Iniciar o container")"
    echo "    4) $(T "Restart MT4" "Reiniciar MT4")        5) $(T "Restart MT5" "Reiniciar MT5")"
    echo "    6) $(T "Stop MT4" "Parar MT4")           7) $(T "Stop MT5" "Parar MT5")"
    echo "    8) $(T "Start MT4" "Iniciar MT4")          9) $(T "Start MT5" "Iniciar MT5")"
    echo "    0) $(T "Back" "Voltar")"
    echo
    rc=0; ask op "  $(T "Option" "Opção") [0-9]: " || rc=$?
    (( rc == 1 )) && return
    (( rc == 2 )) && continue
    case "$op" in
      1) confirm "$(T "Restart the whole container?" "Reiniciar o container inteiro?")" && { _dc_show restart && ok "$(T "container restarted" "container reiniciado")" || true; } ;;
      2) confirm "$(T "Stop the container (the terminals close)?" "Parar o container (os terminais fecham)?")" && { _dc_show stop && ok "$(T "container stopped" "container parado")" || true; } ;;
      3) _dc_show up -d && ok "$(T "container started" "container iniciado")" || true ;;
      4) dc exec -T mt mt-sv restart mt4 2>&1 | sed 's/^/  /' ;;
      5) dc exec -T mt mt-sv restart mt5 2>&1 | sed 's/^/  /' ;;
      6) dc exec -T mt mt-sv stop mt4 2>&1 | sed 's/^/  /' ;;
      7) dc exec -T mt mt-sv stop mt5 2>&1 | sed 's/^/  /' ;;
      8) dc exec -T mt mt-sv start mt4 2>&1 | sed 's/^/  /' ;;
      9) dc exec -T mt mt-sv start mt5 2>&1 | sed 's/^/  /' ;;
      0) return ;;
      *) warn "$(T "invalid option" "opção inválida")" ;;
    esac
    pause
  done
}

# -----------------------------------------------------------------------------
# Step 6 — Maintenance / Etapa 6 — Manutenção
# -----------------------------------------------------------------------------
fazer_backup() {
  run_spin "$(T "Creating backup" "Gerando backup")" "$APP_DIR/data/logs/host-backup.log" bash "$APP_DIR/scripts/backup.sh" || return 1
  ls -1t "$BACKUP_DIR"/mt-backup-*.tar.gz 2>/dev/null | head -3 | while read -r b; do
    echo "    ${C_DIM}$(du -h "$b" | cut -f1)  $b${C_RESET}"
  done
  echo "  ${C_DIM}$(T "Folder" "Pasta"): $BACKUP_DIR ($(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1) $(T "in total; nothing is deleted automatically" "no total; nada é apagado automaticamente"))${C_RESET}"
}

restaurar_backup() {
  local bks=() b i=1 n listing p
  while IFS= read -r b; do bks+=("$b"); done < <(ls -1t "$BACKUP_DIR"/mt-backup-*.tar.gz 2>/dev/null)
  if ((${#bks[@]} == 0)); then warn "$(T "No backups in $BACKUP_DIR" "Nenhum backup em $BACKUP_DIR")"; return 0; fi
  echo "  ${C_BOLD}$(T "Available backups:" "Backups disponíveis:")${C_RESET}"
  for b in "${bks[@]}"; do
    printf '    %2d) %s  %s(%s)%s\n' "$i" "$(basename "$b")" "$C_DIM" "$(du -h "$b" | cut -f1)" "$C_RESET"
    i=$((i + 1))
  done
  read -rp "  $(T "Restore which one?" "Restaurar qual?") [1-${#bks[@]}, $(T "0=cancel" "0=cancelar")]: " n || true
  if ! [[ "${n:-0}" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#bks[@]} )); then info "$(T "cancelled" "cancelado")"; return 0; fi
  b="${bks[n-1]}"
  warn "$(T "This REPLACES the current MT4/MT5 data (accounts, EAs, settings) with the backup's content." "Isso SUBSTITUI os dados atuais de MT4/MT5 (contas, EAs, configurações) pelo conteúdo do backup.")"
  confirm "$(T "Confirm restoring $(basename "$b")?" "Confirmar restauração de $(basename "$b")?")" || { info "$(T "cancelled" "cancelado")"; return 0; }

  local tmp rc=0
  tmp="$(mktemp -d "$APP_DIR/data/.restore.XXXXXX")" || return 1
  RESTAURAR_MANTER_TMP=0
  _restaurar_de "$b" "$tmp" || rc=$?
  # single cleanup point for every exit of _restaurar_de
  if (( RESTAURAR_MANTER_TMP )); then
    err "$(T "The rollback was incomplete: your previous data is kept in $tmp/rollback" "O rollback ficou incompleto: seus dados anteriores estão em $tmp/rollback")"
  else
    rm -rf -- "$tmp"
  fi
  return "$rc"
}

_restaurar_de() { # _restaurar_de BACKUP TMPDIR  (restaurar_backup removes TMPDIR)
  local b="$1" tmp="$2" rollback="$2/rollback" member rel src dst rc=0
  mkdir -p "$rollback" || return 1
  if [[ -s "$b.sha256" ]]; then
    if ! (cd "$(dirname "$b")" && sha256sum -c "$(basename "$b").sha256") >/dev/null 2>&1; then
      err "$(T "backup checksum failed; nothing was changed" "checksum do backup falhou; nada foi alterado")"; return 1
    fi
    ok "$(T "checksum OK" "checksum OK")"
  else
    warn "$(T "no .sha256 alongside the backup; continuing with archive checks only" "sem .sha256 ao lado do backup; seguindo só com checagens do arquivo")"
  fi
  if ! gzip -t "$b" || ! tar -tzf "$b" >/dev/null; then
    err "$(T "backup is corrupt; nothing was changed" "backup corrompido; nada foi alterado")"; return 1
  fi
  while IFS= read -r member; do
    # Only allow the expected prefix roots and known backup entries; reject absolute/traversal paths.
    [[ "$member" != /* && "/$member/" != *"/../"* ]] || { rc=1; break; }
    rel="${member#./}"
    case "$rel" in
      prefix-mt*|prefix-mt*/*) ;;
      *) rc=1; break ;;
    esac
  done < <(tar -tzf "$b")
  if (( rc )) || ! tar -C "$tmp" -xzf "$b"; then
    err "$(T "backup contains unsafe paths or failed extraction; nothing was changed" "backup contém caminhos inseguros ou falhou ao extrair; nada foi alterado")"; return 1
  fi
  # Snapshot every target entry that this archive will replace, so a failed copy can roll back.
  local targets=() item prefix prefix_path
  for prefix_path in "$tmp"/prefix-*; do
    [[ -d "$prefix_path" ]] || continue
    prefix="${prefix_path#"$tmp"/}"
    for item in drive_c system.reg user.reg userdef.reg .mt_exe_path .mt_prefix_ready .deps dosdevices; do
      if [[ -e "$tmp/$prefix/$item" || -L "$tmp/$prefix/$item" ]]; then
        targets+=("$prefix/$item")
        if [[ -e "$APP_DIR/data/$prefix/$item" || -L "$APP_DIR/data/$prefix/$item" ]]; then
          { mkdir -p "$rollback/$prefix" && cp -a -- "$APP_DIR/data/$prefix/$item" "$rollback/$prefix/"; } \
            || { err "$(T "could not create rollback snapshot; restore cancelled" "não foi possível criar snapshot de rollback; restauração cancelada")"; return 1; }
        fi
      fi
    done
  done
  if ((${#targets[@]} == 0)); then err "$(T "backup has no recognized MT4/MT5 data" "backup não contém dados MT4/MT5 reconhecidos")"; return 1; fi
  dc stop >/dev/null 2>&1 || { err "$(T "could not stop container; restore cancelled" "não foi possível parar o container; restauração cancelada")"; return 1; }
  for rel in "${targets[@]}"; do
    src="$tmp/$rel"; dst="$APP_DIR/data/$rel"
    rm -rf -- "$dst"
    mkdir -p "$(dirname "$dst")"
    if ! cp -a -- "$src" "$dst"; then rc=1; break; fi
  done
  if (( rc )); then
    err "$(T "restore copy failed; rolling back previous data" "cópia da restauração falhou; revertendo dados anteriores")"
    for rel in "${targets[@]}"; do
      dst="$APP_DIR/data/$rel"; src="$rollback/$rel"
      rm -rf -- "$dst"
      if [[ -e "$src" || -L "$src" ]]; then mkdir -p "$(dirname "$dst")"; cp -a -- "$src" "$dst" || RESTAURAR_MANTER_TMP=1; fi
    done
    dc up -d >/dev/null 2>&1 || err "$(T "rollback finished but container did not restart; run docker compose up -d manually" "rollback concluído, mas container não reiniciou; execute docker compose up -d manualmente")"
    return 1
  fi
  local p
  for p in "$APP_DIR"/data/prefix-*; do
    [[ -d "$p" ]] || continue
    garantir_dono "$p"
    chmod 700 "$p" 2>/dev/null || true
  done
  if dc up -d >/dev/null 2>&1; then ok "$(T "Backup restored and container started" "Backup restaurado e container iniciado")"; else err "$(T "backup restored but container failed to start; inspect docker compose logs" "backup restaurado, mas container não iniciou; verifique docker compose logs")"; return 1; fi
}

apagar_backups() {
  local bks=() b i=1 n keep
  while IFS= read -r b; do bks+=("$b"); done < <(ls -1t "$BACKUP_DIR"/mt-backup-*.tar.gz 2>/dev/null)
  if ((${#bks[@]} == 0)); then
    info "$(T "No backups in $BACKUP_DIR" "Nenhum backup em $BACKUP_DIR")"
    return 0
  fi
  echo "  ${C_BOLD}$(T "Backups in" "Backups em") $BACKUP_DIR:${C_RESET}"
  for b in "${bks[@]}"; do
    printf '    %2d) %s  %s(%s)%s\n' "$i" "$(basename "$b")" "$C_DIM" "$(du -h "$b" | cut -f1)" "$C_RESET"
    i=$((i + 1))
  done
  echo
  echo "    A) $(T "Delete ALL" "Apagar TODOS")"
  echo "    0) $(T "Cancel" "Cancelar")"
  read -rp "  $(T "Delete which? (number, A=all, 0=cancel)" "Apagar qual? (número, A=todos, 0=cancelar)"): " n || true
  n="${n:-0}"
  if [[ "${n,,}" == "a" ]]; then
    warn "$(T "This will permanently delete ALL ${#bks[@]} backup(s)." "Isso vai apagar DEFINITIVAMENTE todos os ${#bks[@]} backup(s).")"
    confirm "$(T "Confirm delete ALL?" "Confirmar apagar TODOS?")" || { info "$(T "cancelled" "cancelado")"; return 0; }
    for b in "${bks[@]}"; do
      rm -f -- "$b" "$b.sha256" && ok "$(T "removed" "removido"): $(basename "$b")" || err "$(T "failed" "falhou"): $b"
    done
    return 0
  fi
  if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#bks[@]} )); then
    info "$(T "cancelled" "cancelado")"
    return 0
  fi
  b="${bks[n-1]}"
  confirm "$(T "Delete $(basename "$b")?" "Apagar $(basename "$b")?")" || { info "$(T "cancelled" "cancelado")"; return 0; }
  rm -f -- "$b" "$b.sha256" && ok "$(T "removed" "removido"): $(basename "$b")" || err "$(T "failed" "falhou"): $b"
}

trocar_senha_vnc() {
  local pw
  read -rsp "  $(T "New VNC password (min. 8; only the first 8 characters count): " "Nova senha VNC (mín. 8; só os 8 primeiros caracteres valem): ")" pw || true; echo
  if (( ${#pw} < 8 )); then err "$(T "password too short" "senha curta demais")"; return 1; fi
  pw="${pw:0:8}"
  # The value goes into .env, which docker compose parses: keep it to safe characters.
  if [[ ! "$pw" =~ ^[A-Za-z0-9_.@+=-]{8}$ ]]; then
    err "$(T "use only letters, digits and _ . @ + = - (first 8 characters)" "use apenas letras, números e _ . @ + = - (primeiros 8 caracteres)")"
    return 1
  fi
  confirm "$(T "The container will be recreated and MT4/MT5 will restart. Continue?" "O container será recriado e MT4/MT5 vão reiniciar. Continuar?")" || { info "$(T "cancelled" "cancelado")"; return 0; }
  env_set VNC_PASSWORD "$pw"
  info "$(T "Recreating the container to apply it..." "Recriando o container para aplicar...")"
  dc up -d --force-recreate >/dev/null 2>&1 && ok "$(T "Password changed" "Senha alterada")" || err "$(T "failed to recreate" "falhou ao recriar")"
}

desinstalar() {
  warn "$(T "This removes the container and the image. Your data is only deleted if you ask for it." "Isto remove o container e a imagem. Seus dados só serão apagados se você pedir.")"
  confirm "$(T "Continue with the uninstall?" "Continuar com a desinstalação?")" || { info "$(T "cancelled" "cancelado")"; return 0; }
  # --rmi all: the image has a custom name (image: in the compose file), which
  # "--rmi local" would NOT remove.
  dc down --rmi all >/dev/null 2>&1 && ok "$(T "container and image removed" "container e imagem removidos")"
  if command -v crontab >/dev/null 2>&1; then
    local resto
    resto="$(crontab -l 2>/dev/null | grep -vF '# mt-docker-log-cleanup' || true)"
    if [[ -n "${resto//[[:space:]]/}" ]]; then
      printf '%s\n' "$resto" | crontab - 2>/dev/null || true
    else
      crontab -r 2>/dev/null || true
    fi
  fi
  docker rm -f "$WARP_CONTAINER" >/dev/null 2>&1 || true
  rm -f "$MENU_BIN"
  # Always drop compose/Dockerfile so need_base/painel report "base not installed"
  # (otherwise menu option 5→Start fails with "container does not exist").
  rm -f "$COMPOSE_FILE" "$WARP_FULL_FILE" "$APP_DIR/Dockerfile" "$APP_DIR/.dockerignore" 2>/dev/null || true
  echo
  echo "  $(T "Account data is still in:" "Dados das contas continuam em:") ${C_CYAN}$APP_DIR/data${C_RESET}"
  echo "  $(T "Bots and backups stay in" "Robôs e backups ficam em") ${C_CYAN}$ROBOS_DIR${C_RESET} $(T "and" "e") ${C_CYAN}$BACKUP_DIR${C_RESET} $(T "(not deleted)." "(não são apagados).")"
  echo "  ${C_DIM}$(T "To use them again, run option 1 (base install) — prefixes are reused." "Para usá-los de novo, rode a opção 1 (instalação base) — os prefixos são reaproveitados.")${C_RESET}"
  local t; read -rp "  $(T "To DELETE EVERYTHING type DELETE (Enter keeps it): " "Para APAGAR TUDO digite APAGAR (Enter mantém): ")" t || true
  if [[ "${t:-}" == "APAGAR" || "${t:-}" == "DELETE" ]]; then
    local app_real
    app_real="$(realpath -m -- "$APP_DIR" 2>/dev/null || printf '%s' "$APP_DIR")"
    if [[ -z "$app_real" || "$app_real" == "/" || "$app_real" != /* || "$app_real" == "/root" || "$app_real" == "/home" || "$app_real" == "/opt" ]]; then
      err "$(T "unsafe APP_DIR; refusing recursive deletion: $app_real" "APP_DIR inseguro; recusando exclusão recursiva: $app_real")"
      return 1
    fi
    rm -rf --one-file-system -- "$app_real" && ok "$(T "$app_real deleted" "$app_real apagado")"
  else
    info "$(T "data kept (re-run base install to recreate the container)" "dados mantidos (rode a instalação base de novo para recriar o container)")"
  fi
}

etapa_manutencao() {
  need_base || { pause; return; }
  local op rc
  while true; do
    title "$(T "4 · Status & Maintenance" "4 · Status e Manutenção")"
    status_resumo
    echo
    rule
    echo "    1) $(T "Make a backup now" "Fazer backup agora")"
    echo "    2) $(T "Restore a backup" "Restaurar um backup")"
    echo "    3) $(T "Delete backups" "Apagar backups")"
    echo "    4) $(T "Update (backup + rebuild image)" "Atualizar (backup + reconstruir imagem)")"
    echo "    5) $(T "Live logs (Ctrl+C goes back)" "Logs ao vivo (Ctrl+C volta)")"
    echo "    6) $(T "Live resource usage (Ctrl+C goes back)" "Recursos ao vivo (Ctrl+C volta)")"
    echo "    7) $(T "Change VNC password" "Trocar senha VNC")"
    echo "    8) $(T "Change timezone" "Trocar fuso horário")"
    echo "    9) $(T "Manage Cloudflare WARP" "Gerenciar Cloudflare WARP")"
    echo "    U) $(T "Uninstall" "Desinstalar")"
    echo "    0) $(T "Back" "Voltar")"
    echo
    rc=0; ask op "  $(T "Option" "Opção") [0-9,U]: " || rc=$?
    (( rc == 1 )) && return
    (( rc == 2 )) && continue
    case "${op,,}" in
      1) fazer_backup ;;
      2) restaurar_backup ;;
      3) apagar_backups ;;
      4) if confirm "$(T "Make a backup, rebuild the image and restart?" "Fazer backup, reconstruir imagem e reiniciar?")"; then
           run_spin "$(T "Updating" "Atualizando")" "$APP_DIR/data/logs/host-update.log" bash "$APP_DIR/scripts/update.sh"
         fi ;;
      5) dc logs -f --tail 50 mt ;;
      6) docker stats "$(container_name)" ;;
      7) trocar_senha_vnc ;;
      8) escolher_tz && confirm "$(T "Restart the container to apply the new timezone?" "Reiniciar o container para aplicar o novo fuso?")" && { _dc_show up -d --force-recreate && ok "$(T "applied" "aplicado")" || true; } ;;
      9) etapa_warp ;;
      u) desinstalar; [[ -d "$APP_DIR" ]] || return ;;
      0) return ;;
      *) warn "$(T "invalid option" "opção inválida")" ;;
    esac
    pause
  done
}

etapa_warp() {
  need_base || { pause; return; }
  local op rc id
  while true; do
    title "$(T "Cloudflare WARP" "Cloudflare WARP")"
    if warp_running; then badge ok "$(T "WARP running" "WARP rodando")"; else badge off "$(T "WARP stopped" "WARP parado")"; fi
    echo; echo
    echo "    1) $(T "Status / test the tunnel" "Status / testar o túnel")"
    echo "    2) $(T "Enable WARP and configure Wine" "Ativar WARP e configurar o Wine")"
    echo "    3) $(T "Disable WARP (saves RAM)" "Desativar WARP (economiza RAM)")"
    echo "    4) $(T "Download MT4/MT5 installer via WARP" "Baixar instalador MT4/MT5 via WARP")"
    echo
    if warp_full_ativo; then badge ok "$(T "Full mode: MT traffic goes through WARP" "Modo total: tráfego do MT sai pela WARP")"; else badge off "$(T "Full mode: off (MT uses the VPS IP)" "Modo total: desligado (MT usa o IP da VPS)")"; fi
    echo; echo
    echo "    5) $(T "Enable FULL WARP mode (all MT traffic)" "Ativar modo WARP TOTAL (todo o tráfego do MT)")"
    echo "    6) $(T "Disable full WARP mode" "Desativar modo WARP total")"
    echo "    7) $(T "Test MT exit IP (is it WARP?)" "Testar IP de saída do MT (é WARP?)")"
    echo "    0) $(T "Back" "Voltar")"
    echo
    rc=0; ask op "  $(T "Option" "Opção") [0-7]: " || rc=$?
    (( rc == 1 )) && return
    (( rc == 2 )) && continue
    case "$op" in
      1) if warp_running; then
           if warp_testar; then ok "$(T "tunnel OK (warp=on)" "túnel OK (warp=on)")"; else warn "$(T "tunnel not confirmed" "túnel não confirmado")"; fi
           echo "  WARP_ENABLED=$(env_get WARP_ENABLED)  IP=$(warp_ip || T "unknown" "desconhecido")"
         else info "$(T "WARP is stopped" "WARP está parado")"; fi ;;
      2) iniciar_warp && configurar_wine_proxy 1 ;;
      3) if confirm "$(T "Disable WARP?" "Desativar o WARP?")"; then
           container_running && configurar_wine_proxy 0
           parar_warp
         fi ;;
      4) read -rp "  $(T "Which installer? [1=MT4 2=MT5]: " "Qual instalador? [1=MT4 2=MT5]: ")" id || true
         case "$id" in 1) id=mt4 ;; 2) id=mt5 ;; *) id="" ;; esac
         [[ -n "$id" ]] && download_via_warp "$(url_instalador "$id")" "$APP_DIR/data/installers/${id}setup.exe" ;;
      5) ativar_warp_total ;;
      6) desativar_warp_total ;;
      7) if ! warp_full_ativo; then
           warn "$(T "Full WARP mode is NOT active — the MT container uses the VPS IP (not Cloudflare WARP)." "O modo WARP total NÃO está ativo — o container MT usa o IP da VPS (não a Cloudflare WARP).")"
           info "$(T "Enable it with option 5 if you want all MT traffic through WARP." "Ative na opção 5 se quiser que todo o tráfego do MT saia pela WARP.")"
         elif container_running; then
           if warp_full_testar; then ok "$(T "MT exits through WARP" "O MT sai pela WARP")"; else warn "$(T "MT is NOT exiting through WARP (warp=off or no answer)" "O MT NÃO está saindo pela WARP (warp=off ou sem resposta)")"; fi
         else
           warn "$(T "The MT container is not running. Current state:" "O container MT não está rodando. Estado atual:")"
           dc ps -a 2>&1 | sed 's/^/    /'
           echo; echo "  ${C_BOLD}mt${C_RESET} $(T "(last log lines)" "(últimas linhas do log)")"; rule 30
           docker logs --tail 15 "$(container_name)" 2>&1 | cut -c1-$((COLS - 4)) | sed 's/^/    /'
           echo; echo "  ${C_BOLD}mt-warp-gw${C_RESET} $(T "(last log lines)" "(últimas linhas do log)")"; rule 30
           docker logs --tail 15 mt-warp-gw 2>&1 | cut -c1-$((COLS - 4)) | sed 's/^/    /'
           echo; info "$(T "Fix attempt: option 6 (disable full mode) returns to the normal mode." "Para voltar ao normal: opção 6 (desativar modo total).")"
         fi ;;
      0) return ;;
      *) warn "$(T "invalid option" "opção inválida")" ;;
    esac
    pause
  done
}

etapa_acesso() {
  need_base || return 1
  # Clear + only access block so copying is easy; Ctrl+C safe while waiting.
  # Limpa + só o bloco de acesso para facilitar a cópia; Ctrl+C seguro na espera.
  mostrar_acesso_limpo
}

# -----------------------------------------------------------------------------
# Guided install (everything in sequence) / Instalação guiada
# -----------------------------------------------------------------------------
etapa_guiada() {
  title "$(T "A · Guided installation" "A · Instalação guiada")"
  echo "  $(T "I will run, in order:" "Vou executar, em ordem:") ${C_BOLD}$(T "base → MT4/MT5 → bots" "base → MT4/MT5 → robôs")${C_RESET}."
  echo "  $(T "Estimated total time: 30–60 min (most of it is automatic)." "Tempo total estimado: 30–60 min (a maior parte é automática).")"
  echo
  confirm "$(T "Start?" "Começar?")" || return 0
  etapa_instalar_base || { err "$(T "Base failed; stopping." "Base falhou; interrompendo.")"; return 1; }
  echo; read -rp "  $(T "ENTER to continue to MT4/MT5..." "ENTER para seguir ao MT4/MT5...")" _ || true
  etapa_instalar_terminais || { err "$(T "Terminal installation failed; stopping." "Instalação dos terminais falhou; interrompendo.")"; return 1; }
  echo; read -rp "  $(T "ENTER to continue to bots/indicators..." "ENTER para seguir aos robôs/indicadores...")" _ || true
  etapa_instalar_robos
  echo
  ok "${C_BOLD}$(T "All done." "Tudo pronto.")${C_RESET} $(T "Use" "Use") ${C_CYAN}sudo mt-menu${C_RESET} $(T "whenever you want to come back." "quando quiser voltar.")"
}


# -----------------------------------------------------------------------------
# Embedded multi-terminal helpers (written to $APP_DIR/scripts on demand)
# -----------------------------------------------------------------------------
ensure_terminal_scripts() {
  mkdir -p "$APP_DIR/scripts" 2>/dev/null || true
  # Always refresh embedded helpers so menu updates ship without manual copy.

  # --- terminal-add.sh ---
  base64 -d > "$APP_DIR/scripts/terminal-add.sh" <<'B64_terminal_add_sh'
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIHRlcm1pbmFsLWFkZC5zaCDigJQgY3JlYXRlIGEgbmV3IE1U
NC9NVDUgdGVybWluYWwgaW5zdGFuY2UgKGR5bmFtaWMpCiMgVXNhZ2U6IHRlcm1pbmFsLWFkZC5z
aCA8dGlwbz4gW2lkXQojICAgdGlwbyDiiIgge210NCwgbXQ1fQojICAgaWQgb3B0aW9uYWw7IGlm
IG9taXR0ZWQgZ2VuZXJhdGVzIG5leHQgYXZhaWxhYmxlIChtdDVjLCBtdDRiLCDigKYpCiMgICBW
YWxpZCBpZDogXm10WzQ1XVthLXowLTldezAsM30kCnNldCAtZXVvIHBpcGVmYWlsCgpBUFBfRElS
PSIke0FQUF9ESVI6LS9vcHQvbXQtZG9ja2VyfSIKQ09NUE9TRV9GSUxFPSIkQVBQX0RJUi9kb2Nr
ZXItY29tcG9zZS55bWwiClNVUEVSVklTT1JfQ09ORj0iJEFQUF9ESVIvZG9ja2VyL3N1cGVydmlz
b3JkLmNvbmYiCkNPTU1PTl9TSD0iJEFQUF9ESVIvZG9ja2VyL2xpYi9jb21tb24uc2giCkVOVl9G
SUxFPSIkQVBQX0RJUi8uZW52IgoKTEFOR19VST0iZW4iCltbIC1yICIkQVBQX0RJUi8ubGFuZyIg
XV0gJiYgTEFOR19VST0iJCg8IiRBUFBfRElSLy5sYW5nIikiCltbICIkTEFOR19VSSIgPT0gInB0
IiBdXSB8fCBMQU5HX1VJPSJlbiIKTCgpIHsgaWYgW1sgIiRMQU5HX1VJIiA9PSAicHQiIF1dOyB0
aGVuIHByaW50ZiAnJXMnICIkMiI7IGVsc2UgcHJpbnRmICclcycgIiQxIjsgZmk7IH0KCmxvZygp
IHsgZWNobyAiJChkYXRlICcrJVktJW0tJWRUJUg6JU06JVMleicpIFskMV0gW3Rlcm1pbmFsLWFk
ZF0gJHsqOjJ9IjsgfQpkaWUoKSB7IGxvZyBFUlJPUiAiJCoiOyBleGl0IDE7IH0Kd2FybigpIHsg
bG9nIFdBUk4gIiQqIjsgfQpvaygpIHsgbG9nIElORk8gIiQqIjsgfQoKW1sgJEVVSUQgLWVxIDAg
XV0gfHwgZGllICIkKEwgInJ1biBhcyByb290IiAiZXhlY3V0ZSBjb21vIHJvb3QiKSIKY29tbWFu
ZCAtdiBkb2NrZXIgPi9kZXYvbnVsbCAyPiYxIHx8IGRpZSAiJChMICJEb2NrZXIgbWlzc2luZyIg
IkRvY2tlciBhdXNlbnRlIikiCltbIC1mICIkQ09NUE9TRV9GSUxFIiBdXSB8fCBkaWUgIiQoTCAi
YmFzZSBub3QgaW5zdGFsbGVkICgkQ09NUE9TRV9GSUxFIG1pc3NpbmcpIiAiYmFzZSBuw6NvIGlu
c3RhbGFkYSAoJENPTVBPU0VfRklMRSBhdXNlbnRlKSIpIgpbWyAtZiAiJFNVUEVSVklTT1JfQ09O
RiIgXV0gfHwgZGllICIkKEwgInN1cGVydmlzb3JkLmNvbmYgbWlzc2luZyIgInN1cGVydmlzb3Jk
LmNvbmYgYXVzZW50ZSIpIgpbWyAtZiAiJENPTU1PTl9TSCIgXV0gfHwgZGllICIkKEwgImNvbW1v
bi5zaCBtaXNzaW5nIiAiY29tbW9uLnNoIGF1c2VudGUiKSIKClRJUE89IiR7MTotfSIKW1sgIiRU
SVBPIiA9PSAibXQ0IiB8fCAiJFRJUE8iID09ICJtdDUiIF1dIHx8IGRpZSAiJChMICJ1c2FnZTog
dGVybWluYWwtYWRkIG10NHxtdDUgW2lkXSIgInVzbzogdGVybWluYWwtYWRkIG10NHxtdDUgW2lk
XSIpIgpSRVFfSUQ9IiR7MjotfSIKCmNvbnRhaW5lcl9uYW1lKCkgewogIGxvY2FsIG49IiIKICBb
WyAtZiAiJEVOVl9GSUxFIiBdXSAmJiBuPSIkKGdyZXAgLUUgJ15DT05UQUlORVJfTkFNRT0nICIk
RU5WX0ZJTEUiIDI+L2Rldi9udWxsIHwgaGVhZCAtMSB8IGN1dCAtZD0gLWYyLSB8IHRyIC1kICdc
ciInKSIKICBwcmludGYgJyVzJyAiJHtuOi1tdH0iCn0KZGMoKSB7CiAgbG9jYWwgLWEgZj0oLWYg
IiRDT01QT1NFX0ZJTEUiKQogICMgZnVsbCBXQVJQIG1vZGU6IGtlZXAgdGhlIG92ZXJyaWRlLCBv
dGhlcndpc2UgYSByZWNyZWF0ZSB3b3VsZCBsZWF2ZSB0aGUgV0FSUCBuZXR3b3JrCiAgaWYgW1sg
LWYgIiRBUFBfRElSL2RvY2tlci1jb21wb3NlLndhcnAtZnVsbC55bWwiIF1dICYmIGdyZXAgLXF4
ICdNVF9WSUFfV0FSUD10cnVlJyAiJEVOVl9GSUxFIiAyPi9kZXYvbnVsbDsgdGhlbgogICAgZis9
KC1mICIkQVBQX0RJUi9kb2NrZXItY29tcG9zZS53YXJwLWZ1bGwueW1sIikKICBmaQogIGVudiAt
dSBUWiAtdSBNVF9WSUFfV0FSUCAtdSBXQVJQX0VOQUJMRUQgZG9ja2VyIGNvbXBvc2UgIiR7ZltA
XX0iICIkQCIKfQpjb250YWluZXJfcnVubmluZygpIHsKICBbWyAiJChkb2NrZXIgaW5zcGVjdCAt
ZiAne3suU3RhdGUuUnVubmluZ319JyAiJChjb250YWluZXJfbmFtZSkiIDI+L2Rldi9udWxsKSIg
PT0gInRydWUiIF1dCn0KCiMgVmFsaWRhdGUgYW4gZWRpdGVkIGNvcHkgb2YgdGhlIGNvbXBvc2Ug
ZmlsZSBhbmQgb25seSB0aGVuIHJlcGxhY2UgdGhlIHJlYWwgb25lCmFwbGljYXJfY29tcG9zZSgp
IHsKICBpZiAhIGVudiAtdSBUWiBWTkNfUEFTU1dPUkQ9dmFsaWRhdGlvbiBkb2NrZXIgY29tcG9z
ZSAtLXByb2plY3QtZGlyZWN0b3J5ICIkQVBQX0RJUiIgLWYgIiQxIiBjb25maWcgLXE7IHRoZW4K
ICAgIHJtIC1mICIkMSIKICAgIGRpZSAiJChMICJlZGl0ZWQgZG9ja2VyLWNvbXBvc2UueW1sIGlz
IGludmFsaWQ7IHRoZSBvcmlnaW5hbCB3YXMga2VwdCIgIm8gZG9ja2VyLWNvbXBvc2UueW1sIGVk
aXRhZG8gw6kgaW52w6FsaWRvOyBvIG9yaWdpbmFsIGZvaSBtYW50aWRvIikiCiAgZmkKICBjYXQg
IiQxIiA+ICIkQ09NUE9TRV9GSUxFIgogIHJtIC1mICIkMSIKfQoKIyAtLS0gVmFsaWRhdGUgY29t
bW9uLnNoIHN1cHBvcnRzIGR5bmFtaWMgaWRzIC0tLQppZiAhIGdyZXAgLXFFICdtdFs0NV1cW2Et
ejAtOVxdJyAiJENPTU1PTl9TSCIgMj4vZGV2L251bGw7IHRoZW4KICAjIFBhdGNoIGxvYWRfdGVy
bWluYWwgdG8gYWNjZXB0IG10NCogLyBtdDUqIHBhdHRlcm5zIGlmIHN0aWxsIHRoZSBvbGQgZml4
ZWQgY2FzZQogIGlmIGdyZXAgLXEgJ2Nhc2UgIiR7MTotfSIgaW4nICIkQ09NTU9OX1NIIjsgdGhl
bgogICAgbG9nIElORk8gIiQoTCAidXBkYXRpbmcgY29tbW9uLnNoIGZvciBkeW5hbWljIHRlcm1p
bmFsIGlkcyIgImF0dWFsaXphbmRvIGNvbW1vbi5zaCBwYXJhIGlkcyBkaW7Dom1pY29zIikiCiAg
ICBjcCAtYSAiJENPTU1PTl9TSCIgIiRDT01NT05fU0guYmFrLiQoZGF0ZSArJVklbSVkJUglTSVT
KSIKICAgIHB5dGhvbjMgLSAiJENPTU1PTl9TSCIgPDwnUFknCmltcG9ydCByZSwgc3lzCnBhdGgg
PSBzeXMuYXJndlsxXQpzcmMgPSBvcGVuKHBhdGgpLnJlYWQoKQojIFJlcGxhY2UgdGhlIGZpeGVk
IG10NHxtdDUgY2FzZSB3aXRoIHBhdHRlcm4gbWF0Y2hpbmcKb2xkID0gcmUuc2VhcmNoKAogICAg
cidsb2FkX3Rlcm1pbmFsXChcKSBcey4qP01UX01BUktFUj0iXCRXSU5FUFJFRklYL1wubXRfZXhl
X3BhdGgiXG5cfScsCiAgICBzcmMsIHJlLlMpCmlmIG5vdCBvbGQ6CiAgICBzeXMuZXhpdCgwKQpu
ZXcgPSByJycnbG9hZF90ZXJtaW5hbCgpIHsKICBsb2NhbCBkZWZhdWx0X2RlcHM9ImNvcmVmb250
cyB2Y3J1bjIwMTkgd2luaHR0cCBnZGlwbHVzIG1zeG1sNiIKICBsb2NhbCBpZD0iJHsxOi19Igog
IGNhc2UgIiRpZCIgaW4KICAgIG10NHxtdDRbYS16MC05XSopCiAgICAgIE1UX0lEPSIkaWQiOyBN
VF9OQU1FPSJNZXRhVHJhZGVyIDQiOyBNVF9BUkNIPSIke01UNF9BUkNIOi13aW42NH0iOyBNVF9F
WEVfTkFNRT0idGVybWluYWwuZXhlIgogICAgICBNVF9VUkw9Imh0dHBzOi8vZG93bmxvYWQubXFs
NS5jb20vY2RuL3dlYi9tZXRhcXVvdGVzLnNvZnR3YXJlLmNvcnAvbXQ0L210NG9sZHNldHVwLmV4
ZSIKICAgICAgTVRfREVQUz0iJHtFQV9ERVBTX01UNDotJGRlZmF1bHRfZGVwc30iIDs7CiAgICBt
dDV8bXQ1W2EtejAtOV0qKQogICAgICBNVF9JRD0iJGlkIjsgTVRfTkFNRT0iTWV0YVRyYWRlciA1
IjsgTVRfQVJDSD0id2luNjQiOyBNVF9FWEVfTkFNRT0idGVybWluYWw2NC5leGUiCiAgICAgIE1U
X1VSTD0iaHR0cHM6Ly9kb3dubG9hZC5tcWw1LmNvbS9jZG4vd2ViL21ldGFxdW90ZXMuc29mdHdh
cmUuY29ycC9tdDUvbXQ1c2V0dXAuZXhlIgogICAgICBNVF9ERVBTPSIke0VBX0RFUFNfTVQ1Oi0k
ZGVmYXVsdF9kZXBzfSIgOzsKICAgICopIGRpZSBsaWIgIiQoTCAiaW52YWxpZCB0ZXJtaW5hbDog
JyR7MTotfSciICJ0ZXJtaW5hbCBpbnbDoWxpZG86ICckezE6LX0nIikiIDs7CiAgZXNhYwogIGV4
cG9ydCBXSU5FUFJFRklYPSIvaG9tZS9tdC9wcmVmaXgvJE1UX0lEIgogIGV4cG9ydCBXSU5FQVJD
SD0iJE1UX0FSQ0giCiAgTVRfTUFSS0VSPSIkV0lORVBSRUZJWC8ubXRfZXhlX3BhdGgiCn0nJycK
c3JjID0gc3JjWzpvbGQuc3RhcnQoKV0gKyBuZXcgKyBzcmNbb2xkLmVuZCgpOl0Kb3BlbihwYXRo
LCAndycpLndyaXRlKHNyYykKUFkKICBlbHNlCiAgICBkaWUgIiQoTCAiY29tbW9uLnNoIGRvZXMg
bm90IHN1cHBvcnQgZHluYW1pYyBpZHMgYW5kIGNvdWxkIG5vdCBiZSBwYXRjaGVkIGF1dG9tYXRp
Y2FsbHkiICJjb21tb24uc2ggbsOjbyBzdXBvcnRhIGlkcyBkaW7Dom1pY29zIGUgbsOjbyBww7Rk
ZSBzZXIgY29ycmlnaWRvIGF1dG9tYXRpY2FtZW50ZSIpIgogIGZpCmZpCgojIC0tLSBFbnN1cmUg
YmluZC1tb3VudHMgZm9yIHN1cGVydmlzb3JkLmNvbmYgYW5kIGNvbW1vbi5zaCAocGVyc2lzdCBh
Y3Jvc3MgcmVjcmVhdGUpIC0tLQplbnN1cmVfYmluZF9tb3VudHMoKSB7CiAgbG9jYWwgY2hhbmdl
ZD0wCiAgbG9jYWwgY29uZl92b2w9Ii4vZG9ja2VyL3N1cGVydmlzb3JkLmNvbmY6L2V0Yy9zdXBl
cnZpc29yL210LmNvbmY6cm8iCiAgbG9jYWwgY29tbW9uX3ZvbD0iLi9kb2NrZXIvbGliL2NvbW1v
bi5zaDovb3B0L210L2xpYi9jb21tb24uc2g6cm8iCiAgaWYgISBncmVwIC1xRiAic3VwZXJ2aXNv
cmQuY29uZjovZXRjL3N1cGVydmlzb3IvbXQuY29uZiIgIiRDT01QT1NFX0ZJTEUiOyB0aGVuCiAg
ICBjcCAtYSAiJENPTVBPU0VfRklMRSIgIiRDT01QT1NFX0ZJTEUuYmFrLiQoZGF0ZSArJVklbSVk
JUglTSVTKSIKICAgICMgSW5zZXJ0IGFmdGVyIHRoZSBpbnN0YWxsZXJzIHZvbHVtZSBsaW5lCiAg
ICBjcCAiJENPTVBPU0VfRklMRSIgIiRDT01QT1NFX0ZJTEUudG1wIgogICAgc2VkIC1pICIvaW5z
dGFsbGVyczpcL2hvbWVcL210XC9pbnN0YWxsZXJzL2FcXCAgICAgIC0gJGNvbmZfdm9sXFxuICAg
ICAgLSAkY29tbW9uX3ZvbCIgIiRDT01QT1NFX0ZJTEUudG1wIgogICAgZ3JlcCAtcUYgIiRjb25m
X3ZvbCIgIiRDT01QT1NFX0ZJTEUudG1wIiB8fCB7IHJtIC1mICIkQ09NUE9TRV9GSUxFLnRtcCI7
IGRpZSAiJChMICJjb3VsZCBub3QgYWRkIHRoZSBiaW5kLW1vdW50cyIgIm7Do28gY29uc2VndWkg
YWRpY2lvbmFyIG9zIGJpbmQtbW91bnRzIikiOyB9CiAgICBhcGxpY2FyX2NvbXBvc2UgIiRDT01Q
T1NFX0ZJTEUudG1wIgogICAgY2hhbmdlZD0xCiAgICBsb2cgSU5GTyAiJChMICJhZGRlZCBiaW5k
LW1vdW50cyBmb3Igc3VwZXJ2aXNvcmQuY29uZiBhbmQgY29tbW9uLnNoIiAiYmluZC1tb3VudHMg
ZGUgc3VwZXJ2aXNvcmQuY29uZiBlIGNvbW1vbi5zaCBhZGljaW9uYWRvcyIpIgogIGZpCiAgcmV0
dXJuICQoKCAhIGNoYW5nZWQgKSkgICAjIHN1Y2Nlc3MgKDApIG9ubHkgd2hlbiBzb21ldGhpbmcg
Y2hhbmdlZAp9CgojIC0tLSBHZW5lcmF0ZSBuZXh0IGlkIC0tLQpuZXh0X2lkKCkgewogIGxvY2Fs
IGJhc2U9IiQxIiAgIyBtdDQgb3IgbXQ1CiAgbG9jYWwgc3VmZml4IGxldHRlcnM9ImJjZGVmZ2hp
amtsbW5vcHFyc3R1dnd4eXoiIGkgYyBjYW5kCiAgIyBQcmVmZXIgc2luZ2xlIGxldHRlciB0aGVu
IGRpZ2l0IGNvbWJvczsgc2tpcCB0aGUgYmFzZSBpdHNlbGYKICBmb3IgKChpPTA7IGk8JHsjbGV0
dGVyc307IGkrKykpOyBkbwogICAgYz0iJHtsZXR0ZXJzOmk6MX0iCiAgICBjYW5kPSIke2Jhc2V9
JHtjfSIKICAgIFtbIC1kICIkQVBQX0RJUi9kYXRhL3ByZWZpeC0kY2FuZCIgXV0gJiYgY29udGlu
dWUKICAgIGdyZXAgLXFGICJbcHJvZ3JhbTokY2FuZF0iICIkU1VQRVJWSVNPUl9DT05GIiAyPi9k
ZXYvbnVsbCAmJiBjb250aW51ZQogICAgcHJpbnRmICclcycgIiRjYW5kIgogICAgcmV0dXJuIDAK
ICBkb25lCiAgIyBmYWxsYmFjazogbXQ0YjIsIG10NWMzIOKApgogIGZvciAoKGk9MjsgaTw9OTk7
IGkrKykpOyBkbwogICAgZm9yICgoaj0wOyBqPCR7I2xldHRlcnN9OyBqKyspKTsgZG8KICAgICAg
Yz0iJHtsZXR0ZXJzOmo6MX0iCiAgICAgIGNhbmQ9IiR7YmFzZX0ke2N9JHtpfSIKICAgICAgW1sg
JHsjY2FuZH0gLWd0IDYgXV0gJiYgY29udGludWUgICMga2VlcCB3aXRoaW4gezAsM30gZXh0cmEg
Y2hhcnMgYWZ0ZXIgbXQ0L210NQogICAgICBbWyAtZCAiJEFQUF9ESVIvZGF0YS9wcmVmaXgtJGNh
bmQiIF1dICYmIGNvbnRpbnVlCiAgICAgIGdyZXAgLXFGICJbcHJvZ3JhbTokY2FuZF0iICIkU1VQ
RVJWSVNPUl9DT05GIiAyPi9kZXYvbnVsbCAmJiBjb250aW51ZQogICAgICBwcmludGYgJyVzJyAi
JGNhbmQiCiAgICAgIHJldHVybiAwCiAgICBkb25lCiAgZG9uZQogIHJldHVybiAxCn0KCmlmIFtb
IC1uICIkUkVRX0lEIiBdXTsgdGhlbgogIElEPSIkUkVRX0lEIgogIFtbICIkSUQiID1+IF5tdFs0
NV1bYS16MC05XXswLDN9JCBdXSB8fCBkaWUgIiQoTCAiaW52YWxpZCBpZCAnJElEJyAocmVnZXg6
IF5tdFs0NV1bYS16MC05XXswLDN9JCkiICJpZCBpbnbDoWxpZG8gJyRJRCciKSIKICAjIHRpcG8g
bXVzdCBtYXRjaCBpZCBwcmVmaXgKICBpZiBbWyAiJFRJUE8iID09ICJtdDQiICYmICIkSUQiICE9
IG10NCogXV07IHRoZW4gZGllICIkKEwgImlkICRJRCBpcyBub3QgYW4gbXQ0IGlkIiAiaWQgJElE
IG7Do28gw6kgbXQ0IikiOyBmaQogIGlmIFtbICIkVElQTyIgPT0gIm10NSIgJiYgIiRJRCIgIT0g
bXQ1KiBdXTsgdGhlbiBkaWUgIiQoTCAiaWQgJElEIGlzIG5vdCBhbiBtdDUgaWQiICJpZCAkSUQg
bsOjbyDDqSBtdDUiKSI7IGZpCmVsc2UKICBJRD0iJChuZXh0X2lkICIkVElQTyIpIiB8fCBkaWUg
IiQoTCAiY291bGQgbm90IGFsbG9jYXRlIGEgZnJlZSBpZCBmb3IgJFRJUE8iICJuw6NvIGZvaSBw
b3Nzw612ZWwgYWxvY2FyIHVtIGlkIGxpdnJlIHBhcmEgJFRJUE8iKSIKZmkKCkJBU0VfSUQ9IiRU
SVBPIiAgICMgbXQ0IG9yIG10NSDigJQgc291cmNlIG9mIFByb2dyYW0gRmlsZXMgY29weQpQUkVG
SVhfRElSPSIkQVBQX0RJUi9kYXRhL3ByZWZpeC0kSUQiCkJBU0VfUFJFRklYPSIkQVBQX0RJUi9k
YXRhL3ByZWZpeC0kQkFTRV9JRCIKVk9MX0xJTkU9Ii4vZGF0YS9wcmVmaXgtJElEOi9ob21lL210
L3ByZWZpeC8kSUQiCgpsb2cgSU5GTyAiJChMICJ0YXJnZXQgaWQ6ICRJRCAodHlwZSAkVElQTywg
YmFzZSAkQkFTRV9JRCkiICJpZCBhbHZvOiAkSUQgKHRpcG8gJFRJUE8sIGJhc2UgJEJBU0VfSUQp
IikiCgojIERpc2sgY2hlY2s6IG5lZWQgfjIgR0IgZnJlZQpGUkVFX0dCPSIkKGRmIC1CRyAtLW91
dHB1dD1hdmFpbCAiJEFQUF9ESVIiIDI+L2Rldi9udWxsIHwgYXdrICdOUj09Mntnc3ViKC9bXjAt
OV0vLCIiLCQxKTsgcHJpbnQgJDErMH0nKSIKaWYgW1sgLW4gIiRGUkVFX0dCIiAmJiAiJEZSRUVf
R0IiICE9ICIwIiBdXSAmJiAoKCBGUkVFX0dCIDwgMiApKTsgdGhlbgogIGRpZSAiJChMICJub3Qg
ZW5vdWdoIGRpc2sgc3BhY2U6ICR7RlJFRV9HQn1HQiBmcmVlIChuZWVkIOKJpSAyR0IpIiAiZXNw
YcOnbyBlbSBkaXNjbyBpbnN1ZmljaWVudGU6ICR7RlJFRV9HQn1HQiBsaXZyZXMgKHByZWNpc2Eg
4omlIDJHQikiKSIKZmkKCiMgUkFNIGhldXJpc3RpYwpOX1RFUk09IiQoZmluZCAiJEFQUF9ESVIv
ZGF0YSIgLW1heGRlcHRoIDEgLXR5cGUgZCAtbmFtZSAncHJlZml4LSonIDI+L2Rldi9udWxsIHwg
d2MgLWwpIgpOX1RFUk09JCgoTl9URVJNICsgMSkpCk1FTV9MSU1JVF9SQVc9IiQoZ3JlcCAtRSAn
Xk1FTV9MSU1JVD0nICIkRU5WX0ZJTEUiIDI+L2Rldi9udWxsIHwgaGVhZCAtMSB8IGN1dCAtZD0g
LWYyLSB8IHRyIC1kICdccicgfHwgdHJ1ZSkiCk1FTV9MSU1JVF9SQVc9IiR7TUVNX0xJTUlUX1JB
VyNcIn0iOyBNRU1fTElNSVRfUkFXPSIke01FTV9MSU1JVF9SQVclXCJ9IgpNRU1fTElNSVRfUkFX
PSIke01FTV9MSU1JVF9SQVcjXCd9IjsgTUVNX0xJTUlUX1JBVz0iJHtNRU1fTElNSVRfUkFXJVwn
fSIKTUVNX01CPSIke01FTV9MSU1JVF9SQVclbX0iCk1FTV9NQj0iJHtNRU1fTUIlTX0iCk1FTV9N
Qj0iJHtNRU1fTUIlJVteMC05XSp9IiAgICMga2VlcCBvbmx5IGxlYWRpbmcgZGlnaXRzCmlmIFtb
ICIkTUVNX01CIiA9fiBeWzAtOV0rJCBdXSAmJiAoKCBNRU1fTUIgPCA1MDAgKiBOX1RFUk0gKSk7
IHRoZW4KICB3YXJuICIkKEwgIk1FTV9MSU1JVD0ke01FTV9MSU1JVF9SQVd9IG1heSBiZSBsb3cg
Zm9yICROX1RFUk0gdGVybWluYWxzIChydWxlIG9mIHRodW1iOiDiiaU1MDBtIGVhY2gpLiBDb25z
aWRlciByYWlzaW5nIGl0IGluIC5lbnYuIiAiTUVNX0xJTUlUPSR7TUVNX0xJTUlUX1JBV30gcG9k
ZSBzZXIgYmFpeG8gcGFyYSAkTl9URVJNIHRlcm1pbmFpcyAocmVncmE6IOKJpTUwMG0gY2FkYSku
IENvbnNpZGVyZSBhdW1lbnRhciBubyAuZW52LiIpIgpmaQoKIyBJZGVtcG90ZW5jeTogaWYgZnVs
bHkgaW50YWN0LCBleGl0IHN1Y2Nlc3MKaWYgW1sgLXMgIiRQUkVGSVhfRElSLy5tdF9leGVfcGF0
aCIgJiYgLWYgIiRQUkVGSVhfRElSLy5tdF9wcmVmaXhfcmVhZHkiIF1dOyB0aGVuCiAgbG9jYWxf
ZXhlX2hvc3Q9IiIKICBleGVfYz0iJCg8IiRQUkVGSVhfRElSLy5tdF9leGVfcGF0aCIpIgogIGV4
ZV9jPSIke2V4ZV9jLy9cXC8vfSI7IGV4ZV9jPSIke2V4ZV9jI1tBLVphLXpdOn0iCiAgbG9jYWxf
ZXhlX2hvc3Q9IiR7ZXhlX2MvIyIvaG9tZS9tdC9wcmVmaXgvJElEIi8kUFJFRklYX0RJUn0iCiAg
aWYgW1sgLWYgIiRsb2NhbF9leGVfaG9zdCIgXV07IHRoZW4KICAgIG9rICIkKEwgIiRJRCBhbHJl
YWR5IGluc3RhbGxlZCBhbmQgaW50YWN0OyBub3RoaW5nIHRvIGRvIiAiJElEIGrDoSBpbnN0YWxh
ZG8gZSDDrW50ZWdybzsgbmFkYSBhIGZhemVyIikiCiAgICAjIEVuc3VyZSBzdXBlcnZpc29yZCBr
bm93cyBhYm91dCBpdAogICAgaWYgY29udGFpbmVyX3J1bm5pbmc7IHRoZW4KICAgICAgaWYgISBn
cmVwIC1xRiAiW3Byb2dyYW06JElEXSIgIiRTVVBFUlZJU09SX0NPTkYiOyB0aGVuCiAgICAgICAg
d2FybiAiJChMICJwcm9ncmFtIGJsb2NrIG1pc3Npbmc7IHdpbGwgcmVwYWlyIHN1cGVydmlzb3Jk
IGVudHJ5IiAiYmxvY28gZG8gcHJvZ3JhbWEgYXVzZW50ZTsgdm91IHJlcGFyYXIgYSBlbnRyYWRh
IGRvIHN1cGVydmlzb3JkIikiCiAgICAgIGVsc2UKICAgICAgICBkYyBleGVjIC1UIG10IG10LXN2
IHN0YXJ0ICIkSUQiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgICAgICAgZXhpdCAwCiAgICAg
IGZpCiAgICBlbHNlCiAgICAgIGV4aXQgMAogICAgZmkKICBmaQpmaQoKIyBCYXNlIHRlcm1pbmFs
IG11c3QgZXhpc3QgKHdlIGNvcHkgUHJvZ3JhbSBGaWxlcyBmcm9tIGl0KQppZiBbWyAhIC1zICIk
QkFTRV9QUkVGSVgvLm10X2V4ZV9wYXRoIiBdXTsgdGhlbgogIGRpZSAiJChMICJiYXNlIHRlcm1p
bmFsICRCQVNFX0lEIGlzIG5vdCBpbnN0YWxsZWQuIEluc3RhbGwgaXQgZmlyc3QgKG1lbnUgb3B0
aW9uIDIpLiIgInRlcm1pbmFsIGJhc2UgJEJBU0VfSUQgbsOjbyBlc3TDoSBpbnN0YWxhZG8uIElu
c3RhbGUgcHJpbWVpcm8gKG9ww6fDo28gMiBkbyBtZW51KS4iKSIKZmkKCmNvbnRhaW5lcl9ydW5u
aW5nIHx8IGRpZSAiJChMICJjb250YWluZXIgaXMgbm90IHJ1bm5pbmc7IHN0YXJ0IGl0IGZpcnN0
IiAiY29udGFpbmVyIG7Do28gZXN0w6Egcm9kYW5kbzsgaW5pY2llLW8gcHJpbWVpcm8iKSIKCiMg
QmluZC1tb3VudHMgKG1heSB0cmlnZ2VyIGEgcmVjcmVhdGUgbGF0ZXIpCk5FRURfUkVDUkVBVEU9
MAppZiBlbnN1cmVfYmluZF9tb3VudHM7IHRoZW4gTkVFRF9SRUNSRUFURT0xOyBmaQoKIyAtLS0g
MSkgQ3JlYXRlIGhvc3QgcHJlZml4IGRpciAtLS0KbWtkaXIgLXAgIiRQUkVGSVhfRElSIgpjaG93
biAxMDAwOjEwMDAgIiRQUkVGSVhfRElSIgpjaG1vZCA3MDAgIiRQUkVGSVhfRElSIgpvayAiJChM
ICJjcmVhdGVkICRQUkVGSVhfRElSIiAiY3JpYWRvICRQUkVGSVhfRElSIikiCgojIC0tLSAyKSBB
ZGQgdm9sdW1lIHRvIGNvbXBvc2UgKGlkZW1wb3RlbnQpIC0tLQppZiAhIGdyZXAgLXFGICIkVk9M
X0xJTkUiICIkQ09NUE9TRV9GSUxFIjsgdGhlbgogIGNwIC1hICIkQ09NUE9TRV9GSUxFIiAiJENP
TVBPU0VfRklMRS5iYWsuJChkYXRlICslWSVtJWQlSCVNJVMpIgogICMgSW5zZXJ0IGFmdGVyIHRo
ZSBsYXN0IHByZWZpeCB2b2x1bWUgb3IgYWZ0ZXIgaW5zdGFsbGVycwogIGlmIGdyZXAgLXEgJ3By
ZWZpeC1tdCcgIiRDT01QT1NFX0ZJTEUiOyB0aGVuCiAgICAjIGFwcGVuZCBhZnRlciB0aGUgbGFz
dCAuL2RhdGEvcHJlZml4LSBsaW5lIGluc2lkZSB2b2x1bWVzCiAgICBhd2sgLXYgbGluZT0iICAg
ICAgLSAkVk9MX0xJTkUiICcKICAgICAgL3ByZWZpeC0uKjpcL2hvbWVcL210XC9wcmVmaXhcLy8g
eyBsYXN0PU5SIH0KICAgICAgeyBsaW5lc1tOUl09JDAgfQogICAgICBFTkQgewogICAgICAgIGZv
ciAoaT0xOyBpPD1OUjsgaSsrKSB7CiAgICAgICAgICBwcmludCBsaW5lc1tpXQogICAgICAgICAg
aWYgKGk9PWxhc3QpIHByaW50IGxpbmUKICAgICAgICB9CiAgICAgIH0KICAgICcgIiRDT01QT1NF
X0ZJTEUiID4gIiRDT01QT1NFX0ZJTEUudG1wIgogIGVsc2UKICAgIGNwICIkQ09NUE9TRV9GSUxF
IiAiJENPTVBPU0VfRklMRS50bXAiCiAgICBzZWQgLWkgIi9pbnN0YWxsZXJzOlwvaG9tZVwvbXRc
L2luc3RhbGxlcnMvYVxcICAgICAgLSAkVk9MX0xJTkUiICIkQ09NUE9TRV9GSUxFLnRtcCIKICBm
aQogIGdyZXAgLXFGICIkVk9MX0xJTkUiICIkQ09NUE9TRV9GSUxFLnRtcCIgfHwgeyBybSAtZiAi
JENPTVBPU0VfRklMRS50bXAiOyBkaWUgIiQoTCAiY291bGQgbm90IGFkZCB0aGUgdm9sdW1lIHRv
IGRvY2tlci1jb21wb3NlLnltbCIgIm7Do28gY29uc2VndWkgYWRpY2lvbmFyIG8gdm9sdW1lIGFv
IGRvY2tlci1jb21wb3NlLnltbCIpIjsgfQogIGFwbGljYXJfY29tcG9zZSAiJENPTVBPU0VfRklM
RS50bXAiCiAgTkVFRF9SRUNSRUFURT0xCiAgb2sgIiQoTCAidm9sdW1lIGFkZGVkIHRvIGRvY2tl
ci1jb21wb3NlLnltbCIgInZvbHVtZSBhZGljaW9uYWRvIGFvIGRvY2tlci1jb21wb3NlLnltbCIp
IgogIGVjaG8gIiAgJChMICJOT1RFOiB0byByZXZlcnQsIHJlbW92ZSB0aGUgbGluZTogJFZPTF9M
SU5FIiAiTk9UQTogcGFyYSByZXZlcnRlciwgcmVtb3ZhIGEgbGluaGE6ICRWT0xfTElORSIpIgpl
bHNlCiAgb2sgIiQoTCAidm9sdW1lIGFscmVhZHkgcHJlc2VudCIgInZvbHVtZSBqw6EgcHJlc2Vu
dGUiKSIKZmkKCiMgLS0tIDMpIEFkZCBbcHJvZ3JhbTppZF0gdG8gc3VwZXJ2aXNvcmQuY29uZiAo
aWRlbXBvdGVudCkgLS0tCmlmICEgZ3JlcCAtcUYgIltwcm9ncmFtOiRJRF0iICIkU1VQRVJWSVNP
Ul9DT05GIjsgdGhlbgogIGNwIC1hICIkU1VQRVJWSVNPUl9DT05GIiAiJFNVUEVSVklTT1JfQ09O
Ri5iYWsuJChkYXRlICslWSVtJWQlSCVNJVMpIgogICMgRmluZCBwcmlvcml0eSBvZiBiYXNlIGFu
ZCB1c2UgYmFzZSsxMCBmb3IgbmV3IG9uZSAob3IgbWF4KzEwKQogIGJhc2VfcHJpbz0iJChhd2sg
LXYgYj0iJEJBU0VfSUQiICcKICAgICQwIH4gIl5cXFtwcm9ncmFtOiIgYiAiXFxdIiB7IGluYj0x
OyBuZXh0IH0KICAgIGluYiAmJiAvXnByaW9yaXR5PS8geyBzdWIoL3ByaW9yaXR5PS8sIiIpOyBw
cmludDsgZXhpdCB9CiAgJyAiJFNVUEVSVklTT1JfQ09ORiIpIgogIGJhc2VfcHJpbz0iJHtiYXNl
X3ByaW86LTUwfSIKICBuZXdfcHJpbz0kKChiYXNlX3ByaW8gKyAxMCArICQoZ3JlcCAtYyAnXlxb
cHJvZ3JhbTptdCcgIiRTVVBFUlZJU09SX0NPTkYiIHx8IGVjaG8gMCkpKQogIGNhdCA+PiAiJFNV
UEVSVklTT1JfQ09ORiIgPDxFT0YKCltwcm9ncmFtOiRJRF0KY29tbWFuZD0vb3B0L210L2Jpbi9y
dW4tdGVybWluYWwgJElECmVudmlyb25tZW50PURJU1BMQVk9Ijo5OSIKcHJpb3JpdHk9JG5ld19w
cmlvCmF1dG9yZXN0YXJ0PXRydWUKc3RhcnRzZWNzPTE1CnN0YXJ0cmV0cmllcz0xMApzdG9wc2ln
bmFsPVRFUk0Kc3RvcHdhaXRzZWNzPTYwCnN0b3Bhc2dyb3VwPXRydWUKa2lsbGFzZ3JvdXA9dHJ1
ZQpyZWRpcmVjdF9zdGRlcnI9dHJ1ZQpzdGRvdXRfbG9nZmlsZT0vZGV2L3N0ZG91dApzdGRvdXRf
bG9nZmlsZV9tYXhieXRlcz0wCkVPRgogIG9rICIkKEwgImFkZGVkIFtwcm9ncmFtOiRJRF0gdG8g
c3VwZXJ2aXNvcmQuY29uZiIgImFkaWNpb25hZG8gW3Byb2dyYW06JElEXSBhbyBzdXBlcnZpc29y
ZC5jb25mIikiCiAgZWNobyAiICAkKEwgIk5PVEU6IHRvIHJldmVydCwgcmVtb3ZlIHRoZSBbcHJv
Z3JhbTokSURdIGJsb2NrIGZyb20gc3VwZXJ2aXNvcmQuY29uZiIgIk5PVEE6IHBhcmEgcmV2ZXJ0
ZXIsIHJlbW92YSBvIGJsb2NvIFtwcm9ncmFtOiRJRF0gZG8gc3VwZXJ2aXNvcmQuY29uZiIpIgpl
bHNlCiAgb2sgIiQoTCAic3VwZXJ2aXNvcmQgcHJvZ3JhbSBibG9jayBhbHJlYWR5IHByZXNlbnQi
ICJibG9jbyBkbyBwcm9ncmFtYSBubyBzdXBlcnZpc29yZCBqw6EgcHJlc2VudGUiKSIKZmkKCiMg
LS0tIDQpIFdpbmUgcHJlZml4IGZyb20gc2NyYXRjaCAoTkVWRVIgY29weSB3aG9sZSBwcmVmaXgp
IC0tLQppZiBbWyAhIC1mICIkUFJFRklYX0RJUi8ubXRfcHJlZml4X3JlYWR5IiBdXTsgdGhlbgog
IGxvZyBJTkZPICIkKEwgImNyZWF0aW5nIFdpbmUgcHJlZml4IGZyb20gc2NyYXRjaCAod2luZWJv
b3QgLS1pbml0KSIgImNyaWFuZG8gcHJlZml4byBXaW5lIGRvIHplcm8gKHdpbmVib290IC0taW5p
dCkiKSIKICAjIEVuc3VyZSB0aGUgZW1wdHkgZGlyIGlzIG1vdW50ZWQ7IGlmIHZvbHVtZSB3YXMg
anVzdCBhZGRlZCB3ZSBtdXN0IHJlY3JlYXRlIGZpcnN0CiAgaWYgKCggTkVFRF9SRUNSRUFURSAp
KTsgdGhlbgogICAgd2FybiAiJChMICJyZWNyZWF0aW5nIGNvbnRhaW5lciB0byBwaWNrIHVwIG5l
dyB2b2x1bWUgKG5vVk5DIGRyb3BzIH4zMHMpIiAicmVjcmlhbmRvIGNvbnRhaW5lciBwYXJhIHBl
Z2FyIG8gbm92byB2b2x1bWUgKG5vVk5DIGNhaSB+MzBzKSIpIgogICAgZGMgdXAgLWQgLS1mb3Jj
ZS1yZWNyZWF0ZSA+L2Rldi9udWxsIDI+JjEgfHwgZGllICIkKEwgImNvbXBvc2UgdXAgLS1mb3Jj
ZS1yZWNyZWF0ZSBmYWlsZWQiICJjb21wb3NlIHVwIC0tZm9yY2UtcmVjcmVhdGUgZmFsaG91Iiki
CiAgICBORUVEX1JFQ1JFQVRFPTAKICAgICMgd2FpdCBmb3Igc3VwZXJ2aXNvcgogICAgZm9yIGkg
aW4gJChzZXEgMSAzMCk7IGRvCiAgICAgIGRjIGV4ZWMgLVQgbXQgdGVzdCAtUyAvdG1wL3N1cGVy
dmlzb3Iuc29jayA+L2Rldi9udWxsIDI+JjEgJiYgYnJlYWsKICAgICAgc2xlZXAgMgogICAgZG9u
ZQogIGZpCgogIGRjIGV4ZWMgLVQgLWUgV0lORVBSRUZJWD0iL2hvbWUvbXQvcHJlZml4LyRJRCIg
LWUgV0lORUFSQ0g9d2luNjQgXAogICAgLWUgV0lORURMTE9WRVJSSURFUz0ibXNjb3JlZSxtc2h0
bWw9ZDt3aW5lbWVudWJ1aWxkZXIuZXhlPWQiIFwKICAgIG10IHRpbWVvdXQgMzAwIHdpbmVib290
IC0taW5pdCBcCiAgICB8fCBkaWUgIiQoTCAid2luZWJvb3QgLS1pbml0IGZhaWxlZCBmb3IgJElE
IiAid2luZWJvb3QgLS1pbml0IGZhbGhvdSBwYXJhICRJRCIpIgoKICBkYyBleGVjIC1UIC1lIFdJ
TkVQUkVGSVg9Ii9ob21lL210L3ByZWZpeC8kSUQiIFwKICAgIG10IHRpbWVvdXQgNjAgd2luZSBy
ZWcgYWRkICdIS0NVXFNvZnR3YXJlXFdpbmUnIC92IFZlcnNpb24gL2Qgd2luMTEgL2YgPi9kZXYv
bnVsbCAyPiYxIHx8IHRydWUKCiAgZGMgZXhlYyAtVCAtZSBXSU5FUFJFRklYPSIvaG9tZS9tdC9w
cmVmaXgvJElEIiBtdCB3aW5lc2VydmVyIC1rID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgdG91
Y2ggIiRQUkVGSVhfRElSLy5tdF9wcmVmaXhfcmVhZHkiCiAgY2hvd24gMTAwMDoxMDAwICIkUFJF
RklYX0RJUi8ubXRfcHJlZml4X3JlYWR5IgogIG9rICIkKEwgIldpbmUgcHJlZml4IHJlYWR5IiAi
cHJlZml4byBXaW5lIHByb250byIpIgplbHNlCiAgb2sgIiQoTCAiV2luZSBwcmVmaXggYWxyZWFk
eSBtYXJrZWQgcmVhZHkiICJwcmVmaXhvIFdpbmUgasOhIG1hcmNhZG8gY29tbyBwcm9udG8iKSIK
ICBpZiAoKCBORUVEX1JFQ1JFQVRFICkpOyB0aGVuCiAgICB3YXJuICIkKEwgInJlY3JlYXRpbmcg
Y29udGFpbmVyIChub1ZOQyBkcm9wcyB+MzBzKSIgInJlY3JpYW5kbyBjb250YWluZXIgKG5vVk5D
IGNhaSB+MzBzKSIpIgogICAgZGMgdXAgLWQgLS1mb3JjZS1yZWNyZWF0ZSA+L2Rldi9udWxsIDI+
JjEgfHwgZGllICIkKEwgImNvbXBvc2UgdXAgZmFpbGVkIiAiY29tcG9zZSB1cCBmYWxob3UiKSIK
ICAgIE5FRURfUkVDUkVBVEU9MAogICAgZm9yIGkgaW4gJChzZXEgMSAzMCk7IGRvCiAgICAgIGRj
IGV4ZWMgLVQgbXQgdGVzdCAtUyAvdG1wL3N1cGVydmlzb3Iuc29jayA+L2Rldi9udWxsIDI+JjEg
JiYgYnJlYWsKICAgICAgc2xlZXAgMgogICAgZG9uZQogIGZpCmZpCgojIC0tLSA1KSBDb3B5IG9u
bHkgUHJvZ3JhbSBGaWxlcy9NZXRhVHJhZGVyKiBmcm9tIGJhc2UgLS0tCmlmIFtbICEgLXMgIiRQ
UkVGSVhfRElSLy5tdF9leGVfcGF0aCIgXV07IHRoZW4KICBsb2cgSU5GTyAiJChMICJjb3B5aW5n
IE1ldGFUcmFkZXIgcHJvZ3JhbSBmaWxlcyBmcm9tICRCQVNFX0lEIChzdG9wIGJhc2UgZmlyc3Qp
IiAiY29waWFuZG8gYXJxdWl2b3MgZG8gTWV0YVRyYWRlciBkZSAkQkFTRV9JRCAocGFybyBhIGJh
c2UgYW50ZXMpIikiCiAgZGMgZXhlYyAtVCBtdCBtdC1zdiBzdG9wICIkQkFTRV9JRCIgPi9kZXYv
bnVsbCAyPiYxIHx8IHRydWUKICBzbGVlcCAzCgogICMgTG9jYXRlIHNvdXJjZSBQcm9ncmFtIEZp
bGVzIGZvbGRlciBvbiBob3N0CiAgc3JjX210PSIiCiAgc3JjX210PSIkKGZpbmQgIiRCQVNFX1BS
RUZJWC9kcml2ZV9jIiAtbWF4ZGVwdGggNCAtdHlwZSBkIFwoIC1pbmFtZSAnTWV0YVRyYWRlciA1
JyAtbyAtaW5hbWUgJ01ldGFUcmFkZXIgNCcgLW8gLWluYW1lICdNZXRhVHJhZGVyKicgXCkgXAog
ICAgISAtcGF0aCAnKi93aW5kb3dzLyonIDI+L2Rldi9udWxsIHwgaGVhZCAtMSB8fCB0cnVlKSIK
ICBpZiBbWyAteiAiJHNyY19tdCIgXV07IHRoZW4KICAgIGRjIGV4ZWMgLVQgbXQgbXQtc3Ygc3Rh
cnQgIiRCQVNFX0lEIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogICAgZGllICIkKEwgImNvdWxk
IG5vdCBmaW5kIE1ldGFUcmFkZXIgZm9sZGVyIHVuZGVyICRCQVNFX1BSRUZJWC9kcml2ZV9jIiAi
bsOjbyBhY2hlaSBwYXN0YSBNZXRhVHJhZGVyIGVtICRCQVNFX1BSRUZJWC9kcml2ZV9jIikiCiAg
ZmkKCiAgIyBEZXN0aW5hdGlvbjogc2FtZSByZWxhdGl2ZSBwYXRoIHVuZGVyIG5ldyBwcmVmaXgs
IHdpdGggYSBzdWZmaXggdG8gYXZvaWQgbXV0ZXggY29sbGlzaW9ucwogIHJlbD0iJHtzcmNfbXQj
IiRCQVNFX1BSRUZJWC8ifSIKICBkZXN0X3BhcmVudD0iJFBSRUZJWF9ESVIvJChkaXJuYW1lICIk
cmVsIikiCiAgYmFzZV9uYW1lPSIkKGJhc2VuYW1lICIkc3JjX210IikiCiAgZGVzdF9uYW1lPSIk
e2Jhc2VfbmFtZX0gLSAke0lEfSIKICBkZXN0X210PSIkZGVzdF9wYXJlbnQvJGRlc3RfbmFtZSIK
ICBta2RpciAtcCAiJGRlc3RfcGFyZW50IgoKICAjIENvcHkgdG9sZXJhdGluZyBldmFwb3JhdGlu
ZyBmaWxlcwogICgKICAgIHNldCArZQogICAgY3AgLWEgIiRzcmNfbXQiICIkZGVzdF9tdCIgMj4v
ZGV2L251bGwgfHwgdHJ1ZQogICAgIyBzZWNvbmQgcGFzcyBmb3IgYW55dGhpbmcgdGhhdCBhcHBl
YXJlZAogICAgcnN5bmMgLWEgLS1pZ25vcmUtZXJyb3JzICIkc3JjX210LyIgIiRkZXN0X210LyIg
Mj4vZGV2L251bGwgfHwgXAogICAgICBjcCAtYSAiJHNyY19tdC8uIiAiJGRlc3RfbXQvIiAyPi9k
ZXYvbnVsbCB8fCB0cnVlCiAgKQogIGZpbmQgIiRQUkVGSVhfRElSL2RyaXZlX2MiIFwoICEgLXVp
ZCAxMDAwIC1vICEgLWdpZCAxMDAwIFwpIC1leGVjIGNob3duIC1oIDEwMDA6MTAwMCB7fSArIDI+
L2Rldi9udWxsIHx8IHRydWUKCiAgIyBGaW5kIHRoZSBleGUgaW5zaWRlIGRlc3QKICBleGVfbmFt
ZT0idGVybWluYWw2NC5leGUiCiAgW1sgIiRUSVBPIiA9PSAibXQ0IiBdXSAmJiBleGVfbmFtZT0i
dGVybWluYWwuZXhlIgogIGZvdW5kPSIkKGZpbmQgIiRkZXN0X210IiAtbWF4ZGVwdGggMyAtdHlw
ZSBmIC1pbmFtZSAiJGV4ZV9uYW1lIiAtcHJpbnQgLXF1aXQgMj4vZGV2L251bGwgfHwgdHJ1ZSki
CiAgaWYgW1sgLXogIiRmb3VuZCIgJiYgIiRUSVBPIiA9PSAibXQ0IiBdXTsgdGhlbgogICAgZm91
bmQ9IiQoZmluZCAiJGRlc3RfbXQiIC1tYXhkZXB0aCAzIC10eXBlIGYgLWluYW1lICd0ZXJtaW5h
bDY0LmV4ZScgLXByaW50IC1xdWl0IDI+L2Rldi9udWxsIHx8IHRydWUpIgogIGZpCiAgaWYgW1sg
LXogIiRmb3VuZCIgXV07IHRoZW4KICAgIGRjIGV4ZWMgLVQgbXQgbXQtc3Ygc3RhcnQgIiRCQVNF
X0lEIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQogICAgZGllICIkKEwgImV4ZWN1dGFibGUgbm90
IGZvdW5kIGFmdGVyIGNvcHkgaW4gJGRlc3RfbXQiICJleGVjdXTDoXZlbCBuw6NvIGVuY29udHJh
ZG8gYXDDs3MgY8OzcGlhIGVtICRkZXN0X210IikiCiAgZmkKCiAgIyBDb250YWluZXIgcGF0aCBm
b3IgbWFya2VyCiAgY29udF9wYXRoPSIke2ZvdW5kLyMiJFBSRUZJWF9ESVIiL1wvaG9tZVwvbXRc
L3ByZWZpeFwvJElEfSIKICBwcmludGYgJyVzXG4nICIkY29udF9wYXRoIiA+ICIkUFJFRklYX0RJ
Ui8ubXRfZXhlX3BhdGgiCiAgY2hvd24gMTAwMDoxMDAwICIkUFJFRklYX0RJUi8ubXRfZXhlX3Bh
dGgiCiAgY2htb2QgNzAwICIkUFJFRklYX0RJUiIKCiAgIyBSZXN0YXJ0IGJhc2UKICBkYyBleGVj
IC1UIG10IG10LXN2IHN0YXJ0ICIkQkFTRV9JRCIgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBv
ayAiJChMICJwcm9ncmFtIGZpbGVzIGNvcGllZDsgbWFya2VyIOKGkiAkY29udF9wYXRoIiAiYXJx
dWl2b3MgY29waWFkb3M7IG1hcmNhZG9yIOKGkiAkY29udF9wYXRoIikiCmVsc2UKICBvayAiJChM
ICIubXRfZXhlX3BhdGggYWxyZWFkeSBwcmVzZW50IiAiLm10X2V4ZV9wYXRoIGrDoSBwcmVzZW50
ZSIpIgpmaQoKZmluZCAiJFBSRUZJWF9ESVIiIFwoICEgLXVpZCAxMDAwIC1vICEgLWdpZCAxMDAw
IFwpIC1leGVjIGNob3duIC1oIDEwMDA6MTAwMCB7fSArIDI+L2Rldi9udWxsIHx8IHRydWUKCiMg
LS0tIDYpIFN0YXJ0IHRoZSBuZXcgcHJvZ3JhbSAtLS0KaWYgKCggTkVFRF9SRUNSRUFURSApKTsg
dGhlbgogIHdhcm4gIiQoTCAiZmluYWwgcmVjcmVhdGUgdG8gYXBwbHkgcmVtYWluaW5nIGNoYW5n
ZXMiICJyZWNyaWHDp8OjbyBmaW5hbCBwYXJhIGFwbGljYXIgbXVkYW7Dp2FzIHJlc3RhbnRlcyIp
IgogIGRjIHVwIC1kIC0tZm9yY2UtcmVjcmVhdGUgPi9kZXYvbnVsbCAyPiYxIHx8IGRpZSAiJChM
ICJjb21wb3NlIHVwIGZhaWxlZCIgImNvbXBvc2UgdXAgZmFsaG91IikiCiAgZm9yIGkgaW4gJChz
ZXEgMSAzMCk7IGRvCiAgICBkYyBleGVjIC1UIG10IHRlc3QgLVMgL3RtcC9zdXBlcnZpc29yLnNv
Y2sgPi9kZXYvbnVsbCAyPiYxICYmIGJyZWFrCiAgICBzbGVlcCAyCiAgZG9uZQpmaQoKZGMgZXhl
YyAtVCBtdCBtdC1zdiByZXJlYWQgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKZGMgZXhlYyAtVCBt
dCBtdC1zdiB1cGRhdGUgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKZGMgZXhlYyAtVCBtdCBtdC1z
diBzdGFydCAiJElEIiA+L2Rldi9udWxsIDI+JjEgfHwgdHJ1ZQoKIyBXYWl0IHVwIHRvIH4zIG1p
biBmb3IgUlVOTklORwpzdD0iIgpmb3IgaSBpbiAkKHNlcSAxIDM2KTsgZG8KICBzdD0iJChkYyBl
eGVjIC1UIG10IG10LXN2IHN0YXR1cyAiJElEIiAyPi9kZXYvbnVsbCB8IGhlYWQgLTEgfHwgdHJ1
ZSkiCiAgaWYgW1sgIiRzdCIgPT0gKlJVTk5JTkcqIF1dOyB0aGVuCiAgICBvayAiJChMICIkSUQg
aXMgUlVOTklORyIgIiRJRCBlc3TDoSBSVU5OSU5HIikiCiAgICBleGl0IDAKICBmaQogIHNsZWVw
IDUKZG9uZQoKd2FybiAiJChMICIkSUQgZGlkIG5vdCByZWFjaCBSVU5OSU5HIChsYXN0IHN0YXR1
czogJHN0KSIgIiRJRCBuw6NvIGNoZWdvdSBhIFJVTk5JTkcgKMO6bHRpbW8gc3RhdHVzOiAkc3Qp
IikiCmVjaG8gIiAgLS0tIHJlY2VudCBjb250YWluZXIgbG9nIC0tLSIKZGMgbG9ncyAtLXRhaWwg
NDAgbXQgMj4mMSB8IHRhaWwgLTQwIHx8IHRydWUKZWNobyAiICAtLS0gbXQtZG9ja2VyLmxvZyAt
LS0iCmRjIGV4ZWMgLVQgbXQgdGFpbCAtMzAgL2hvbWUvbXQvbG9ncy9tdC1kb2NrZXIubG9nIDI+
L2Rldi9udWxsIHx8IHRydWUKZXhpdCAxCg==
B64_terminal_add_sh
  chmod 755 "$APP_DIR/scripts/terminal-add.sh"

  # --- terminal-remove.sh ---
  base64 -d > "$APP_DIR/scripts/terminal-remove.sh" <<'B64_terminal_remove_sh'
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIHRlcm1pbmFsLXJlbW92ZS5zaCDigJQgc2FmZWx5IHJlbW92
ZSBhIGR5bmFtaWMgTVQ0L01UNSB0ZXJtaW5hbCBpbnN0YW5jZQojIFVzYWdlOiB0ZXJtaW5hbC1y
ZW1vdmUuc2ggPGlkPiBbLS1mb3JjZV0Kc2V0IC1ldW8gcGlwZWZhaWwKCkFQUF9ESVI9IiR7QVBQ
X0RJUjotL29wdC9tdC1kb2NrZXJ9IgpDT01QT1NFX0ZJTEU9IiRBUFBfRElSL2RvY2tlci1jb21w
b3NlLnltbCIKU1VQRVJWSVNPUl9DT05GPSIkQVBQX0RJUi9kb2NrZXIvc3VwZXJ2aXNvcmQuY29u
ZiIKRU5WX0ZJTEU9IiRBUFBfRElSLy5lbnYiCgpMQU5HX1VJPSJlbiIKW1sgLXIgIiRBUFBfRElS
Ly5sYW5nIiBdXSAmJiBMQU5HX1VJPSIkKDwiJEFQUF9ESVIvLmxhbmciKSIKW1sgIiRMQU5HX1VJ
IiA9PSAicHQiIF1dIHx8IExBTkdfVUk9ImVuIgpMKCkgeyBpZiBbWyAiJExBTkdfVUkiID09ICJw
dCIgXV07IHRoZW4gcHJpbnRmICclcycgIiQyIjsgZWxzZSBwcmludGYgJyVzJyAiJDEiOyBmaTsg
fQoKbG9nKCkgeyBlY2hvICIkKGRhdGUgJyslWS0lbS0lZFQlSDolTTolUyV6JykgWyQxXSBbdGVy
bWluYWwtcmVtb3ZlXSAkeyo6Mn0iOyB9CmRpZSgpIHsgbG9nIEVSUk9SICIkKiI7IGV4aXQgMTsg
fQoKW1sgJEVVSUQgLWVxIDAgXV0gfHwgZGllICIkKEwgInJ1biBhcyByb290IiAiZXhlY3V0ZSBj
b21vIHJvb3QiKSIKCklEPSIkezE6LX0iCkZPUkNFPTAKc2hpZnQgfHwgdHJ1ZQpmb3IgYSBpbiAi
JEAiOyBkbwogIGNhc2UgIiRhIiBpbiAtLWZvcmNlKSBGT1JDRT0xIDs7IGVzYWMKZG9uZQoKW1sg
LW4gIiRJRCIgXV0gfHwgZGllICIkKEwgInVzYWdlOiB0ZXJtaW5hbC1yZW1vdmUgPGlkPiBbLS1m
b3JjZV0iICJ1c286IHRlcm1pbmFsLXJlbW92ZSA8aWQ+IFstLWZvcmNlXSIpIgpbWyAiJElEIiA9
fiBebXRbNDVdW2EtejAtOV17MCwzfSQgXV0gfHwgZGllICIkKEwgImludmFsaWQgaWQ6ICRJRCAo
ZXhwZWN0ZWQgbXQ0LCBtdDUsIG10NWIsIG10NGMsIOKApikiICJpZCBpbnbDoWxpZG86ICRJRCAo
ZXNwZXJhZG8gbXQ0LCBtdDUsIG10NWIsIG10NGMsIOKApikiKSIKCiMgQmFzZSB0ZXJtaW5hbHMg
cmVxdWlyZSAtLWZvcmNlCmlmIFtbICIkSUQiID09ICJtdDQiIHx8ICIkSUQiID09ICJtdDUiIF1d
ICYmICgoIEZPUkNFID09IDAgKSk7IHRoZW4KICBkaWUgIiQoTCAicmVmdXNpbmcgdG8gcmVtb3Zl
IGJhc2UgdGVybWluYWwgJyRJRCcgd2l0aG91dCAtLWZvcmNlIiAicmVjdXNhbmRvIHJlbW92ZXIg
dGVybWluYWwgYmFzZSAnJElEJyBzZW0gLS1mb3JjZSIpIgpmaQoKY29udGFpbmVyX25hbWUoKSB7
CiAgbG9jYWwgbj0iIgogIFtbIC1mICIkRU5WX0ZJTEUiIF1dICYmIG49IiQoZ3JlcCAtRSAnXkNP
TlRBSU5FUl9OQU1FPScgIiRFTlZfRklMRSIgMj4vZGV2L251bGwgfCBoZWFkIC0xIHwgY3V0IC1k
PSAtZjItIHwgdHIgLWQgJ1xyIicpIgogIHByaW50ZiAnJXMnICIke246LW10fSIKfQoKZGMoKSB7
CiAgbG9jYWwgLWEgZj0oLWYgIiRDT01QT1NFX0ZJTEUiKQogICMgZnVsbCBXQVJQIG1vZGU6IGtl
ZXAgdGhlIG92ZXJyaWRlLCBvdGhlcndpc2UgYSByZWNyZWF0ZSB3b3VsZCBsZWF2ZSB0aGUgV0FS
UCBuZXR3b3JrCiAgaWYgW1sgLWYgIiRBUFBfRElSL2RvY2tlci1jb21wb3NlLndhcnAtZnVsbC55
bWwiIF1dICYmIGdyZXAgLXF4ICdNVF9WSUFfV0FSUD10cnVlJyAiJEVOVl9GSUxFIiAyPi9kZXYv
bnVsbDsgdGhlbgogICAgZis9KC1mICIkQVBQX0RJUi9kb2NrZXItY29tcG9zZS53YXJwLWZ1bGwu
eW1sIikKICBmaQogIGVudiAtdSBUWiAtdSBNVF9WSUFfV0FSUCAtdSBXQVJQX0VOQUJMRUQgZG9j
a2VyIGNvbXBvc2UgIiR7ZltAXX0iICIkQCIKfQoKY29udGFpbmVyX3J1bm5pbmcoKSB7CiAgW1sg
IiQoZG9ja2VyIGluc3BlY3QgLWYgJ3t7LlN0YXRlLlJ1bm5pbmd9fScgIiQoY29udGFpbmVyX25h
bWUpIiAyPi9kZXYvbnVsbCkiID09ICJ0cnVlIiBdXQp9CgpQUkVGSVhfRElSPSIkQVBQX0RJUi9k
YXRhL3ByZWZpeC0kSUQiClZPTF9MSU5FPSIuL2RhdGEvcHJlZml4LSRJRDovaG9tZS9tdC9wcmVm
aXgvJElEIgoKaWYgW1sgISAtZCAiJFBSRUZJWF9ESVIiIF1dICYmICEgZ3JlcCAtcUYgIiRWT0xf
TElORSIgIiRDT01QT1NFX0ZJTEUiIDI+L2Rldi9udWxsICYmICEgZ3JlcCAtcUYgIltwcm9ncmFt
OiRJRF0iICIkU1VQRVJWSVNPUl9DT05GIiAyPi9kZXYvbnVsbDsgdGhlbgogIGxvZyBJTkZPICIk
KEwgInRlcm1pbmFsICRJRCBub3QgZm91bmQ7IG5vdGhpbmcgdG8gZG8iICJ0ZXJtaW5hbCAkSUQg
bsOjbyBlbmNvbnRyYWRvOyBuYWRhIGEgZmF6ZXIiKSIKICBleGl0IDAKZmkKCmxvZyBJTkZPICIk
KEwgInJlbW92aW5nIHRlcm1pbmFsICRJRCIgInJlbW92ZW5kbyB0ZXJtaW5hbCAkSUQiKSIKCiMg
MSkgU3RvcCBwcm9ncmFtCmlmIGNvbnRhaW5lcl9ydW5uaW5nOyB0aGVuCiAgZGMgZXhlYyAtVCBt
dCBtdC1zdiBzdG9wICIkSUQiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCiAgc2xlZXAgMgogIGRj
IGV4ZWMgLVQgbXQgbXQtc3YgcmVtb3ZlICIkSUQiID4vZGV2L251bGwgMj4mMSB8fCB0cnVlCmZp
CgojIDIpIFJlbW92ZSBbcHJvZ3JhbTppZF0gZnJvbSBzdXBlcnZpc29yZC5jb25mIChpZGVtcG90
ZW50KQppZiBbWyAtZiAiJFNVUEVSVklTT1JfQ09ORiIgXV0gJiYgZ3JlcCAtcUYgIltwcm9ncmFt
OiRJRF0iICIkU1VQRVJWSVNPUl9DT05GIjsgdGhlbgogIGNwIC1hICIkU1VQRVJWSVNPUl9DT05G
IiAiJFNVUEVSVklTT1JfQ09ORi5iYWsuJChkYXRlICslWSVtJWQlSCVNJVMpIgogICMgRGVsZXRl
IGZyb20gW3Byb2dyYW06SURdIHVwIHRvIChidXQgbm90IGluY2x1ZGluZykgdGhlIG5leHQgW3By
b2dyYW06XSBvciBFT0YKICBhd2sgLXYgaWQ9IiRJRCIgJwogICAgQkVHSU4geyBza2lwPTAgfQog
ICAgJDAgfiAiXlxcW3Byb2dyYW06IiBpZCAiXFxdIiB7IHNraXA9MTsgbmV4dCB9CiAgICBza2lw
ICYmICQwIH4gL15cW3Byb2dyYW06LyB7IHNraXA9MCB9CiAgICAhc2tpcCB7IHByaW50IH0KICAn
ICIkU1VQRVJWSVNPUl9DT05GIiA+ICIkU1VQRVJWSVNPUl9DT05GLnRtcCIgJiYgbXYgIiRTVVBF
UlZJU09SX0NPTkYudG1wIiAiJFNVUEVSVklTT1JfQ09ORiIKICBsb2cgSU5GTyAiJChMICJyZW1v
dmVkIFtwcm9ncmFtOiRJRF0gZnJvbSBzdXBlcnZpc29yZC5jb25mIiAicmVtb3ZpZG8gW3Byb2dy
YW06JElEXSBkbyBzdXBlcnZpc29yZC5jb25mIikiCmZpCgojIFZhbGlkYXRlIGFuIGVkaXRlZCBj
b3B5IG9mIHRoZSBjb21wb3NlIGZpbGUgYW5kIG9ubHkgdGhlbiByZXBsYWNlIHRoZSByZWFsIG9u
ZQphcGxpY2FyX2NvbXBvc2UoKSB7CiAgaWYgISBlbnYgLXUgVFogVk5DX1BBU1NXT1JEPXZhbGlk
YXRpb24gZG9ja2VyIGNvbXBvc2UgLS1wcm9qZWN0LWRpcmVjdG9yeSAiJEFQUF9ESVIiIC1mICIk
MSIgY29uZmlnIC1xOyB0aGVuCiAgICBybSAtZiAiJDEiCiAgICBkaWUgIiQoTCAiZWRpdGVkIGRv
Y2tlci1jb21wb3NlLnltbCBpcyBpbnZhbGlkOyB0aGUgb3JpZ2luYWwgd2FzIGtlcHQiICJvIGRv
Y2tlci1jb21wb3NlLnltbCBlZGl0YWRvIMOpIGludsOhbGlkbzsgbyBvcmlnaW5hbCBmb2kgbWFu
dGlkbyIpIgogIGZpCiAgY2F0ICIkMSIgPiAiJENPTVBPU0VfRklMRSIKICBybSAtZiAiJDEiCn0K
CiMgMykgUmVtb3ZlIHZvbHVtZSBmcm9tIGRvY2tlci1jb21wb3NlLnltbApWT0xVTUVfUkVNT1ZF
RD0wCmlmIFtbIC1mICIkQ09NUE9TRV9GSUxFIiBdXSAmJiBncmVwIC1xRiAiJFZPTF9MSU5FIiAi
JENPTVBPU0VfRklMRSI7IHRoZW4KICBjcCAtYSAiJENPTVBPU0VfRklMRSIgIiRDT01QT1NFX0ZJ
TEUuYmFrLiQoZGF0ZSArJVklbSVkJUglTSVTKSIKICBncmVwIC12RiAiJFZPTF9MSU5FIiAiJENP
TVBPU0VfRklMRSIgPiAiJENPTVBPU0VfRklMRS50bXAiCiAgYXBsaWNhcl9jb21wb3NlICIkQ09N
UE9TRV9GSUxFLnRtcCIKICBWT0xVTUVfUkVNT1ZFRD0xCiAgbG9nIElORk8gIiQoTCAicmVtb3Zl
ZCB2b2x1bWUgZnJvbSBkb2NrZXItY29tcG9zZS55bWwiICJ2b2x1bWUgcmVtb3ZpZG8gZG8gZG9j
a2VyLWNvbXBvc2UueW1sIikiCmZpCgojIDQpIERlbGV0ZSBwcmVmaXggZGF0YQppZiBbWyAtZCAi
JFBSRUZJWF9ESVIiIF1dOyB0aGVuCiAgcm0gLXJmIC0tb25lLWZpbGUtc3lzdGVtIC0tICIkUFJF
RklYX0RJUiIKICBsb2cgSU5GTyAiJChMICJkZWxldGVkICRQUkVGSVhfRElSIiAiYXBhZ2FkbyAk
UFJFRklYX0RJUiIpIgpmaQoKIyA1KSBSZWNyZWF0ZSBpZiB2b2x1bWUgY2hhbmdlZCAocmVxdWly
ZWQgZm9yIGNvbXBvc2Ugdm9sdW1lIHJlbW92YWwpCmlmICgoIFZPTFVNRV9SRU1PVkVEICkpOyB0
aGVuCiAgbG9nIElORk8gIiQoTCAicmVjcmVhdGluZyBjb250YWluZXIgKHZvbHVtZSBjaGFuZ2U7
IG5vVk5DIHdpbGwgZHJvcCB+MzBzKSIgInJlY3JpYW5kbyBjb250YWluZXIgKG11ZGFuw6dhIGRl
IHZvbHVtZTsgbm9WTkMgY2FpIH4zMHMpIikiCiAgZGMgdXAgLWQgLS1mb3JjZS1yZWNyZWF0ZSAt
LXJlbW92ZS1vcnBoYW5zID4vZGV2L251bGwgMj4mMSB8fCBkaWUgIiQoTCAiY29tcG9zZSB1cCBm
YWlsZWQiICJjb21wb3NlIHVwIGZhbGhvdSIpIgogIHNsZWVwIDUKZWxzZQogIGlmIGNvbnRhaW5l
cl9ydW5uaW5nOyB0aGVuCiAgICBkYyBleGVjIC1UIG10IG10LXN2IHJlcmVhZCA+L2Rldi9udWxs
IDI+JjEgfHwgdHJ1ZQogICAgZGMgZXhlYyAtVCBtdCBtdC1zdiB1cGRhdGUgPi9kZXYvbnVsbCAy
PiYxIHx8IHRydWUKICBmaQpmaQoKIyA2KSBWYWxpZGF0ZSByZW1haW5pbmcgdGVybWluYWxzIHN0
aWxsIFJVTk5JTkcKaWYgY29udGFpbmVyX3J1bm5pbmc7IHRoZW4KICB3aGlsZSBJRlM9IHJlYWQg
LXIgLWQgJycgcmVtYWluaW5nOyBkbwogICAgcmlkPSIke3JlbWFpbmluZyMjKi9wcmVmaXgtfSIK
ICAgIFtbICIkcmlkIiA9PSAiJElEIiBdXSAmJiBjb250aW51ZQogICAgc3Q9IiQoZGMgZXhlYyAt
VCBtdCBtdC1zdiBzdGF0dXMgIiRyaWQiIDI+L2Rldi9udWxsIHwgaGVhZCAtMSB8fCB0cnVlKSIK
ICAgIGlmIFtbICIkc3QiICE9ICpSVU5OSU5HKiAmJiAiJHN0IiAhPSAqU1RBUlRJTkcqIF1dOyB0
aGVuCiAgICAgIGxvZyBXQVJOICIkKEwgIiRyaWQgc3RhdHVzOiAkc3QgKGV4cGVjdGVkIFJVTk5J
TkcpIiAiJHJpZCBzdGF0dXM6ICRzdCAoZXNwZXJhZG8gUlVOTklORykiKSIKICAgIGVsc2UKICAg
ICAgbG9nIElORk8gIiRyaWQ6IE9LIgogICAgZmkKICBkb25lIDwgPChmaW5kICIkQVBQX0RJUi9k
YXRhIiAtbWF4ZGVwdGggMSAtdHlwZSBkIC1uYW1lICdwcmVmaXgtKicgLXByaW50MCAyPi9kZXYv
bnVsbCkKZmkKCmxvZyBJTkZPICIkKEwgInRlcm1pbmFsICRJRCByZW1vdmVkIiAidGVybWluYWwg
JElEIHJlbW92aWRvIikiCg==
B64_terminal_remove_sh
  chmod 755 "$APP_DIR/scripts/terminal-remove.sh"

  # --- terminal-list.sh ---
  base64 -d > "$APP_DIR/scripts/terminal-list.sh" <<'B64_terminal_list_sh'
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIHRlcm1pbmFsLWxpc3Quc2gg4oCUIGxpc3QgYWxsIE1UNC9N
VDUgdGVybWluYWwgaW5zdGFuY2VzCnNldCAtZXVvIHBpcGVmYWlsCgpBUFBfRElSPSIke0FQUF9E
SVI6LS9vcHQvbXQtZG9ja2VyfSIKQ09NUE9TRV9GSUxFPSIkQVBQX0RJUi9kb2NrZXItY29tcG9z
ZS55bWwiCkVOVl9GSUxFPSIkQVBQX0RJUi8uZW52IgoKTEFOR19VST0iZW4iCltbIC1yICIkQVBQ
X0RJUi8ubGFuZyIgXV0gJiYgTEFOR19VST0iJCg8IiRBUFBfRElSLy5sYW5nIikiCltbICIkTEFO
R19VSSIgPT0gInB0IiBdXSB8fCBMQU5HX1VJPSJlbiIKTCgpIHsgaWYgW1sgIiRMQU5HX1VJIiA9
PSAicHQiIF1dOyB0aGVuIHByaW50ZiAnJXMnICIkMiI7IGVsc2UgcHJpbnRmICclcycgIiQxIjsg
Zmk7IH0KCmNvbnRhaW5lcl9uYW1lKCkgewogIGxvY2FsIG49IiIKICBbWyAtZiAiJEVOVl9GSUxF
IiBdXSAmJiBuPSIkKGdyZXAgLUUgJ15DT05UQUlORVJfTkFNRT0nICIkRU5WX0ZJTEUiIDI+L2Rl
di9udWxsIHwgaGVhZCAtMSB8IGN1dCAtZD0gLWYyLSB8IHRyIC1kICdcciInKSIKICBwcmludGYg
JyVzJyAiJHtuOi1tdH0iCn0KCmRjKCkgewogIGVudiAtdSBUWiBkb2NrZXIgY29tcG9zZSAtZiAi
JENPTVBPU0VfRklMRSIgIiRAIgp9Cgpjb250YWluZXJfcnVubmluZygpIHsKICBsb2NhbCBjbjsg
Y249IiQoY29udGFpbmVyX25hbWUpIgogIFtbICIkKGRvY2tlciBpbnNwZWN0IC1mICd7ey5TdGF0
ZS5SdW5uaW5nfX0nICIkY24iIDI+L2Rldi9udWxsKSIgPT0gInRydWUiIF1dCn0KCiMgQ291bnQg
RUFzIC8gaW5kaWNhdG9ycyAvIHNldHMgaW5zaWRlIGEgaG9zdCBwcmVmaXgKY291bnRfbXFsKCkg
ewogIGxvY2FsIGhvc3RfcHJlZml4PSIkMSIgaWQ9IiQyIiBraW5kPSIkMyIKICBsb2NhbCBtYXJr
ZXI9IiRob3N0X3ByZWZpeC8ubXRfZXhlX3BhdGgiIGV4ZV9jIGV4ZV9oIGRpciBtcWwKICBsb2Nh
bCAtYSBwYXRzCiAgW1sgLXMgIiRtYXJrZXIiIF1dIHx8IHsgcHJpbnRmICcwJzsgcmV0dXJuOyB9
CiAgZXhlX2M9IiQoPCIkbWFya2VyIikiCiAgZXhlX2M9IiR7ZXhlX2MvL1xcLy99IgogIGV4ZV9j
PSIke2V4ZV9jI1tBLVphLXpdOn0iCiAgZXhlX2g9IiR7ZXhlX2MvIyIvaG9tZS9tdC9wcmVmaXgv
JGlkIi8kaG9zdF9wcmVmaXh9IgogIFtbIC1mICIkZXhlX2giIF1dIHx8IHsgcHJpbnRmICcwJzsg
cmV0dXJuOyB9CiAgZGlyPSIkKGRpcm5hbWUgIiRleGVfaCIpIgogIGlmIFtbICIkaWQiID09IG10
NCogXV07IHRoZW4gbXFsPSJNUUw0IjsgZWxzZSBtcWw9Ik1RTDUiOyBmaQogIGNhc2UgIiRraW5k
IiBpbgogICAgRXhwZXJ0cykKICAgICAgaWYgW1sgIiRpZCIgPT0gbXQ0KiBdXTsgdGhlbiBwYXRz
PSgtaW5hbWUgJyouZXg0JyAtbyAtaW5hbWUgJyoubXE0JykKICAgICAgZWxzZSBwYXRzPSgtaW5h
bWUgJyouZXg1JyAtbyAtaW5hbWUgJyoubXE1Jyk7IGZpCiAgICAgIGZpbmQgIiRkaXIvJG1xbC9F
eHBlcnRzIiAtbWF4ZGVwdGggMSAtdHlwZSBmIFwoICIke3BhdHNbQF19IiBcKSAyPi9kZXYvbnVs
bCB8IHdjIC1sIHx8IHRydWUKICAgICAgOzsKICAgIEluZGljYXRvcnMpCiAgICAgIGlmIFtbICIk
aWQiID09IG10NCogXV07IHRoZW4gcGF0cz0oLWluYW1lICcqLmV4NCcgLW8gLWluYW1lICcqLm1x
NCcpCiAgICAgIGVsc2UgcGF0cz0oLWluYW1lICcqLmV4NScgLW8gLWluYW1lICcqLm1xNScpOyBm
aQogICAgICBmaW5kICIkZGlyLyRtcWwvSW5kaWNhdG9ycyIgLW1heGRlcHRoIDEgLXR5cGUgZiBc
KCAiJHtwYXRzW0BdfSIgXCkgMj4vZGV2L251bGwgfCB3YyAtbCB8fCB0cnVlCiAgICAgIDs7CiAg
ICBQcmVzZXRzKQogICAgICBmaW5kICIkZGlyLyRtcWwvUHJlc2V0cyIgLW1heGRlcHRoIDEgLXR5
cGUgZiAtaW5hbWUgJyouc2V0JyAyPi9kZXYvbnVsbCB8IHdjIC1sIHx8IHRydWUKICAgICAgOzsK
ICAgICopIHByaW50ZiAnMCcgOzsKICBlc2FjCn0KCm1haW4oKSB7CiAgaWYgW1sgISAtZCAiJEFQ
UF9ESVIvZGF0YSIgXV07IHRoZW4KICAgIGVjaG8gIiQoTCAiTm8gZGF0YSBkaXJlY3RvcnkgKGJh
c2Ugbm90IGluc3RhbGxlZCkuIiAiU2VtIGRpcmV0w7NyaW8gZGF0YSAoYmFzZSBuw6NvIGluc3Rh
bGFkYSkuIikiCiAgICBleGl0IDEKICBmaQoKICBsb2NhbCBwcmVmaXhlcz0oKSBwIGlkIHRpcG8g
c3RhdHVzIGV4ZSBzaXplIGVhcyBpbmRzIHNldHMKICB3aGlsZSBJRlM9IHJlYWQgLXIgLWQgJycg
cDsgZG8KICAgIHByZWZpeGVzKz0oIiRwIikKICBkb25lIDwgPChmaW5kICIkQVBQX0RJUi9kYXRh
IiAtbWF4ZGVwdGggMSAtdHlwZSBkIC1uYW1lICdwcmVmaXgtKicgLXByaW50MCAyPi9kZXYvbnVs
bCB8IHNvcnQgLXopCgogIGlmICgoJHsjcHJlZml4ZXNbQF19ID09IDApKTsgdGhlbgogICAgZWNo
byAiJChMICJObyB0ZXJtaW5hbCBwcmVmaXhlcyBmb3VuZC4iICJOZW5odW0gcHJlZml4byBkZSB0
ZXJtaW5hbCBlbmNvbnRyYWRvLiIpIgogICAgZXhpdCAwCiAgZmkKCiAgcHJpbnRmICclLThzICUt
NnMgJS0xMnMgJS0xMHMgJThzICU1cyAlNXMgJTVzICAlc1xuJyBcCiAgICAiSUQiICJUWVBFIiAi
U1RBVFVTIiAiU0laRSIgIkVBcyIgIkluZCIgIlNldHMiICJFWEUiCiAgcHJpbnRmICclc1xuJyAi
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0t
LS0tLS0tLS0tLS0tLS0tLS0tLS0tLS0iCgogIGZvciBwIGluICIke3ByZWZpeGVzW0BdfSI7IGRv
CiAgICBpZD0iJHtwIyMqL3ByZWZpeC19IgogICAgaWYgW1sgIiRpZCIgPT0gbXQ0KiBdXTsgdGhl
biB0aXBvPSJtdDQiOyBlbHNlIHRpcG89Im10NSI7IGZpCgogICAgc3RhdHVzPSLigJQiCiAgICBp
ZiBjb250YWluZXJfcnVubmluZzsgdGhlbgogICAgICBsb2NhbCBsaW5lCiAgICAgIGxpbmU9IiQo
ZGMgZXhlYyAtVCBtdCBtdC1zdiBzdGF0dXMgIiRpZCIgMj4vZGV2L251bGwgfCBoZWFkIC0xIHx8
IHRydWUpIgogICAgICBjYXNlICIkbGluZSIgaW4KICAgICAgICAqUlVOTklORyopICBzdGF0dXM9
IlJVTk5JTkciIDs7CiAgICAgICAgKlNUQVJUSU5HKikgc3RhdHVzPSJTVEFSVElORyIgOzsKICAg
ICAgICAqU1RPUFBFRCopICBzdGF0dXM9IlNUT1BQRUQiIDs7CiAgICAgICAgKkZBVEFMKikgICAg
c3RhdHVzPSJGQVRBTCIgOzsKICAgICAgICAqKSAgICAgICAgICBzdGF0dXM9IlVOS05PV04iIDs7
CiAgICAgIGVzYWMKICAgIGVsc2UKICAgICAgc3RhdHVzPSIoY29udGFpbmVyIG9mZikiCiAgICBm
aQoKICAgIHNpemU9IiQoZHUgLXNoICIkcCIgMj4vZGV2L251bGwgfCBjdXQgLWYxIHx8IGVjaG8g
Jz8nKSIKICAgIGV4ZT0iIgogICAgaWYgW1sgLXMgIiRwLy5tdF9leGVfcGF0aCIgXV07IHRoZW4K
ICAgICAgZXhlPSIkKGJhc2VuYW1lICIkKDwiJHAvLm10X2V4ZV9wYXRoIikiKSIKICAgIGVsc2UK
ICAgICAgZXhlPSIobm90IGluc3RhbGxlZCkiCiAgICBmaQoKICAgIGVhcz0iJChjb3VudF9tcWwg
IiRwIiAiJGlkIiBFeHBlcnRzIHwgdHIgLWQgJyAnKSIKICAgIGluZHM9IiQoY291bnRfbXFsICIk
cCIgIiRpZCIgSW5kaWNhdG9ycyB8IHRyIC1kICcgJykiCiAgICBzZXRzPSIkKGNvdW50X21xbCAi
JHAiICIkaWQiIFByZXNldHMgfCB0ciAtZCAnICcpIgoKICAgIHByaW50ZiAnJS04cyAlLTZzICUt
MTJzICUtMTBzICU1cyAlNXMgJTVzICAlc1xuJyBcCiAgICAgICIkaWQiICIkdGlwbyIgIiRzdGF0
dXMiICIkc2l6ZSIgIiRlYXMiICIkaW5kcyIgIiRzZXRzIiAiJGV4ZSIKICBkb25lCn0KCm1haW4g
IiRAIgo=
B64_terminal_list_sh
  chmod 755 "$APP_DIR/scripts/terminal-list.sh"

  # --- terminal-clean.sh ---
  base64 -d > "$APP_DIR/scripts/terminal-clean.sh" <<'B64_terminal_clean_sh'
IyEvdXNyL2Jpbi9lbnYgYmFzaAojIHRlcm1pbmFsLWNsZWFuLnNoIOKAlCBzZWxlY3RpdmVseSBy
ZW1vdmUgRUFzIC8gaW5kaWNhdG9ycyAvIHNldHMgZnJvbSBhIHRlcm1pbmFsCiMgVXNhZ2U6IHRl
cm1pbmFsLWNsZWFuLnNoIDxpZD4gWy0tZWFzXSBbLS1pbmRpY2F0b3JzXSBbLS1zZXRzXSBbLS1h
bGxdIFstLXllc10Kc2V0IC1ldW8gcGlwZWZhaWwKCkFQUF9ESVI9IiR7QVBQX0RJUjotL29wdC9t
dC1kb2NrZXJ9IgpDT01QT1NFX0ZJTEU9IiRBUFBfRElSL2RvY2tlci1jb21wb3NlLnltbCIKRU5W
X0ZJTEU9IiRBUFBfRElSLy5lbnYiClJPQk9TX0RJUj0iIgpbWyAtZiAiJEFQUF9ESVIvLnJvYm9z
X2RpciIgXV0gJiYgUk9CT1NfRElSPSIkKDwiJEFQUF9ESVIvLnJvYm9zX2RpciIpIgoKTEFOR19V
ST0iZW4iCltbIC1yICIkQVBQX0RJUi8ubGFuZyIgXV0gJiYgTEFOR19VST0iJCg8IiRBUFBfRElS
Ly5sYW5nIikiCltbICIkTEFOR19VSSIgPT0gInB0IiBdXSB8fCBMQU5HX1VJPSJlbiIKTCgpIHsg
aWYgW1sgIiRMQU5HX1VJIiA9PSAicHQiIF1dOyB0aGVuIHByaW50ZiAnJXMnICIkMiI7IGVsc2Ug
cHJpbnRmICclcycgIiQxIjsgZmk7IH0KCmxvZygpIHsgZWNobyAiJChkYXRlICcrJVktJW0tJWRU
JUg6JU06JVMleicpIFskMV0gW3Rlcm1pbmFsLWNsZWFuXSAkeyo6Mn0iOyB9CmRpZSgpIHsgbG9n
IEVSUk9SICIkKiI7IGV4aXQgMTsgfQoKW1sgJEVVSUQgLWVxIDAgXV0gfHwgZGllICIkKEwgInJ1
biBhcyByb290IiAiZXhlY3V0ZSBjb21vIHJvb3QiKSIKCklEPSIkezE6LX0iCltbIC1uICIkSUQi
IF1dIHx8IGRpZSAiJChMICJ1c2FnZTogdGVybWluYWwtY2xlYW4gPGlkPiBbLS1lYXNdIFstLWlu
ZGljYXRvcnNdIFstLXNldHNdIFstLWFsbF0gWy0teWVzXSIgInVzbzogdGVybWluYWwtY2xlYW4g
PGlkPiBbLi4uXSIpIgpbWyAiJElEIiA9fiBebXRbNDVdW2EtejAtOV17MCwzfSQgXV0gfHwgZGll
ICIkKEwgImludmFsaWQgaWQ6ICRJRCIgImlkIGludsOhbGlkbzogJElEIikiCnNoaWZ0CgpET19F
QVM9MCBET19JTkQ9MCBET19TRVRTPTAgWUVTPTAKd2hpbGUgKCgkIykpOyBkbwogIGNhc2UgIiQx
IiBpbgogICAgLS1lYXMpIERPX0VBUz0xIDs7CiAgICAtLWluZGljYXRvcnN8LS1pbmRzKSBET19J
TkQ9MSA7OwogICAgLS1zZXRzKSBET19TRVRTPTEgOzsKICAgIC0tYWxsKSBET19FQVM9MTsgRE9f
SU5EPTE7IERPX1NFVFM9MSA7OwogICAgLS15ZXN8LXkpIFlFUz0xIDs7CiAgICAqKSBkaWUgIiQo
TCAidW5rbm93biBvcHRpb246ICQxIiAib3DDp8OjbyBkZXNjb25oZWNpZGE6ICQxIikiIDs7CiAg
ZXNhYwogIHNoaWZ0CmRvbmUKClBSRUZJWF9ESVI9IiRBUFBfRElSL2RhdGEvcHJlZml4LSRJRCIK
W1sgLWQgIiRQUkVGSVhfRElSIiBdXSB8fCBkaWUgIiQoTCAicHJlZml4IG5vdCBmb3VuZDogJFBS
RUZJWF9ESVIiICJwcmVmaXhvIG7Do28gZW5jb250cmFkbzogJFBSRUZJWF9ESVIiKSIKW1sgLXMg
IiRQUkVGSVhfRElSLy5tdF9leGVfcGF0aCIgXV0gfHwgZGllICIkKEwgIiRJRCBpcyBub3QgZnVs
bHkgaW5zdGFsbGVkICgubXRfZXhlX3BhdGggbWlzc2luZykiICIkSUQgbsOjbyBlc3TDoSBpbnN0
YWxhZG8gcG9yIGNvbXBsZXRvICgubXRfZXhlX3BhdGggYXVzZW50ZSkiKSIKCmNvbnRhaW5lcl9u
YW1lKCkgewogIGxvY2FsIG49IiIKICBbWyAtZiAiJEVOVl9GSUxFIiBdXSAmJiBuPSIkKGdyZXAg
LUUgJ15DT05UQUlORVJfTkFNRT0nICIkRU5WX0ZJTEUiIDI+L2Rldi9udWxsIHwgaGVhZCAtMSB8
IGN1dCAtZD0gLWYyLSB8IHRyIC1kICdcciInKSIKICBwcmludGYgJyVzJyAiJHtuOi1tdH0iCn0K
ZGMoKSB7IGVudiAtdSBUWiBkb2NrZXIgY29tcG9zZSAtZiAiJENPTVBPU0VfRklMRSIgIiRAIjsg
fQpjb250YWluZXJfcnVubmluZygpIHsKICBbWyAiJChkb2NrZXIgaW5zcGVjdCAtZiAne3suU3Rh
dGUuUnVubmluZ319JyAiJChjb250YWluZXJfbmFtZSkiIDI+L2Rldi9udWxsKSIgPT0gInRydWUi
IF1dCn0KCiMgUmVzb2x2ZSBob3N0IHBhdGggb2YgTVFMIGZvbGRlciBmcm9tIG1hcmtlcgptcWxf
YmFzZSgpIHsKICBsb2NhbCBleGVfYyBleGVfaCBkaXIgbXFsCiAgZXhlX2M9IiQoPCIkUFJFRklY
X0RJUi8ubXRfZXhlX3BhdGgiKSIKICBleGVfYz0iJHtleGVfYy8vXFwvL30iCiAgZXhlX2M9IiR7
ZXhlX2MjW0EtWmEtel06fSIKICBleGVfaD0iJHtleGVfYy8jIi9ob21lL210L3ByZWZpeC8kSUQi
LyRQUkVGSVhfRElSfSIKICBbWyAtZiAiJGV4ZV9oIiBdXSB8fCByZXR1cm4gMQogIGRpcj0iJChk
aXJuYW1lICIkZXhlX2giKSIKICBpZiBbWyAiJElEIiA9PSBtdDQqIF1dOyB0aGVuIG1xbD0iTVFM
NCI7IGVsc2UgbXFsPSJNUUw1IjsgZmkKICBwcmludGYgJyVzJyAiJGRpci8kbXFsIgp9CgpNUUw9
IiQobXFsX2Jhc2UpIiB8fCBkaWUgIiQoTCAiY291bGQgbm90IHJlc29sdmUgTVFMIHBhdGggZm9y
ICRJRCIgIm7Do28gZm9pIHBvc3PDrXZlbCByZXNvbHZlciBjYW1pbmhvIE1RTCBkZSAkSUQiKSIK
CiMgQnVpbGQgZmlsZSBsaXN0cyAob25seSB0aGUgYWxsb3dlZCBleHRlbnNpb25zKSwgc29ydGVk
IGJ5IG5hbWUKZGVjbGFyZSAtYSBGSUxFU19FQVM9KCkgRklMRVNfSU5EPSgpIEZJTEVTX1NFVFM9
KCkKaWYgW1sgIiRJRCIgPT0gbXQ0KiBdXTsgdGhlbgogIHdoaWxlIElGUz0gcmVhZCAtciAtZCAn
JyBmOyBkbyBGSUxFU19FQVMrPSgiJGYiKTsgZG9uZSBcCiAgICA8IDwoZmluZCAiJE1RTC9FeHBl
cnRzIiAtbWF4ZGVwdGggMSAtdHlwZSBmIFwoIC1pbmFtZSAnKi5leDQnIC1vIC1pbmFtZSAnKi5t
cTQnIFwpIC1wcmludDAgMj4vZGV2L251bGwgfCBzb3J0IC16KQogIHdoaWxlIElGUz0gcmVhZCAt
ciAtZCAnJyBmOyBkbyBGSUxFU19JTkQrPSgiJGYiKTsgZG9uZSBcCiAgICA8IDwoZmluZCAiJE1R
TC9JbmRpY2F0b3JzIiAtbWF4ZGVwdGggMSAtdHlwZSBmIFwoIC1pbmFtZSAnKi5leDQnIC1vIC1p
bmFtZSAnKi5tcTQnIFwpIC1wcmludDAgMj4vZGV2L251bGwgfCBzb3J0IC16KQplbHNlCiAgd2hp
bGUgSUZTPSByZWFkIC1yIC1kICcnIGY7IGRvIEZJTEVTX0VBUys9KCIkZiIpOyBkb25lIFwKICAg
IDwgPChmaW5kICIkTVFML0V4cGVydHMiIC1tYXhkZXB0aCAxIC10eXBlIGYgXCggLWluYW1lICcq
LmV4NScgLW8gLWluYW1lICcqLm1xNScgXCkgLXByaW50MCAyPi9kZXYvbnVsbCB8IHNvcnQgLXop
CiAgd2hpbGUgSUZTPSByZWFkIC1yIC1kICcnIGY7IGRvIEZJTEVTX0lORCs9KCIkZiIpOyBkb25l
IFwKICAgIDwgPChmaW5kICIkTVFML0luZGljYXRvcnMiIC1tYXhkZXB0aCAxIC10eXBlIGYgXCgg
LWluYW1lICcqLmV4NScgLW8gLWluYW1lICcqLm1xNScgXCkgLXByaW50MCAyPi9kZXYvbnVsbCB8
IHNvcnQgLXopCmZpCndoaWxlIElGUz0gcmVhZCAtciAtZCAnJyBmOyBkbyBGSUxFU19TRVRTKz0o
IiRmIik7IGRvbmUgXAogIDwgPChmaW5kICIkTVFML1ByZXNldHMiIC1tYXhkZXB0aCAxIC10eXBl
IGYgLWluYW1lICcqLnNldCcgLXByaW50MCAyPi9kZXYvbnVsbCB8IHNvcnQgLXopCgojIE9wdGlv
bmFsOiBob3N0IEVBcy9zZXRzIGZvbGRlciAodGFnIHBhdGggaW4gbGlzdGluZykKaWYgW1sgLW4g
IiRST0JPU19ESVIiICYmIC1kICIkUk9CT1NfRElSL3NldHMiIF1dOyB0aGVuCiAgd2hpbGUgSUZT
PSByZWFkIC1yIC1kICcnIGY7IGRvIEZJTEVTX1NFVFMrPSgiJGYiKTsgZG9uZSBcCiAgICA8IDwo
ZmluZCAiJFJPQk9TX0RJUi9zZXRzIiAtbWF4ZGVwdGggMSAtdHlwZSBmIC1pbmFtZSAnKi5zZXQn
IC1wcmludDAgMj4vZGV2L251bGwgfCBzb3J0IC16KQpmaQoKIyBVbmlmaWVkIG51bWJlcmVkIGNh
dGFsb2c6IENBVEFMT0dfUEFUSFtpXSAvIENBVEFMT0dfS0lORFtpXSAvIENBVEFMT0dfTEFCRUxb
aV0KZGVjbGFyZSAtYSBDQVRBTE9HX1BBVEg9KCkgQ0FUQUxPR19LSU5EPSgpIENBVEFMT0dfTEFC
RUw9KCkKX2FkZF9jYXQoKSB7CiAgbG9jYWwga2luZD0iJDEiIHBhdGg9IiQyIiBsYWJlbAogIGxh
YmVsPSIkKGJhc2VuYW1lICIkcGF0aCIpIgogIGlmIFtbICIkcGF0aCIgPT0gIiRST0JPU19ESVIi
L3NldHMvKiBdXTsgdGhlbgogICAgbGFiZWw9IiRsYWJlbCAgW2hvc3Qvc2V0c10iCiAgZWxpZiBb
WyAiJHBhdGgiID09ICoiL1ByZXNldHMvIiogXV07IHRoZW4KICAgIGxhYmVsPSIkbGFiZWwgIFtQ
cmVzZXRzXSIKICBlbGlmIFtbICIkcGF0aCIgPT0gKiIvRXhwZXJ0cy8iKiBdXTsgdGhlbgogICAg
bGFiZWw9IiRsYWJlbCAgW0V4cGVydHNdIgogIGVsaWYgW1sgIiRwYXRoIiA9PSAqIi9JbmRpY2F0
b3JzLyIqIF1dOyB0aGVuCiAgICBsYWJlbD0iJGxhYmVsICBbSW5kaWNhdG9yc10iCiAgZmkKICBD
QVRBTE9HX1BBVEgrPSgiJHBhdGgiKQogIENBVEFMT0dfS0lORCs9KCIka2luZCIpCiAgQ0FUQUxP
R19MQUJFTCs9KCIkbGFiZWwiKQp9Cgpmb3IgZiBpbiAke0ZJTEVTX0VBU1tAXSsiJHtGSUxFU19F
QVNbQF19In07IGRvIF9hZGRfY2F0IGVhcyAiJGYiOyBkb25lCmZvciBmIGluICR7RklMRVNfSU5E
W0BdKyIke0ZJTEVTX0lORFtAXX0ifTsgZG8gX2FkZF9jYXQgaW5kICIkZiI7IGRvbmUKZm9yIGYg
aW4gJHtGSUxFU19TRVRTW0BdKyIke0ZJTEVTX1NFVFNbQF19In07IGRvIF9hZGRfY2F0IHNldHMg
IiRmIjsgZG9uZQoKX3ByaW50X2NhdGFsb2coKSB7CiAgbG9jYWwgaSBraW5kIGxhc3Q9IiIgbj0k
eyNDQVRBTE9HX1BBVEhbQF19CiAgaWYgKCggbiA9PSAwICkpOyB0aGVuCiAgICBlY2hvICIgICQo
TCAiKGVtcHR5KSIgIih2YXppbykiKSIKICAgIHJldHVybgogIGZpCiAgZm9yICgoaT0wOyBpPG47
IGkrKykpOyBkbwogICAga2luZD0iJHtDQVRBTE9HX0tJTkRbJGldfSIKICAgIGlmIFtbICIka2lu
ZCIgIT0gIiRsYXN0IiBdXTsgdGhlbgogICAgICBsYXN0PSIka2luZCIKICAgICAgZWNobwogICAg
ICBjYXNlICIka2luZCIgaW4KICAgICAgICBlYXMpICBlY2hvICIgICR7Q19CT0xEOi194pSA4pSA
IEVBcyAoJHsjRklMRVNfRUFTW0BdfSkg4pSA4pSAJHtDX1JFU0VUOi19IiA7OwogICAgICAgIGlu
ZCkgIGVjaG8gIiAgJHtDX0JPTEQ6LX3ilIDilIAgJChMICJJbmRpY2F0b3JzIiAiSW5kaWNhZG9y
ZXMiKSAoJHsjRklMRVNfSU5EW0BdfSkg4pSA4pSAJHtDX1JFU0VUOi19IiA7OwogICAgICAgIHNl
dHMpIGVjaG8gIiAgJHtDX0JPTEQ6LX3ilIDilIAgU2V0cyAoJHsjRklMRVNfU0VUU1tAXX0pIOKU
gOKUgCR7Q19SRVNFVDotfSIgOzsKICAgICAgZXNhYwogICAgZmkKICAgIHByaW50ZiAnICAgICUz
ZCkgJXNcbicgIiQoKGkrMSkpIiAiJHtDQVRBTE9HX0xBQkVMWyRpXX0iCiAgZG9uZQogIGVjaG8K
fQoKIyBQYXJzZSBzZWxlY3Rpb24gc3RyaW5nOiBudW1iZXJzLCByYW5nZXMgKDEtNSksIGNvbW1h
cywgImFsbCIsICJlYXMiLCAiaW5kIiwgInNldHMiCiMgV3JpdGVzIGluZGljZXMgKDAtYmFzZWQp
IGludG8gU0VMRUNURUQgYXJyYXkKZGVjbGFyZSAtYSBTRUxFQ1RFRD0oKQpfcGFyc2Vfc2VsZWN0
aW9uKCkgewogIGxvY2FsIHJhdz0iJDEiIHRva2VuIGEgYiBpIG49JHsjQ0FUQUxPR19QQVRIW0Bd
fQogIFNFTEVDVEVEPSgpCiAgcmF3PSIke3JhdywsfSIKICByYXc9IiR7cmF3Ly8gL30iCiAgW1sg
LXogIiRyYXciIF1dICYmIHJldHVybiAxCiAgaWYgW1sgIiRyYXciID09ICJhbGwiIHx8ICIkcmF3
IiA9PSAidG9kb3MiIHx8ICIkcmF3IiA9PSAiKiIgXV07IHRoZW4KICAgIGZvciAoKGk9MDsgaTxu
OyBpKyspKTsgZG8gU0VMRUNURUQrPSgiJGkiKTsgZG9uZQogICAgcmV0dXJuIDAKICBmaQogIElG
Uz0nLCcgcmVhZCAtcmEgdG9rZW5zIDw8PCAiJHJhdyIKICBmb3IgdG9rZW4gaW4gIiR7dG9rZW5z
W0BdfSI7IGRvCiAgICBbWyAteiAiJHRva2VuIiBdXSAmJiBjb250aW51ZQogICAgY2FzZSAiJHRv
a2VuIiBpbgogICAgICBlYXN8ZXhwZXJ0c3xyb2Jvc3xyb2LDtHMpCiAgICAgICAgZm9yICgoaT0w
OyBpPG47IGkrKykpOyBkbyBbWyAiJHtDQVRBTE9HX0tJTkRbJGldfSIgPT0gImVhcyIgXV0gJiYg
U0VMRUNURUQrPSgiJGkiKTsgZG9uZQogICAgICAgIGNvbnRpbnVlIDs7CiAgICAgIGluZHxpbmRp
Y2F0b3JzfGluZGljYWRvcmVzKQogICAgICAgIGZvciAoKGk9MDsgaTxuOyBpKyspKTsgZG8gW1sg
IiR7Q0FUQUxPR19LSU5EWyRpXX0iID09ICJpbmQiIF1dICYmIFNFTEVDVEVEKz0oIiRpIik7IGRv
bmUKICAgICAgICBjb250aW51ZSA7OwogICAgICBzZXRzfHNldHxwcmVzZXRzKQogICAgICAgIGZv
ciAoKGk9MDsgaTxuOyBpKyspKTsgZG8gW1sgIiR7Q0FUQUxPR19LSU5EWyRpXX0iID09ICJzZXRz
IiBdXSAmJiBTRUxFQ1RFRCs9KCIkaSIpOyBkb25lCiAgICAgICAgY29udGludWUgOzsKICAgIGVz
YWMKICAgIGlmIFtbICIkdG9rZW4iID1+IF4oWzAtOV0rKS0oWzAtOV0rKSQgXV07IHRoZW4KICAg
ICAgYT0iJHtCQVNIX1JFTUFUQ0hbMV19IjsgYj0iJHtCQVNIX1JFTUFUQ0hbMl19IgogICAgICAo
KCBhID4gYiApKSAmJiB7IGxvY2FsIHQ9JGE7IGE9JGI7IGI9JHQ7IH0KICAgICAgZm9yICgoaT1h
OyBpPD1iOyBpKyspKTsgZG8KICAgICAgICAoKCBpID49IDEgJiYgaSA8PSBuICkpICYmIFNFTEVD
VEVEKz0oIiQoKGktMSkpIikKICAgICAgZG9uZQogICAgZWxpZiBbWyAiJHRva2VuIiA9fiBeWzAt
OV0rJCBdXTsgdGhlbgogICAgICAoKCB0b2tlbiA+PSAxICYmIHRva2VuIDw9IG4gKSkgJiYgU0VM
RUNURUQrPSgiJCgodG9rZW4tMSkpIikKICAgIGZpCiAgZG9uZQogICMgdW5pcXVlCiAgaWYgKCgk
eyNTRUxFQ1RFRFtAXX0gPiAwKSk7IHRoZW4KICAgIG1hcGZpbGUgLXQgU0VMRUNURUQgPCA8KHBy
aW50ZiAnJXNcbicgIiR7U0VMRUNURURbQF19IiB8IHNvcnQgLW51KQogIGZpCiAgKCgkeyNTRUxF
Q1RFRFtAXX0gPiAwKSkKfQoKZGVjbGFyZSAtYSBUT19ERUxFVEU9KCkKCiMgTm9uLWludGVyYWN0
aXZlIGZsYWdzOiB3aG9sZSBjYXRlZ29yaWVzCmlmICgoIERPX0VBUyB8fCBET19JTkQgfHwgRE9f
U0VUUyApKTsgdGhlbgogICgoIERPX0VBUyApKSAgJiYgVE9fREVMRVRFKz0oIiR7RklMRVNfRUFT
W0BdKyIke0ZJTEVTX0VBU1tAXX0ifSIpCiAgKCggRE9fSU5EICkpICAmJiBUT19ERUxFVEUrPSgi
JHtGSUxFU19JTkRbQF0rIiR7RklMRVNfSU5EW0BdfSJ9IikKICAoKCBET19TRVRTICkpICYmIFRP
X0RFTEVURSs9KCIke0ZJTEVTX1NFVFNbQF0rIiR7RklMRVNfU0VUU1tAXX0ifSIpCmVsc2UKICAj
IEludGVyYWN0aXZlOiBzaG93IG51bWJlcmVkIGxpc3QgYW5kIGxldCB0aGUgdXNlciBwaWNrCiAg
aWYgKCgkeyNDQVRBTE9HX1BBVEhbQF19ID09IDApKTsgdGhlbgogICAgbG9nIElORk8gIiQoTCAi
bm90aGluZyB0byBkZWxldGUiICJuYWRhIGEgYXBhZ2FyIikiCiAgICBleGl0IDAKICBmaQogIGVj
aG8KICBlY2hvICIgICQoTCAiRmlsZXMgb24gJElEIOKAlCBwaWNrIHdoYXQgdG8gZGVsZXRlOiIg
IkFycXVpdm9zIGVtICRJRCDigJQgZXNjb2xoYSBvIHF1ZSBhcGFnYXI6IikiCiAgX3ByaW50X2Nh
dGFsb2cKICBlY2hvICIgICQoTCAiSG93IHRvIHNlbGVjdDoiICJDb21vIHNlbGVjaW9uYXI6Iiki
CiAgZWNobyAiICAgICQoTCAibnVtYmVyczogMSwzLDcgICAgcmFuZ2VzOiAxLTUgICAgY2F0ZWdv
cmllczogZWFzIC8gaW5kIC8gc2V0cyAgICBhbGwiICJuw7ptZXJvczogMSwzLDcgICAgaW50ZXJ2
YWxvczogMS01ICAgIGNhdGVnb3JpYXM6IGVhcyAvIGluZCAvIHNldHMgICAgYWxsIikiCiAgZWNo
byAiICAgICQoTCAiRW50ZXIgPSBjYW5jZWwiICJFbnRlciA9IGNhbmNlbGFyIikiCiAgZWNobwog
IHNlbD0iIgogIHJlYWQgLXJwICIgICQoTCAiU2VsZWN0aW9uIiAiU2VsZcOnw6NvIik6ICIgc2Vs
IHx8IHRydWUKICBpZiBbWyAteiAiJHtzZWw6LX0iIF1dOyB0aGVuCiAgICBsb2cgSU5GTyAiJChM
ICJjYW5jZWxsZWQiICJjYW5jZWxhZG8iKSIKICAgIGV4aXQgMAogIGZpCiAgaWYgISBfcGFyc2Vf
c2VsZWN0aW9uICIkc2VsIjsgdGhlbgogICAgZGllICIkKEwgImludmFsaWQgc2VsZWN0aW9uIiAi
c2VsZcOnw6NvIGludsOhbGlkYSIpIgogIGZpCiAgZm9yIGkgaW4gIiR7U0VMRUNURURbQF19Ijsg
ZG8KICAgIFRPX0RFTEVURSs9KCIke0NBVEFMT0dfUEFUSFskaV19IikKICBkb25lCmZpCgppZiAo
KCR7I1RPX0RFTEVURVtAXX0gPT0gMCkpOyB0aGVuCiAgbG9nIElORk8gIiQoTCAibm90aGluZyB0
byBkZWxldGUiICJuYWRhIGEgYXBhZ2FyIikiCiAgZXhpdCAwCmZpCgplY2hvCmVjaG8gIiAgJChM
ICJXaWxsIGRlbGV0ZSAkeyNUT19ERUxFVEVbQF19IGZpbGUocyk6IiAiVmFpIGFwYWdhciAkeyNU
T19ERUxFVEVbQF19IGFycXVpdm8ocyk6IikiCmZvciBmIGluICIke1RPX0RFTEVURVtAXX0iOyBk
bwogIGVjaG8gIiAgICAtICQoYmFzZW5hbWUgIiRmIikiCmRvbmUKZWNobwoKaWYgKCggWUVTID09
IDAgKSk7IHRoZW4KICBhbnM9IiIKICByZWFkIC1ycCAiICAkKEwgIkNvbmZpcm0/IFt5L05dIiAi
Q29uZmlybWFyPyBbcy9OXSIpICIgYW5zIHx8IHRydWUKICBhbnM9IiR7YW5zLCx9IgogIFtbICIk
YW5zIiA9PSAieSIgfHwgIiRhbnMiID09ICJ5ZXMiIHx8ICIkYW5zIiA9PSAicyIgfHwgIiRhbnMi
ID09ICJzaW0iIF1dIHx8IHsKICAgIGxvZyBJTkZPICIkKEwgImNhbmNlbGxlZCIgImNhbmNlbGFk
byIpIjsgZXhpdCAwCiAgfQpmaQoKIyBTdG9wIHRlcm1pbmFsIChNVCBob2xkcyBsb2NrcykKaWYg
Y29udGFpbmVyX3J1bm5pbmc7IHRoZW4KICBkYyBleGVjIC1UIG10IG10LXN2IHN0b3AgIiRJRCIg
Pi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBzbGVlcCAyCmZpCgpmb3IgZiBpbiAiJHtUT19ERUxF
VEVbQF19IjsgZG8KICBpZiBbWyAtZiAiJGYiIF1dOyB0aGVuCiAgICBpZiBjb21tYW5kIC12IHJ1
bnVzZXIgPi9kZXYvbnVsbCAyPiYxOyB0aGVuCiAgICAgIHJ1bnVzZXIgLXUgJyMxMDAwJyAtLSBy
bSAtZiAtLSAiJGYiIDI+L2Rldi9udWxsIHx8IHJtIC1mIC0tICIkZiIKICAgIGVsc2UKICAgICAg
cm0gLWYgLS0gIiRmIgogICAgZmkKICAgIGxvZyBJTkZPICJkZWxldGVkICQoYmFzZW5hbWUgIiRm
IikiCiAgZmkKZG9uZQoKZmluZCAiJFBSRUZJWF9ESVIiIFwoICEgLXVpZCAxMDAwIC1vICEgLWdp
ZCAxMDAwIFwpIC1leGVjIGNob3duIC1oIDEwMDA6MTAwMCB7fSArIDI+L2Rldi9udWxsIHx8IHRy
dWUKCiMgUmVzdGFydAppZiBjb250YWluZXJfcnVubmluZzsgdGhlbgogIGRjIGV4ZWMgLVQgbXQg
bXQtc3Ygc3RhcnQgIiRJRCIgPi9kZXYvbnVsbCAyPiYxIHx8IHRydWUKICBzbGVlcCAyCiAgc3Q9
IiQoZGMgZXhlYyAtVCBtdCBtdC1zdiBzdGF0dXMgIiRJRCIgMj4vZGV2L251bGwgfCBoZWFkIC0x
IHx8IHRydWUpIgogIGlmIFtbICIkc3QiID09ICpSVU5OSU5HKiB8fCAiJHN0IiA9PSAqU1RBUlRJ
TkcqIF1dOyB0aGVuCiAgICBsb2cgSU5GTyAiJChMICIkSUQgaXMgYmFjazogJHN0IiAiJElEIHZv
bHRvdTogJHN0IikiCiAgZWxzZQogICAgbG9nIFdBUk4gIiQoTCAiJElEIHN0YXR1cyBhZnRlciBy
ZXN0YXJ0OiAkc3QiICIkSUQgc3RhdHVzIGFww7NzIHJlc3RhcnQ6ICRzdCIpIgogIGZpCmZpCgps
b2cgSU5GTyAiJChMICJjbGVhbiBmaW5pc2hlZCAoJHsjVE9fREVMRVRFW0BdfSBmaWxlcykiICJs
aW1wZXphIGNvbmNsdcOtZGEgKCR7I1RPX0RFTEVURVtAXX0gYXJxdWl2b3MpIikiCg==
B64_terminal_clean_sh
  chmod 755 "$APP_DIR/scripts/terminal-clean.sh"

  return 0
}

# -----------------------------------------------------------------------------
# Main menu / Menu principal
# -----------------------------------------------------------------------------
run_etapa() {
  "$@"
  pause
}

trocar_idioma() {
  escolher_idioma
  if [[ -f "$COMPOSE_FILE" ]]; then
    info "$(T "The container's own log messages switch language the next time it is recreated." "As mensagens de log do próprio container mudam de idioma na próxima vez que ele for recriado.")"
  fi
}

menu() {
  local opt rc
  while true; do
    clear 2>/dev/null || true
    echo
    echo "  ${C_BOLD}${C_CYAN}$(T "MetaTrader 4 + 5 in Docker · noVNC" "MetaTrader 4 + 5 em Docker · noVNC")${C_RESET}"
    rule
    painel
    rule
    avisar_migracao
    echo "  ${C_DIM}$(T "Bots" "Robôs"): $ROBOS_DIR${C_RESET}"
    echo "  ${C_DIM}Backups: $BACKUP_DIR${C_RESET}"
    echo
    echo "   ${C_BOLD}A)${C_RESET} $(T "Guided installation" "Instalação guiada") ${C_DIM}($(T "recommended the first time" "recomendado na 1ª vez"))${C_RESET}"
    echo
    echo "   ${C_BOLD}1)${C_RESET} $(T "Install base               " "Instalar base              ") ${C_DIM}$(T "Docker, swap, image" "Docker, swap, imagem")${C_RESET}"
    echo "   ${C_BOLD}2)${C_RESET} $(T "MT4/5 terminals            " "Terminais MT4/5            ") ${C_DIM}$(T "install / add / remove / list" "instalar / adicionar / remover / listar")${C_RESET}"
    echo "   ${C_BOLD}3)${C_RESET} $(T "Bots, Indicators and Sets  " "Robôs, Indicadores e Sets  ") ${C_DIM}$(T "send or clean .ex4 .ex5 .set" "enviar ou limpar .ex4 .ex5 .set")${C_RESET}"
    echo "   ${C_BOLD}4)${C_RESET} $(T "Status & maintenance" "Status e manutenção") ${C_DIM}$(T "diagnostics, backups, logs, settings" "diagnóstico, backups, logs, ajustes")${C_RESET}"
    echo "   ${C_BOLD}5)${C_RESET} $(T "Operation                  " "Operação                   ") ${C_DIM}$(T "start / stop / restart" "iniciar / parar / reiniciar")${C_RESET}"
    echo "   ${C_BOLD}6)${C_RESET} $(T "How to access              " "Como acessar               ") ${C_DIM}$(T "VNC password and SSH tunnel" "senha VNC e túnel SSH")${C_RESET}"
    echo "   ${C_BOLD}L)${C_RESET} Language / Idioma"
    echo "   ${C_BOLD}0)${C_RESET} $(T "Exit" "Sair")"
    echo
    rc=0; ask opt "  $(T "Choose" "Escolha") [A,L,0-6]: " || rc=$?
    if (( rc == 1 )); then exit 0; fi   # terminal closed / Ctrl+D: leave instead of spinning
    if (( rc == 2 )); then continue; fi # Ctrl+C: just redraw
    case "${opt,,}" in
      a) run_etapa etapa_guiada ;;
      1) run_etapa etapa_instalar_base ;;
      2) run_etapa etapa_instalar_terminais ;;
      3) run_etapa etapa_instalar_robos ;;
      4) etapa_manutencao ;;
      5) etapa_operacao ;;
      6) run_etapa etapa_acesso ;;
      l) run_etapa trocar_idioma ;;
      0|q|exit|sair) echo; info "$(T "Goodbye." "Até logo.")"; exit 0 ;;
      "") ;;
      *) warn "$(T "invalid option" "opção inválida")"; sleep 1 ;;
    esac
  done
}

main() {
  local lang_arg="" cmd
  local -a rest=()
  while (($#)); do
    case "$1" in
      --lang)   lang_arg="${2:-}"; shift 2 2>/dev/null || shift ;;
      --lang=*) lang_arg="${1#--lang=}"; shift ;;
      --show-password) SHOW_PASSWORD=1; shift ;;
      *)        rest+=("$1"); shift ;;
    esac
  done
  cmd="${rest[0]:-menu}"

  init_lang
  if [[ -n "$lang_arg" ]]; then
    norm_lang "$lang_arg" || { LANG_UI="en"; die "invalid language / idioma inválido: '$lang_arg' (en|pt)"; }
  fi

  case "$cmd" in -h|--help|help|ajuda) usage; return 0 ;; esac

  require_root
  if [[ -z "$LANG_UI" ]]; then
    escolher_idioma                    # first run: ask (or guess from the system locale)
  elif [[ -n "$lang_arg" ]]; then
    salvar_idioma                      # explicit --lang: remember it
  fi

  # keeps the "mt-menu" shortcut always on the latest version of this script
  [[ -d "$APP_DIR/scripts" ]] && instalar_atalho
  criar_estrutura_robos
  [[ "$cmd" == "menu" ]] || avisar_migracao
  case "$cmd" in
    menu)                 menu ;;
    guiada|guided)        etapa_guiada ;;
    base)                 etapa_instalar_base ;;
    terminais|terminals)  etapa_instalar_terminais ;;
    robos|bots|eas|ea)    etapa_instalar_robos ;;
    status)               etapa_status ;;
    backup)               need_base && fazer_backup ;;
    idioma|language|lang) escolher_idioma ;;
    warp)                 etapa_warp ;;
    terminal-add|term-add)
      need_base || exit 1
      ensure_terminal_scripts
      bash "$APP_DIR/scripts/terminal-add.sh" "${rest[@]:1}"
      ;;
    terminal-remove|term-remove)
      need_base || exit 1
      ensure_terminal_scripts
      bash "$APP_DIR/scripts/terminal-remove.sh" "${rest[@]:1}"
      ;;
    terminal-list|term-list)
      need_base || exit 1
      ensure_terminal_scripts
      bash "$APP_DIR/scripts/terminal-list.sh"
      ;;
    terminal-clean|term-clean)
      need_base || exit 1
      ensure_terminal_scripts
      bash "$APP_DIR/scripts/terminal-clean.sh" "${rest[@]:1}"
      ;;
    *) die "$(T "unknown command: $cmd (use: menu guided base terminals bots status backup language warp terminal-add terminal-remove terminal-list terminal-clean)" "comando desconhecido: $cmd (use: menu guiada base terminais robos status backup idioma warp terminal-add terminal-remove terminal-list terminal-clean)")" ;;
  esac
}

# Allows "source" for tests without running the menu
# Permite "source" para testes sem executar o menu
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
