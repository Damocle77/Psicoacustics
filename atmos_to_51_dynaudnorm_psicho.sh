#!/usr/bin/env bash
# ╭──────────────────────────────────────────────────────────────────────────────╮
# │   atmos_to_51_dynaudnorm_psicho.sh - (Stabile) Novembre 2026                 │
# │   By Sandro (D@mocle77) Sabbioni                                             │
# │                                                                              │
# │   Prende un file con traccia EAC3 Atmos (JOC) e produce un MKV con:          │
# │     • Traccia 1: EAC3 5.1, dinamica preservata (default)                     │
# │     • Traccia 2: EAC3 Atmos originale (copia bit-perfect)                    │
# │                                                                              │
# │   La decodifica FFmpeg di EAC3 JOC espone il bed 5.1 compatibile; FFmpeg     │
# │   non esegue il rendering degli oggetti Atmos o delle altezze.               │
# │   preserve: solo protezione picchi opzionale, senza normalizzazione.         │
# │   normalized: catena dynaudnorm + limiter legacy, invariata.                 │
# │   DRC Dolby disattivata in decodifica in entrambe le modalita'.              │
# │                                                                              │
# │   UTILIZZO:                                                                  │
# │   ./atmos_to_51_dynaudnorm_psicho.sh [bitrate] <file|directory|"">           │
# │   ./atmos_to_51_dynaudnorm_psicho.sh --files <bitrate> <file1> [...]         │
# │                                                                              │
# │   PARAMETRI:                                                                 │
# │     file    : File sorgente (mkv/mp4/m2ts), directory da processare          │
# │               oppure "" per batch nella cartella corrente.                   │
# │     bitrate : Bitrate traccia 5.1 (default: 640k).                           │
# ╰──────────────────────────────────────────────────────────────────────────────╯
set -uo pipefail

# Colori
C_INFO="\033[0;36m[INFO]\033[0m"
C_WARN="\033[0;33m[WARNING]\033[0m"
C_MAPPING="\033[0;33m[MAPPING]\033[0m"
C_ATMOS_FOUND="\033[0;38;5;208m[ATMOS]"
C_ATMOS_UNKNOWN="\033[0;38;5;208m[ATMOS]"
C_ERR="\033[0;31m[ERROR]\033[0m"
C_OK="\033[0;32m[OK]\033[0m"

# Funzioni di log
info(){ echo -e "${C_INFO} $*"; }
mapping(){ echo -e "${C_MAPPING} $*"; }
atmos(){ echo -e "${C_ATMOS_FOUND} $*\033[0m"; }
warn(){ echo -e "${C_WARN} $*"; }
err(){  echo -e "${C_ERR}  $*"; }
ok(){   echo -e "${C_OK}  $*"; }
# Sezioni console: stessa palette dell'analyzer, separate da una riga vuota.
section(){ printf '\n%b \033[1;36m%s\033[0m\n' "$C_INFO" "$*"; }

# Legge dallo stesso terminale dello script, senza riaprire /dev/tty.
# In esecuzioni non interattive gli output esistenti vengono saltati.
confirm_overwrite() {
  local target="$1" ans=""
  if [[ ! -t 0 ]]; then
    warn "Input non interattivo: '$target' esiste gia' -> skip."
    return 1
  fi
  printf '%b' "${C_WARN} '$target' esiste gia'. Sovrascrivere? [s/n/t] (senza Invio): " >&2
  if ! IFS= read -r -n 1 ans; then
    printf '\n' >&2
    warn "Input chiuso o non leggibile -> skip automatico."
    return 1
  fi
  printf '\n' >&2
  ans="${ans//$'\r'/}"
  case "${ans,,}" in
    t|tutti) OVERWRITE_ALL=true; info "Sovrascrittura automatica attivata."; return 0 ;;
    s|si|y|yes) info "Sovrascrivo."; return 0 ;;
    *) info "Skip manuale richiesto."; return 1 ;;
  esac
}

usage() {
  local rc="${1:-0}"
  cat <<'USAGE'
─────────────────────────────────────────────────────────────────────────────────────────
UTILIZZO:
  ./atmos_to_51_dynaudnorm_psicho.sh [bitrate] <file|directory|"">
  ./atmos_to_51_dynaudnorm_psicho.sh --files <bitrate> <file1> [file2...]

PARAMETRI:
  file|directory : File sorgente (mkv/mp4/m2ts), cartella contenente
                   file video da processare in batch, oppure "" per cartella corrente.
  bitrate        : Bitrate traccia EAC3 5.1 in uscita (default: 640k).

MODALITA' --files:
  Analizza e converte soltanto i file elencati. Il bitrate e' obbligatorio
  per separare in modo non ambiguo i parametri dai nomi dei file.

ESEMPI:
  ./atmos_to_51_dynaudnorm_psicho.sh 640k film.mkv       # singolo file
  ./atmos_to_51_dynaudnorm_psicho.sh 768k ""             # batch nella cartella corrente
  ./atmos_to_51_dynaudnorm_psicho.sh --files 768k ep1.mkv ep4.mkv
  ATMOS_PEAK_PROTECTION=off ./atmos_to_51_dynaudnorm_psicho.sh 640k film.mkv
  ATMOS_MODE=normalized ./atmos_to_51_dynaudnorm_psicho.sh 640k film.mkv

CONFIGURAZIONE (variabili d'ambiente):
  ATMOS_MODE            : preserve (default) oppure normalized (legacy).
  ATMOS_PEAK_PROTECTION : on (default, limiter 0.92) oppure off; solo preserve.
                         normalized mantiene sempre il limiter legacy 0.89.
  ATMOS_HIGHPASS_HZ     : 0 (default, disattivato) oppure 20 (tutti i canali).

OUTPUT:
  <nome>-0.mkv con:
    • Traccia 1: EAC3 5.1(side), preserve o normalized, default
    • Traccia 2: EAC3 Atmos/EAC3 originale (copia bit-perfect)
  FFmpeg decodifica la rappresentazione 5.1 disponibile, senza rendering oggetti.
─────────────────────────────────────────────────────────────────────────────────────────
USAGE
  exit "$rc"
}

# La sovrascrittura di tutti gli output si abilita soltanto dalla conferma.
OVERWRITE_ALL=false

# Help: nessun argomento o flag esplicito
[[ $# -eq 0 || "${1:-}" =~ ^(-h|--help)$ ]] && usage
if [[ "${1:-}" == -* && "${1:-}" != "--files" ]]; then
  err "Opzione non riconosciuta: $1"
  usage 1
fi

# Parametri. In modalita' --files la sintassi e' volutamente fissa:
# --files <bitrate> <file1> [file2 ...].
MULTI_FILES_MODE=false
MULTI_FILES=()
if [[ "${1:-}" == "--files" ]]; then
  (( $# >= 3 )) || { err "Uso --files non valido: servono bitrate e almeno un file."; usage 1; }
  MULTI_FILES_MODE=true
  BITRATE="${2:-}"
  shift 2
  MULTI_FILES=("$@")
  INPUT_ARG=""
else
  (( $# <= 2 )) || { err "Troppi argomenti: per piu' file usa --files."; usage 1; }
  # Sintassi canonica: [bitrate] <input>. Se il primo token non e' un bitrate,
  # mantengo la compatibilita' con il vecchio ordine <input> [bitrate].
  if (( $# == 2 )) && [[ "${1:-}" =~ ^[0-9]+([kKmM])?$ ]]; then
    BITRATE="${1:-640k}"
    INPUT_ARG="${2:-}"
  else
    INPUT_ARG="${1:-}"
    BITRATE="${2:-640k}"
  fi
fi
# Normalizzazione e validazione bitrate EAC3 5.1.
# Limita le cifre significative prima dell'aritmetica per evitare overflow;
# la base 10 esplicita impedisce di interpretare gli zeri iniziali come ottale.
[[ "$BITRATE" =~ ^0*([0-9]{1,3})([kKmM]?)$ ]] || { err "Bitrate '$BITRATE' non valido. Es: 640k, 768k."; exit 1; }
BITRATE_KBPS="$(( 10#${BASH_REMATCH[1]} ))"
[[ "${BASH_REMATCH[2],,}" == "m" ]] && BITRATE_KBPS="$(( BITRATE_KBPS * 1000 ))"
if (( BITRATE_KBPS < 256 || BITRATE_KBPS > 768 || ((BITRATE_KBPS - 256) % 64) != 0 )); then
  err "Bitrate EAC3 5.1 non consentito: ${BITRATE_KBPS}k"
  err "Consentiti: 256k, 320k, 384k, 448k, 512k, 576k, 640k, 704k, 768k"
  exit 1
fi
BITRATE="${BITRATE_KBPS}k"

ATMOS_MODE="${ATMOS_MODE:-preserve}"
ATMOS_PEAK_PROTECTION="${ATMOS_PEAK_PROTECTION:-on}"
case "$ATMOS_MODE" in
  preserve|normalized) ;;
  *) err "ATMOS_MODE non valido: usa preserve oppure normalized."; exit 1 ;;
esac
case "$ATMOS_PEAK_PROTECTION" in
  on|off) ;;
  *) err "ATMOS_PEAK_PROTECTION non valido: usa on oppure off."; exit 1 ;;
esac

# Check dipendenze dopo la validazione dei parametri.
for _bin in ffmpeg ffprobe awk mktemp grep dirname basename mv rmdir; do
  command -v "$_bin" &>/dev/null || { err "$_bin non trovato nel PATH"; exit 1; }
done

if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -E '^[[:space:]]*A[.A-Z]*[[:space:]]+eac3[[:space:]]' >/dev/null; then
  err "Encoder FFmpeg eac3 non disponibile in questa build."
  exit 1
fi

# Catena legacy: parametri invariati, usata solo con ATMOS_MODE=normalized.
# framelen=500   : finestra 500ms — buon compromesso reattività/smoothness
# gausssize=31   : finestra gaussiana 31 frame — smoothing ampio (no pumping)
# peak=0.92      : picco target lineare del normalizzatore
# maxgain=4   : fattore lineare massimo (non 4 dB; circa +12.04 dB nominali)
# targetrms=0    : target RMS disabilitato; controllo guidato dai picchi
# compress=0     : compressione opzionale interna disabilitata
# coupling=1     : canali accoppiati — preserva l'immagine stereo/surround
# altboundary=0  : boundary mode standard
DYNAUDNORM="dynaudnorm=framelen=500:gausssize=31:peak=0.92:maxgain=4:targetrms=0:compress=0:coupling=1:altboundary=0,alimiter=level_in=1:level_out=1:limit=0.89:attack=10:level=0:latency=1"

# Limiter con lookahead di 10 ms (attack), senza auto-level e con latenza compensata.
# Il margine sui campioni non garantisce il True Peak dopo encoding lossy.
ATMOS_FILTERS=""
if [[ "$ATMOS_MODE" == "normalized" ]]; then
  ATMOS_FILTERS="$DYNAUDNORM"
elif [[ "$ATMOS_PEAK_PROTECTION" == "on" ]]; then
  # Default alimiter: level_in=1, level_out=1, release=50 ms, asc=0.
  ATMOS_FILTERS="alimiter=limit=0.92:attack=10:level=0:latency=1"
fi

# Preserva il basso del bed originale per default. Il filtro opzionale
# coinvolge tutti i canali, LFE incluso, prima della catena selezionata.
ATMOS_HIGHPASS_HZ="${ATMOS_HIGHPASS_HZ:-0}"
case "$ATMOS_HIGHPASS_HZ" in
  0) ;;
  20) ATMOS_FILTERS="highpass=f=20:t=q:w=0.707${ATMOS_FILTERS:+,$ATMOS_FILTERS}" ;;
  *) err "ATMOS_HIGHPASS_HZ non valido: usa 0 (disattivato) oppure 20."; exit 1 ;;
esac
# Aegis applica 20 Hz ai canali principali; sul LFE gestisce gain e limiter.
# Il filtro opzionale a 20 Hz si somma ai filtri dei passaggi successivi.

# Probe chiave/valore: profilo, layout e lingua dalla stessa interrogazione.
# Il mapping c0..c5 richiede esattamente sei canali: nessun downmix implicito.
find_atmos_stream() {
  local f="$1" raw_data line field idx codec ch def lang profile layout score source_type
  local best_atmos="" best_atmos_score=-1 best_fallback="" best_fallback_score=-1
  local -a fields
  raw_data="$(ffprobe -v error -select_streams a \
    -show_entries stream=index,codec_name,channels,profile,channel_layout:stream_disposition=default:stream_tags=language \
    -of compact=p=0:nk=0 "$f" 2>/dev/null </dev/null)" || return 1
  raw_data="${raw_data//$'\r'/}"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    idx=""; codec=""; ch="0"; def="0"; lang="und"; profile=""; layout=""
    IFS='|' read -r -a fields <<<"$line"
    for field in "${fields[@]}"; do
      case "$field" in
        index=*) idx="${field#index=}" ;;
        codec_name=*) codec="${field#codec_name=}" ;;
        channels=*) ch="${field#channels=}" ;;
        profile=*) profile="${field#profile=}" ;;
        channel_layout=*) layout="${field#channel_layout=}" ;;
        disposition:default=*) def="${field#disposition:default=}" ;;
        tag:language=*) lang="${field#tag:language=}" ;;
      esac
    done
    [[ "$idx" =~ ^[0-9]+$ && "$codec" == "eac3" && "$ch" =~ ^[0-9]+$ ]] || continue
    if (( ch != 6 )); then
      warn "Stream EAC3 idx:${idx} con ${ch} canali escluso: richiesto bed a 6 canali." >&2
      continue
    fi
    score=0
    [[ "$def" == "1" ]] && ((score+=200))
    [[ "${lang,,}" =~ ^it ]] && ((score+=300))
    if [[ "${profile,,}" == *"atmos"* ]]; then
      if (( score > best_atmos_score )); then
        best_atmos_score=$score
        best_atmos="${idx}|${ch}|${lang}|atmos|${layout}"
      fi
    elif (( score > best_fallback_score )); then
      best_fallback_score=$score
      source_type="fallback"
      case "${profile,,}" in
        ""|unknown|n/a) source_type="inconclusive" ;;
      esac
      best_fallback="${idx}|${ch}|${lang}|${source_type}|${layout}"
    fi
  done <<<"$raw_data"
  if [[ -n "$best_atmos" ]]; then
    printf '%s\n' "$best_atmos"
  elif [[ -n "$best_fallback" ]]; then
    echo -e "${C_ATMOS_UNKNOWN} Atmos non verificato nella traccia audio originale: uso il miglior EAC3 6ch come fallback.\033[0m" >&2
    printf '%s\n' "$best_fallback"
  else
    return 1
  fi
}

# Aggiorna una sola riga, anche con FFmpeg nativo Windows sotto MSYS2.
# Il protocollo -progress resta separato da avvisi ed errori su stderr.
show_processing_progress() {
  local key value media_time="--:--:--" speed="N/A"
  local start_seconds=$SECONDS elapsed_seconds
  while IFS='=' read -r key value; do
    value="${value//$'\r'/}"
    case "$key" in
      out_time) media_time="${value%%.*}" ;;
      speed) speed="${value// /}" ;;
      progress)
        elapsed_seconds=$((SECONDS - start_seconds))
        printf '\r\033[K==> Elaborazione: %s | velocita: %s | elapsed: %02d:%02d:%02d' \
          "$media_time" "$speed" "$((elapsed_seconds / 3600))" \
          "$((elapsed_seconds / 60 % 60))" "$((elapsed_seconds % 60))" >&2
        ;;
    esac
  done
}

# Encoding e mux nello stesso processo.
# Nessun candidato MKA intermedio e nessuna gestione forzata dei timestamp.
encode_complete_candidate() {
  local output_file="$1" graph="$2" encode_rc
  local -a cmd=(ffmpeg -hide_banner -nostdin -nostats -progress pipe:1 -xerror -loglevel warning -y
    -drc_scale:"$A_IDX" 0 -i "$CUR_FILE" -map_metadata 0 -map_chapters 0
    -map "0:V:0?" -c:v copy -map "0:s?" -c:s copy
    -filter_complex "$graph" -map "[aout]"
    -c:a:0 "$OUT_CODEC" -b:a:0 "$BITRATE"
    -dialnorm -31 -ar:a:0 48000 -ac:a:0 6
    -metadata:s:a:0 "title=$FINAL_AUDIO_TITLE" -disposition:a:0 default
    -map "0:$ORIGINAL_INDEX" -c:a:1 copy
    -metadata:s:a:1 "title=$ORIGINAL_TITLE" -disposition:a:1 0
    # Gli allegati vanno dopo gli stream con pacchetti: prima dell'audio
    # filtrato possono causare "Received a packet for an attachment stream".
    -map "0:t?" -c:t copy)
  if [[ -n "$A_LANG" && "${A_LANG,,}" != "und" ]]; then
    cmd+=(-metadata:s:a:0 "language=$A_LANG" -metadata:s:a:1 "language=$A_LANG")
  fi
  cmd+=("$output_file")
  printf '==> Elaborazione in corso...\n' >&2
  AV_LOG_FORCE_NOCOLOR=1 "${cmd[@]}" | show_processing_progress
  encode_rc=$?
  printf '\n' >&2
  return "$encode_rc"
}

# Probe limitato: dynaudnorm puo' ritardare i primi pacchetti nel file.
# Fino a 20 MB / 20 secondi di analisi; nessuna scansione integrale aggiuntiva.
# Controllo dei metadati del formato; nessuna scansione RMS/campioni.
verify_mux_audio_layout() {
  local probe field codec="" channels="" layout="" rate="" default=""
  probe="$(ffprobe -v error -analyzeduration 20000000 -probesize 20000000 -select_streams a:0 \
    -show_entries stream=codec_name,channels,channel_layout,sample_rate:stream_disposition=default \
    -of default=noprint_wrappers=1 "$1" </dev/null)" || return 1
  probe="${probe//$'\r'/}"
  while IFS= read -r field; do
    case "$field" in
      codec_name=*) codec="${field#*=}" ;;
      channels=*) channels="${field#*=}" ;;
      channel_layout=*) layout="${field#*=}" ;;
      sample_rate=*) rate="${field#*=}" ;;
      DISPOSITION:default=*) default="${field#*=}" ;;
    esac
  done <<<"$probe"
  [[ "$codec" == "eac3" && "$channels" == "6" && "$layout" == "5.1(side)" &&
     "$rate" == "48000" && "$default" == "1" ]]
}

# Directory riservata atomicamente nella cartella dell'output: nessuna collisione
# puo' far cancellare file altrui. Gli errori e le interruzioni conservano il debug.
process_verified_audio() {
  local graph="$1" work_dir mux_file
  work_dir="$(mktemp -d "$(dirname -- "$OUT_FILE")/.$(basename -- "${OUT_FILE%.mkv}").partial.XXXXXX")" || {
    err "Impossibile riservare la directory temporanea"
    return 1
  }
  section "ELABORAZIONE"
  info "Temporanei: $work_dir"
  mux_file="$work_dir/mux.mkv"
  info "Encoding e mux diretto"
  if ! encode_complete_candidate "$mux_file" "$graph"; then
    err "Encoding/mux fallito; temporanei conservati: $work_dir"
    return 1
  fi
  section "VERIFICA OUTPUT"
  if ! verify_mux_audio_layout "$mux_file"; then
    err "Traccia primaria del mux non conforme (EAC3, 5.1(side), 48 kHz, default). Temporanei: $work_dir"
    return 1
  fi
  if ! mv -f -- "$mux_file" "$OUT_FILE"; then
    err "Pubblicazione fallita; temporanei conservati: $work_dir"
    return 1
  fi
  rmdir -- "$work_dir" || warn "Directory temporanea conservata: $work_dir"
  printf '\n'
  info "Formato verificato: EAC3 | 5.1(side) | 48 kHz | traccia default"
  ok "Creato: $OUT_FILE"
  return 0
}

trap 'warn "Interrotto: temporanei conservati per il debug"; exit 130' INT
trap 'warn "Terminato: temporanei conservati per il debug"; exit 143' TERM

# Raccolta file
FILES=()
if [[ "$MULTI_FILES_MODE" == true ]]; then
  for f in "${MULTI_FILES[@]}"; do
    if [[ -f "$f" ]]; then
      FILES+=("$f")
    else
      warn "File inesistente, salto: $f"
    fi
  done
elif [[ -z "$INPUT_ARG" ]]; then
  shopt -s nullglob
  FILES+=( *.mkv *.MKV *.mp4 *.MP4 *.m2ts *.M2TS )
  shopt -u nullglob
elif [[ -d "$INPUT_ARG" ]]; then
  shopt -s nullglob
  FILES+=( "$INPUT_ARG"/*.mkv "$INPUT_ARG"/*.MKV "$INPUT_ARG"/*.mp4 "$INPUT_ARG"/*.MP4 "$INPUT_ARG"/*.m2ts "$INPUT_ARG"/*.M2TS )
  shopt -u nullglob
elif [[ -f "$INPUT_ARG" ]]; then
  FILES+=("$INPUT_ARG")
else
  err "File o cartella non esiste: $INPUT_ARG"; exit 1
fi

# Filtra file gia' preparati (evita doppioni)
FILTERED_FILES=()
for f in "${FILES[@]}"; do
  case "$f" in
    *-0.mkv)
      info "Skip output gia' preparato: $f"
      continue
      ;;
    *)
      FILTERED_FILES+=("$f")
      ;;
  esac
done
FILES=("${FILTERED_FILES[@]}")

# Check se ci sono file da processare
(( ${#FILES[@]} == 0 )) && { err "Nessun file trovato."; exit 1; }
# Mostra info
section "CONFIGURAZIONE"
info "Bitrate 5.1: $BITRATE"
if [[ "$ATMOS_HIGHPASS_HZ" == "0" ]]; then
  info "Passa-alto Atmos: disattivato (nessun taglio del basso)"
else
  info "Passa-alto Atmos: 20 Hz su tutti i canali, LFE incluso"
fi
info "Filtri Atmos: ${ATMOS_FILTERS:-nessuno (solo formato e mapping)}"

# Ciclo elaborazione
OK_COUNT=0
ERR_COUNT=0
SKIP_COUNT=0

# Ciclo sui file
for CUR_FILE in "${FILES[@]}"; do
  section "SORGENTE"
  info "Input: $CUR_FILE"

  # Trova traccia Atmos/EAC3
  PROBE_RESULT=$(find_atmos_stream "$CUR_FILE") || {
    warn "Nessuna traccia EAC3 a 6 canali trovata → salto."
    ((SKIP_COUNT+=1))
    continue
  }
  # Split probe result: idx|ch|lang|type|layout
  IFS='|' read -r A_IDX A_CH A_LANG A_TYPE A_LAYOUT <<<"$PROBE_RESULT"
  A_IDX="${A_IDX//[$'\r\n ']/}"
  A_CH="${A_CH//[$'\r\n ']/}"
  A_LANG="${A_LANG//$'\r'/}"

  info "Traccia audio: idx=$A_IDX, canali=$A_CH, lingua=$A_LANG, tipo=$A_TYPE"
  info "Decoder EAC3: DRC Dolby disattivata in ingresso"
  section "ATMOS / OUTPUT"
  case "$A_TYPE" in
    atmos) atmos "Input: E-AC3 Atmos (profilo FFprobe verificato)" ;;
    fallback) atmos "Input: E-AC3 5.1 (Atmos non verificato)" ;;
    inconclusive) atmos "Input: E-AC3 5.1 (metadati profilo non conclusivi; Atmos non verificato)" ;;
  esac
  atmos "Output: E-AC3 5.1(side)"
  atmos "Processing mode: $ATMOS_MODE"
  if [[ "$ATMOS_MODE" == "normalized" ]]; then
    atmos "Dynamic normalization: ON (legacy)"
    atmos "Peak protection: legacy limiter 0.89"
  else
    atmos "Dynamic normalization: OFF"
    if [[ "$ATMOS_PEAK_PROTECTION" == "on" ]]; then
      atmos "Peak protection: ON (0.92)"
    else
      atmos "Peak protection: OFF"
    fi
  fi
  if [[ "$A_TYPE" == "atmos" ]]; then
    atmos "Original Atmos stream: preserved (stream copy)"
  else
    atmos "Original E-AC3 stream: preserved (stream copy; Atmos non verificato)"
  fi
  info "FFmpeg: decodifica della rappresentazione 5.1 disponibile; nessun rendering oggetti/altezze Atmos."

  # Come nel motore principale, il pan usa indici di canale espliciti. In questo
  # modo aformat non puo' rimappare automaticamente i sei canali quando il layout
  # e' assente, non standard oppure dichiarato come 5.1(back).
  case "$A_LAYOUT" in
    "5.1(side)")
      mapping "Layout input: 5.1(side) → copia posizionale pura c0..c5"
      ;;
    "5.1"|"5.1(back)")
      mapping "Layout input: ${A_LAYOUT} → copia posizionale pura; c4/c5 diventano SL/SR"
      ;;
    *)
      mapping "Layout audio 5.1(side): uso del mapping posizionale 5.1 c0..c5 (FC=c2, SL=c4, SR=c5)."
      ;;
  esac

  # Filename output
  OUT_FILE="${CUR_FILE%.*}-0.mkv"

  # Gestione sovrascrittura
  if [[ -f "$OUT_FILE" ]]; then
    if [[ "$OVERWRITE_ALL" == false ]]; then
      confirm_overwrite "$OUT_FILE" || { info "Salto '$CUR_FILE'."; ((SKIP_COUNT+=1)); continue; }
    else
      info "Sovrascrittura automatica: '$OUT_FILE'"
    fi
  fi

  # Mapping posizionale invariato. Nessuna virgola finale se il DSP e' vuoto.
  FILTER_COMPLEX="[0:${A_IDX}]aformat=sample_rates=48000:sample_fmts=fltp,pan=5.1(side)|FL=c0|FR=c1|FC=c2|LFE=c3|SL=c4|SR=c5${ATMOS_FILTERS:+,$ATMOS_FILTERS}[aout]"

  OUT_CODEC="eac3"
  FINAL_AUDIO_TITLE="EAC3 5.1 Preserve"
  [[ "$ATMOS_MODE" == "normalized" ]] && FINAL_AUDIO_TITLE="EAC3 5.1 Normalized"
  ORIGINAL_INDEX="$A_IDX"
  if [[ "$A_TYPE" == "atmos" ]]; then
    ORIGINAL_TITLE="EAC3 Atmos Original"
  else
    ORIGINAL_TITLE="EAC3 Original"
  fi
  if process_verified_audio "$FILTER_COMPLEX"; then
    ((OK_COUNT+=1))
  else
    ((ERR_COUNT+=1))
  fi
done

section "RIEPILOGO"
info "Riusciti: $OK_COUNT | Falliti: $ERR_COUNT | Saltati: $SKIP_COUNT"
if (( ERR_COUNT > 0 )); then
  err "Elaborazione completata con errori."
  exit 1
fi
if (( OK_COUNT == 0 )); then
  warn "Nessun file elaborato."
  exit 0
fi
ok "Elaborazione completata."
