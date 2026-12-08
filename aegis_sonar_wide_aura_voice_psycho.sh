#!/usr/bin/env bash
set -uo pipefail

# ╭──────────────────────────────────────────────────────────────────────────────────╮
# │   Psychoacoustic Suite - Dicembre 2026 (Stable)                                  │
# │   By Sandro (D@mocle77) Sabbioni                                                 │
# │                                                                                  │
# │   Motore di processing audio offline per tracce 5.1 (EAC3/AC3/PCM).              │
# │   Corregge dinamicamente mix sbilanciati tramite preset psicoacustici,           │
# │   migliorando l'intelligibilità dei dialoghi e ripristinando la bolla            │
# │   surround (Aegis, Sonar, Wide, Aura), con controllo mirato dei picchi LFE.      │
# │                                                                                  │
# │   - Diffusori Small: bass management/crossover 110 Hz affidato all'AVR           │
# │   - Canali principali: highpass di sicurezza a 20 Hz                             │
# │   - DRC Dolby AC3/EAC3 disattivata in decodifica prima del DSP                   │
# │   - EQ FC senza compressore; limiter FC/master                                   │
# │   - Surround psicoacustici controllati                                           │
# │   - LFE: limiter dedicato                                                        │
# │   - Pipeline leggibile: input -> split -> voce -> surround -> output             │
# |   - gestione robusta dei sei canali anche con channel_layout=unknown             |
# |   - PCM: c0..c5 = FL/FR/FC/LFE/SL/SR assunto; verificare sul render reale        |
# ╰──────────────────────────────────────────────────────────────────────────────────╯

# Color codes per log: info, warning, error, ok. Usati per distinguere i livelli di messaggio in console.
C_INFO="\033[0;36m[INFO]\033[0m"
C_WARN="\033[0;33m[WARNING]\033[0m"
C_MAPPING="\033[0;33m[MAPPING]\033[0m"
C_ATMOS_FOUND="\033[0;38;5;208m[ATMOS]"
C_ATMOS_UNKNOWN="\033[0;38;5;208m[ATMOS]"
C_ERR="\033[0;31m[ERROR]\033[0m"
C_OK="\033[0;32m[OK]\033[0m"

# Funzioni di log: info, warn, err, ok. Usano colori per distinguere i livelli di messaggio.
info(){ echo -e "${C_INFO} $*"; }
mapping(){ echo -e "${C_MAPPING} $*"; }
warn(){ echo -e "${C_WARN} $*"; }
err(){  echo -e "${C_ERR}  $*"; }
ok(){   echo -e "${C_OK}  $*"; }
# Sezioni console: stessa palette dell'analyzer, separate da una riga vuota.
section(){ printf '\n%b \033[1;36m%s\033[0m\n' "$C_INFO" "$*"; }

# Parametri di decorrelazione per i preset surround: valori empirici per creare un layer di aria senza alterare il mix principale.
DECORR_GAIN_SONAR="0.055"
DECORR_GAIN_AURA="0.048"
DECORR_GAIN_WIDE="0.042"
DECORR_GAIN_AEGIS="0.034"
DECORR_GAIN_VOICEITA="0"

# Peak catcher senza makeup gain; trim finale statico prima del codec.
FC_LIMITER_OPTS="limit=0.89:attack=1.5:release=80:level=0:latency=1"
MASTER_LIMITER_OPTS="limit=0.92:attack=2.5:release=80:level=0:latency=1"

# Rilevamento Atmos esclusivamente informativo; nessuna compensazione DSP.
ATMOS_ORIGINAL_TITLE="EAC3 Atmos Original"
ATMOS_ORIGINAL_TITLE_LEGACY="EAC3 Atmos (Original)"

# Regola soltanto i rami SLh/SRh di SONAR e AEGIS, non il volume surround totale.
# Livello fisso: aumento del 15% sul solo ramo verticale legacy.
# Valori sperimentali, non altezza misurata.
HEIGHT_GAIN_FILTER="volume=1.15,"
HEIGHT_ENGINE="${HEIGHT_ENGINE:-legacy}"
# VHCF: pesi sperimentali per preset (direct + FIR = 1), senza gain height legacy.
# irnorm=-1 lascia invariati i coefficienti; gtype e' deprecato e inoperante.
VHCF_AFIR_OPTS="dry=1:wet=1:irnorm=-1:irgain=1:irfmt=mono:minp=64:maxp=512:precision=double"
# Taratura dei soli layer aggiunti; non modifica FIR, diretto o beta.
# Confronto impulsi/risposta completa: tools/vhcf/compare_surround.py.
VHCF_PRESENCE_SCALE="0.85"
VHCF_LATE_SCALE="0.80"


# Controllo dipendenze: ffmpeg e ffprobe sono essenziali per il funzionamento dello script. Se non sono nel PATH, esco con errore.
for _bin in ffmpeg ffprobe; do
  command -v "$_bin" &>/dev/null || { err "$_bin non trovato nel PATH"; exit 1; }
done

usage() {
  cat <<'USAGE'
────────────────────────────────────────────────────────────────────────────────────────────────────────
UTILIZZO:                                                                                                              
  ./aegis_sonar_wide_aura_voice_psycho.sh <codec> <keep> <bitrate> <preset> <file|""> [legacy|vhcf]
  ./aegis_sonar_wide_aura_voice_psycho.sh --files <codec> <keep> <bitrate> <preset> <file1> [file2...]

PARAMETRI:
  codec     : ac3 oppure eac3.
  keep      : si conserva l'audio originale; no non lo conserva.
  file      : File input singolo. Se omesso o "" processa tutti file compatibili nella cartella.
  bitrate   : Es. 640k o 768k (default: 640k per AC3, 768k per EAC3).
  preset    : aegis | sonar | wide | aura | voiceita (default: sonar).
  --        : termina le opzioni prima dei nomi file.
  --mains-bass-trim <dB>: riduce i bassi dei 5 canali principali, da -1.50 a 0.00.
  --lfe-trim <dB>: riduce il solo LFE, da -3.00 a 0.00.
  --fc-extra <dB>: sostegno ABC del centrale, da 0.00 a +0.50 (default zero; ignorato in VOICEITA).
  --bass-trim <dB>: opzione precedente, riduce i bassi di tutti i 6 canali, da -1.50 a 0.00.
    Budget totale attenuazioni 3.00 dB; con --bass-trim resta 1.50 dB.
    BASS_CONTROL=auto|off (default auto): off disattiva le correzioni ABC.

MODALITA' --files:  Processa soltanto i file elencati. 
ESEMPIO:
  ./aegis_sonar_wide_aura_voice_psycho.sh eac3 si 768k sonar "film.mkv"
  ./aegis_sonar_wide_aura_voice_psycho.sh ac3 no 640k wide ""
  ./aegis_sonar_wide_aura_voice_psycho.sh --files eac3 no 768k sonar ep1.mkv ep4.mkv

PRESET DISPONIBILI:
  aegis     -> Simula NEURAL:X (DTS:X)  | Cupola Sonora
  sonar     -> Simula Atmos (5.1.2)     | Simulazione Verticale
  wide      -> Simula Dolby (7.1)       | Allargamento Laterale
  aura      -> Simula Dolby (6.1)       | Allargamento Posteriore
  voiceita  -> Dialoghi Italiani (5.1)  | EQ Canale Centrale, Surround senza espansione

NOTA: VOICEITA è un preset manuale per prodotti originali italiani: audio_analyzer non lo seleziona .
SONAR / AEGIS: legacy (default) | vhcf. VHCF: SONAR 50/50; AEGIS 70/30 (diretto/FIR).
Il titolo della traccia elaborata include VHCF solo quando usato da SONAR/AEGIS.
────────────────────────────────────────────────────────────────────────────────────────────────────────
USAGE
  exit "${1:-1}"
}

# Preset accettati dal processore; VOICEITA e' solo manuale, escluso dall'analyzer.
is_preset_name() {
  case "$1" in
    aegis|sonar|wide|aura|voiceita) return 0 ;;
    *) return 1 ;;
  esac
}
# Sintassi intera dei token bitrate, coerente con la validazione effettiva.
is_bitrate_token() {
  [[ "$1" =~ ^[0-9]+([kKmM])?$ ]]
}

# Controllo argomenti e modalita' multi-file.
[[ $# -eq 0 || "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage 0
# -- separa i parametri dai nomi file prima del parser storico.
POSITIONAL=()
BASS_TRIM_DB="0.00"
MAINS_BASS_TRIM_DB="0.00"
LFE_TRIM_DB="0.00"
ABC_FC_EXTRA_DB="0.00"
ABC_MAX_ATTENUATION_DB="1.50"
ABC_MAX_LFE_ATTENUATION_DB="3.00"
BASS_CONTROL="${BASS_CONTROL-auto}"
case "$BASS_CONTROL" in
  auto|off) ;;
  *) err "BASS_CONTROL non valido: usare auto o off"; exit 1 ;;
esac
abc_bass_seen=0
abc_mains_seen=0
abc_lfe_seen=0
abc_fc_seen=0
while (( $# > 0 )); do
  case "$1" in
    --fc-extra)
      (( $# >= 2 )) || { err "Argomento incompleto: $1"; exit 1; }
      (( abc_fc_seen == 0 )) || { err "Opzione duplicata: $1"; exit 1; }
      abc_value="${2/,/.}"
      if ! [[ "$abc_value" =~ ^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] ||
         ! LC_ALL=C awk -v g="$abc_value" 'BEGIN { exit !(g >= 0 && g <= 0.50) }'; then
        err "Sostegno FC ABC non valido: $2 (intervallo 0.00..+0.50 dB)"; exit 1
      fi
      abc_fc_seen=1; ABC_FC_EXTRA_DB="$abc_value"
      shift 2 ;;
    --) shift; POSITIONAL+=("$@"); break ;;
    --files) POSITIONAL+=("$1"); shift ;;
    --bass-trim|--mains-bass-trim|--lfe-trim)
      abc_option="$1"
      (( $# >= 2 )) || { err "Argomento incompleto: $abc_option"; exit 1; }
      abc_value="${2/,/.}"
      abc_option_max="$ABC_MAX_ATTENUATION_DB"
      [[ "$abc_option" != "--lfe-trim" ]] || abc_option_max="$ABC_MAX_LFE_ATTENUATION_DB"
      if ! [[ "$abc_value" =~ ^[+-]?([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]] ||
         ! LC_ALL=C awk -v g="$abc_value" -v max="$abc_option_max" 'BEGIN { exit !(g >= -max && g <= 0) }'; then
        err "Trim ABC non valido: $2 (intervallo -${abc_option_max}..0.00 dB per $abc_option)"; exit 1
      fi
      if [[ "$abc_option" == "--bass-trim" ]]; then
        (( abc_bass_seen == 0 )) || { err "Opzione duplicata: $abc_option"; exit 1; }
        abc_bass_seen=1; BASS_TRIM_DB="$abc_value"
      elif [[ "$abc_option" == "--mains-bass-trim" ]]; then
        (( abc_mains_seen == 0 )) || { err "Opzione duplicata: $abc_option"; exit 1; }
        abc_mains_seen=1; MAINS_BASS_TRIM_DB="$abc_value"
      else
        (( abc_lfe_seen == 0 )) || { err "Opzione duplicata: $abc_option"; exit 1; }
        abc_lfe_seen=1; LFE_TRIM_DB="$abc_value"
      fi
      shift 2 ;;
    --*) err "Opzione non riconosciuta: $1"; exit 1 ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done
set -- "${POSITIONAL[@]}"
if (( abc_bass_seen && abc_mains_seen )); then
  err "--bass-trim e --mains-bass-trim sono alternativi"; exit 1
fi

# Validare anche in off; soltanto il limite cumulativo e' inapplicabile al bypass.
abc_total_max="$ABC_MAX_LFE_ATTENUATION_DB"
# I batch storici con shelf a sei canali mantengono il loro budget originario.
(( abc_bass_seen == 0 )) || abc_total_max="$ABC_MAX_ATTENUATION_DB"
if [[ "$BASS_CONTROL" == "off" ]]; then
  BASS_TRIM_DB="0.00"; MAINS_BASS_TRIM_DB="0.00"; LFE_TRIM_DB="0.00"; ABC_FC_EXTRA_DB="0.00"
elif ! LC_ALL=C awk -v b="$BASS_TRIM_DB" -v m="$MAINS_BASS_TRIM_DB" -v l="$LFE_TRIM_DB" -v max="$abc_total_max" \
  'BEGIN { exit !(b+m+l >= -max) }'; then
  err "Attenuazione cumulativa ABC superiore a ${abc_total_max} dB"; exit 1
fi
# Stringhe vuote a zero: nessun filtro, neppure un guadagno unitario.
ABC_BASS_FILTER=""
ABC_LFE_FILTER=""
ABC_MAINS_FILTER=""
ABC_FC_FILTER=""
if LC_ALL=C awk -v g="$BASS_TRIM_DB" 'BEGIN { exit !(g < 0) }'; then
  # Q=0.5: risposta monotona; Q=0.707 genera overshoot per questo filtro FFmpeg.
  ABC_BASS_FILTER="bass=f=100:t=q:w=0.5:g=${BASS_TRIM_DB},"
fi
ABC_MAINS_FILTER="$ABC_BASS_FILTER"
if LC_ALL=C awk -v g="$MAINS_BASS_TRIM_DB" 'BEGIN { exit !(g < 0) }'; then
  ABC_MAINS_FILTER="bass=f=100:t=q:w=0.5:g=${MAINS_BASS_TRIM_DB},"
fi
if LC_ALL=C awk -v g="$LFE_TRIM_DB" 'BEGIN { exit !(g < 0) }'; then
  ABC_LFE_FILTER="volume=${LFE_TRIM_DB}dB,"
fi

# Motore opzionale in coda alla forma singolo-file; precede il valore ambiente.
# --files conserva l'elenco file senza interpretarne l'ultimo nome come motore.
if (( $# == 6 )) && [[ "$1" != "--files" ]] &&
   is_preset_name "$4"; then
  case "$6" in
    legacy|vhcf) HEIGHT_ENGINE="$6" ;;
    *) err "HEIGHT_ENGINE non valido: usare legacy o vhcf"; exit 1 ;;
  esac
  set -- "$1" "$2" "$3" "$4" "$5"
fi

# Margine statico prima dell'encoder, senza scansioni o retry aggiuntivi.
# Non riduce il lavoro gia' svolto dai limiter e non garantisce un ceiling TP.
FINAL_TRIM_DB="${FINAL_TRIM_DB:--1.0}"
FINAL_TRIM_DB="${FINAL_TRIM_DB/,/.}"
if ! [[ "$FINAL_TRIM_DB" =~ ^[+-]?[0-9]+([.][0-9]+)?$ ]] ||
   ! awk -v g="$FINAL_TRIM_DB" 'BEGIN { exit !(g >= -3 && g <= 0) }'; then
  err "FINAL_TRIM_DB non valido: usa un numero tra -3.0 e 0.0 dB"; exit 1
fi
FINAL_TRIM_FILTER=""
if awk -v g="$FINAL_TRIM_DB" 'BEGIN { exit !(g < 0) }'; then
  FINAL_TRIM_FILTER="volume=${FINAL_TRIM_DB}dB,"
fi

MULTI_FILES_MODE=false
MULTI_FILES=()
INPUT_FILE=""
BITRATE=""
SUR_MODE=""
# CLI senza guadagno comune: codec keep bitrate preset input.
if [[ "${1:-}" == "--files" ]]; then
  (( $# >= 6 )) || { err "Uso --files: codec, keep, bitrate, preset e almeno un file."; usage; }
  MULTI_FILES_MODE=true
  OUT_CODEC="$2"
  KEEP_ORIG="$3"
  BITRATE="$4"
  SUR_MODE="$5"
  shift 5
  MULTI_FILES=("$@")
elif (( $# == 5 )) && is_preset_name "${4:-}"; then
  OUT_CODEC="$1"
  KEEP_ORIG="$2"
  BITRATE="$3"
  SUR_MODE="$4"
  INPUT_FILE="$5"
else
  # Ordine storico senza gain: codec keep file [bitrate] [preset].
  (( $# >= 2 && $# <= 5 )) || { err "Numero di argomenti non valido."; usage; }
  OUT_CODEC="$1"
  KEEP_ORIG="$2"
  INPUT_FILE="${3:-}"
  BITRATE="${4:-}"
  SUR_MODE="${5:-}"
fi

# Se il preset non è stato specificato, uso il default sonar. Se è stato specificato, deve essere uno dei nomi validi (controllo fatto più avanti).
SUR_MODE="${SUR_MODE:-sonar}"

# Controllo preset: deve essere uno dei nomi validi.
case "$SUR_MODE" in
  aegis|sonar|wide|aura|voiceita) ;;
  *) err "Preset '$SUR_MODE' non riconosciuto. Validi: aegis, sonar, wide, aura, voiceita."; exit 1 ;;
esac
# VOICEITA conserva il suo sostegno nominale: nessun extra ABC, anche da CLI.
# Il log usa ABC_FC_EXTRA_DB effettivo; i valori CLI sono gia stati validati.
if [[ "$SUR_MODE" == "voiceita" ]]; then
  ABC_FC_EXTRA_DB="0.00"
elif LC_ALL=C awk -v g="$ABC_FC_EXTRA_DB" 'BEGIN { exit !(g > 0) }'; then
  ABC_FC_FILTER="volume=${ABC_FC_EXTRA_DB}dB,"
fi
# Controllo codec e flag keep_orig.
case "$OUT_CODEC" in ac3|eac3) ;; *) err "Codec deve essere ac3 o eac3"; exit 1 ;; esac
[[ "$KEEP_ORIG" =~ ^(si|no)$ ]] || { err "Parametro 2: si|no"; exit 1; }

# Se il bitrate è specificato, deve essere un numero con optional k/M. Se non specificato, default 640k per AC3 e 768k per EAC3.
[[ -z "$BITRATE" ]] && {
  [[ "$OUT_CODEC" = "ac3" ]] && BITRATE="640k" || BITRATE="768k"
}
is_bitrate_token "$BITRATE" || { err "Bitrate non valido: $BITRATE (atteso un intero con suffisso k/K o M/m opzionale)"; exit 1; }
[[ "$BITRATE" =~ [kKmM]$ ]] || BITRATE="${BITRATE}k"

# Conversione decimale limitata prima dell'aritmetica: evita ottali e overflow.
BITRATE_LC="${BITRATE,,}"
if [[ "$BITRATE_LC" =~ ^0*([0-9]{1,3})([km])$ ]]; then
  BITRATE_KBPS="$(( 10#${BASH_REMATCH[1]} ))"
  [[ "${BASH_REMATCH[2]}" == m ]] && BITRATE_KBPS="$(( BITRATE_KBPS * 1000 ))"
else
  err "Bitrate non valido: $BITRATE"
  err "Formato accettato: numero intero opzionalmente con suffisso k o M (es. 256, 320k, 1M)."
  exit 1
fi

# Validazione bitrate per codec:
# - AC3: massimo 640 kbps
# - EAC3: massimo 768 kbps
# Mantengo step da 64 kbps nel range supportato dallo script.
BITRATE_MAX_KBPS=768
[[ "$OUT_CODEC" = "ac3" ]] && BITRATE_MAX_KBPS=640

if (( BITRATE_KBPS < 256 || BITRATE_KBPS > BITRATE_MAX_KBPS || ((BITRATE_KBPS - 256) % 64) != 0 )); then
  err "Bitrate non consentito per $OUT_CODEC: ${BITRATE_KBPS}k"
  if [[ "$OUT_CODEC" = "ac3" ]]; then
    err "Consentiti AC3: 256k, 320k, 384k, 448k, 512k, 576k, 640k"
  else
    err "Consentiti EAC3: 256k, 320k, 384k, 448k, 512k, 576k, 640k, 704k, 768k"
  fi
  exit 1
fi

# Normalizzo sempre il valore in uscita come NNk.
BITRATE="${BITRATE_KBPS}k"

# Descrizioni preset per log: non sono parte del processing, ma aiutano a capire cosa fa ogni preset senza dover leggere il codice.
case "$SUR_MODE" in
  aegis) DESC="Simula NEURAL:X (DTS:X) | Cupola Sonora" ;;
  sonar) DESC="Simula Atmos (5.1.2) | Simulazione Verticale" ;;
  wide)  DESC="Simula Dolby 7.1 | Allargamento Laterale" ;;
  aura)  DESC="Simula Dolby 6.1 | Allargamento Posteriore" ;;
  voiceita) DESC="VOICEITA | Priorità ai dialoghi italiani" ;;
esac

# Log dei parametri finali: utile per confermare cosa è stato interpretato dallo script, soprattutto con parsing flessibile.
section "CONFIGURAZIONE"
info "Codec output:   $OUT_CODEC"
case "$SUR_MODE" in
  sonar)    MODE_COLOR="\033[1;31m" ;;
  aegis)    MODE_COLOR="\033[38;5;208m" ;;
  wide)     MODE_COLOR="\033[1;32m" ;;
  aura)     MODE_COLOR="\033[1;35m" ;;
  voiceita) MODE_COLOR="\033[1;37m" ;;
esac
info "Surround mode:  ${MODE_COLOR}${SUR_MODE}\033[0m ($DESC)"
info "Bitrate Target: $BITRATE"
info "Output trim:    ${FINAL_TRIM_DB} dB (dopo master limiter, prima del codec)"

# Eseguito una sola volta, solo per SONAR/AEGIS. Nessun requisito AFIR in legacy.
configure_height_engine() {
  local script_dir probe checksum diagnostic
  case "$HEIGHT_ENGINE" in
    legacy|vhcf) ;;
    *) err "HEIGHT_ENGINE non valido: usare legacy o vhcf"; return 1 ;;
  esac
  info "${SUR_MODE^^} height engine: $HEIGHT_ENGINE | intensita fissa"
  case "$HEIGHT_ENGINE" in
    legacy) info "FIR: nessuno | pesi direct/VHCF: non applicabili (height legacy)"; return 0 ;;
  esac
  case "$SUR_MODE" in
    sonar) VHCF_DIRECT_WEIGHT=0.50; VHCF_WET_WEIGHT=0.50 ;;
    aegis) VHCF_DIRECT_WEIGHT=0.70; VHCF_WET_WEIGHT=0.30 ;;
  esac
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)" || return 1
  VHCF_FIR="$script_dir/filters/vhcf/vhcf_surround_45deg.wav"
  info "FIR: $VHCF_FIR"
  info "Pesi direct/VHCF: $VHCF_DIRECT_WEIGHT/$VHCF_WET_WEIGHT (normalize=0)"
  [[ -r "$VHCF_FIR" ]] || { err "FIR VHCF assente o non leggibile: $VHCF_FIR"; return 1; }
  command -v sha256sum >/dev/null 2>&1 || { err "VHCF richiede sha256sum per verificare il FIR"; return 1; }
  checksum="$(sha256sum -- "$VHCF_FIR")" || { err "Lettura FIR VHCF fallita"; return 1; }
  # SHA256 del FIR ufficiale distribuito, registrato anche in filters/vhcf/metadata.json.
  [[ "${checksum%% *}" == "7f33b28036bdc062248dcdfcb4fbe9d069efd699c17469fed7d0045e51ae21f1" ]] || {
    err "FIR VHCF non valido: SHA256 diverso dal filtro ufficiale a 45 gradi"; return 1;
  }
  probe="$(ffprobe -v error -select_streams a -show_entries stream=codec_name,sample_rate,channels,duration_ts \
    -of csv=p=0 "$VHCF_FIR" 2>&1)" || { err "Caricamento FIR VHCF fallito: $probe"; return 1; }
  probe="${probe//$'\r'/}"
  [[ "$probe" == "pcm_f32le,48000,1,512" ]] || {
    err "Formato FIR VHCF non valido (atteso float32 mono, 48000 Hz, 512 campioni): $probe"; return 1;
  }
  # Prova reale: verifica filtro, tutte le opzioni richieste e caricamento coefficienti.
  # Nessun ricampionamento/normalizzazione del FIR, nessun file temporaneo.
  if ! diagnostic="$(ffmpeg -hide_banner -nostdin -v error -xerror \
    -f lavfi -i 'anullsrc=r=48000:cl=mono:d=0.03' -i "$VHCF_FIR" \
    -filter_complex "[0:a][1:a]afir=${VHCF_AFIR_OPTS}[check]" -map '[check]' -f null - 2>&1)"; then
    err "FFmpeg incompatibile con ${SUR_MODE^^} VHCF o caricamento FIR fallito: $diagnostic"
    err "Opzioni richieste: afir=$VHCF_AFIR_OPTS"
    return 1
  fi
}
if [[ "$SUR_MODE" == "sonar" || "$SUR_MODE" == "aegis" ]]; then
  configure_height_engine || exit 1
fi

# Identifica la traccia 5.1 migliore privilegiando lingua italiana e flag default.
# Esiti: 0 = traccia trovata, 1 = nessuna 5.1 idonea, 2 = probe fallito.
probe_audio_stream() {
  local f="$1" line raw_data
  local _lines
  raw_data=$(ffprobe -v error -select_streams a \
    -show_entries stream=index,channels,channel_layout:stream_disposition=default:stream_tags=language \
    -of csv=p=0 "$f" 2>/dev/null </dev/null) || return 2
  # Normalizzare prima del parsing: senza lingua, il CR finisce nel flag default.
  raw_data="${raw_data//$'\r'/}"
  mapfile -t _lines <<<"$raw_data"

  [[ ${#_lines[@]} -gt 0 ]] || return 1

  local best_line="" best_score=-999999
  for line in "${_lines[@]}"; do
    [[ -z "$line" ]] && continue
    local idx ch layout def lang
    IFS=',' read -r idx ch layout def lang <<<"$line"
    ch="${ch:-0}"
    def="${def:-0}"
    lang="${lang:-}"
    layout="${layout:-}"

    # Il processore lavora esclusivamente su 5.1: gli altri stream non entrano
    # nello scoring, neppure se piu' lunghi o marcati default.
    [[ "$ch" =~ ^[0-9]+$ && "$ch" -eq 6 ]] || continue

    local score=1000
    [[ "$def" == "1" ]] && score=$((score+200))
    [[ "${lang,,}" =~ ^it ]] && score=$((score+300))

    # Se questo stream ha un punteggio migliore del migliore finora, lo salvo come best_line. In caso di parità, mantengo il primo trovato.
    if (( score > best_score )); then
      best_score=$score
      best_line="${idx}|${ch}|${layout}|${def}|${lang}"
    fi
  done
  # Se non ho trovato tracce valide, esco con errore. Altrimenti, best_line contiene la traccia migliore da processare.
  [[ -n "$best_line" ]] || return 1

  echo "$best_line"
}

# Funzione per ottenere il titolo della traccia audio (se presente), utile per log e debug. Non è critica, quindi errori vengono silenziati.
get_audio_title_by_index() {
  ffprobe -v error -select_streams a \
    -show_entries stream=index:stream_tags=title \
    -of default=nw=1 "$1" 2>/dev/null | awk -v idx="$2" '
    $0=="index="idx{f=1;next} f&&/^TAG:title=/{sub(/^TAG:title=/,"");print;exit} f&&/^index=/{exit}'
}

# Stessa verifica dell'analyzer: profilo EAC3 Atmos, poi marker esatto del workflow.
detect_atmos_source() {
  local f="$1" audio_count audio_ord stream_meta codec profile title
  local marker_found=false marker_stream=""

  audio_count=$(ffprobe -v error -select_streams a -show_entries stream=index \
    -of csv=p=0 "$f" 2>/dev/null | tr -d '\r' | awk 'NF { n++ } END { print n+0 }')

  for (( audio_ord=0; audio_ord<audio_count; audio_ord++ )); do
    stream_meta=$(ffprobe -v error -select_streams "a:${audio_ord}" \
      -show_entries stream=codec_name,profile:stream_tags=title \
      -of default=nw=1 "$f" 2>/dev/null | tr -d '\r' || true)
    codec=$(printf '%s\n' "$stream_meta" | awk -F= '$1=="codec_name" { print $2; exit }')
    profile=$(printf '%s\n' "$stream_meta" | awk -F= '$1=="profile" { sub(/^[^=]*=/,""); print; exit }')
    title=$(printf '%s\n' "$stream_meta" | awk -F= '$1=="TAG:title" { sub(/^[^=]*=/,""); print; exit }')

    if [[ "${title,,}" == "${ATMOS_ORIGINAL_TITLE,,}" || \
          "${title,,}" == "${ATMOS_ORIGINAL_TITLE_LEGACY,,}" ]]; then
      marker_found=true
      marker_stream="$audio_ord"
    fi

    [[ "$codec" == "eac3" ]] || continue

    if [[ "${profile,,}" == *"atmos"* ]]; then
      printf 'ATMOS|profilo FFprobe sullo stream audio %s\n' "$audio_ord"
      return 0
    fi

  done

  if [[ "$marker_found" == true ]]; then
    printf 'ATMOS|marker affidabile sullo stream audio %s\n' "$marker_stream"
  else
    printf 'UNKNOWN|nessun profilo Atmos rilevato\n'
  fi
}

report_atmos_source() {
  local source_probe source_class source_evidence
  source_probe=$(detect_atmos_source "$1")
  IFS='|' read -r source_class source_evidence <<<"$source_probe"
  if [[ "$source_class" == "ATMOS" ]]; then
    echo -e "${C_ATMOS_FOUND} Atmos verificato (${source_evidence}); solo informazione.\033[0m"
  else
    echo -e "${C_ATMOS_UNKNOWN} Atmos non verificato nella traccia audio originale.\033[0m"
  fi
}

# Costruisco la lista dei file da processare: se è stato specificato un file, lo uso. Altrimenti, cerco tutti i file compatibili nella cartella.
FILES=()
if [[ "$MULTI_FILES_MODE" == true ]]; then
  for f in "${MULTI_FILES[@]}"; do
    if [[ -f "$f" ]]; then
      FILES+=("$f")
    else
      warn "File inesistente, salto: $f"
    fi
  done
elif [[ -n "$INPUT_FILE" ]]; then
  [[ -f "$INPUT_FILE" ]] || { err "File non esiste"; exit 1; }
  FILES+=("$INPUT_FILE")
else
  shopt -s nullglob
  FILES+=( *.mkv *.MKV *.mp4 *.MP4 *.m2ts *.M2TS *.ac3 *.eac3 )
  shopt -u nullglob
fi
# Controllo se ho trovato file da processare: se la cartella è vuota o non ci sono file compatibili, esco con errore.
(( ${#FILES[@]} == 0 )) && { err "Nessun file trovato."; exit 1; }


# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
# BLOCCHI VOCE
# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────

# EQ della voce per i preset surround, mirato all'intelligibilità.
# Taratura FC: +2.75 dB nei preset spaziali, +3.25 dB in VOICEITA.
# Sostegno moderato del centrale con presenza EQ contenuta; non isola i dialoghi.
# Il gain precede i limiter FC e master: sui passaggi forti la dinamica può ridursi.
read -r -d '' VOICE_EQ_BASE <<'EOF' || true
[FC]highpass=f=20:t=q:w=0.707,equalizer=f=150:t=q:w=1.1:g=0.2,equalizer=f=450:t=q:w=1.2:g=-0.6,equalizer=f=1100:t=q:w=1.4:g=0.8,equalizer=f=7200:t=q:w=2.5:g=-0.9[FC_pre];
EOF
read -r -d '' VOICE_DELTA_SONAR <<'EOF' || true
[FC_pre]volume=2.75dB,equalizer=f=1650:t=q:w=1.6:g=0.6,equalizer=f=2450:t=q:w=1.3:g=1.1,equalizer=f=3800:t=q:w=2.0:g=0.7,equalizer=f=6800:t=q:w=2.0:g=-1.0,volume=0.96[FCv];
EOF
read -r -d '' VOICE_DELTA_AEGIS <<'EOF' || true
[FC_pre]volume=2.75dB,equalizer=f=1650:t=q:w=1.6:g=0.6,equalizer=f=2450:t=q:w=1.3:g=1.0,equalizer=f=3800:t=q:w=2.0:g=0.7,equalizer=f=6800:t=q:w=2.0:g=-1.0,volume=0.96[FCv];
EOF
read -r -d '' VOICE_DELTA_WIDE <<'EOF' || true
[FC_pre]volume=2.75dB,equalizer=f=1650:t=q:w=1.6:g=0.6,equalizer=f=2450:t=q:w=1.3:g=1.1,equalizer=f=3800:t=q:w=2.0:g=0.7,equalizer=f=6800:t=q:w=2.0:g=-0.9,volume=0.96[FCv];
EOF
read -r -d '' VOICE_DELTA_AURA <<'EOF' || true
[FC_pre]volume=2.75dB,equalizer=f=1650:t=q:w=1.6:g=0.5,equalizer=f=2450:t=q:w=1.3:g=0.9,equalizer=f=3800:t=q:w=2.0:g=0.6,equalizer=f=6800:t=q:w=2.0:g=-1.0,volume=0.96[FCv];
EOF
# VOICEITA: priorità ai dialoghi italiani con riduzione delle medio-basse e presenza moderata.
# Catena FC autonoma; non sommare VOICE_EQ_BASE. Taratura fissa da valutare all'ascolto.
# Sostegno FC +3.25 dB nominali e presenza EQ contenuta, senza espansione surround.
read -r -d '' VOICE_DELTA_VOICEITA <<'EOF' || true
[FC]highpass=f=20:t=q:w=0.707,volume=3.25dB,equalizer=f=150:t=q:w=1.1:g=0.2,equalizer=f=300:t=q:w=1.0:g=-1.0,equalizer=f=450:t=q:w=1.2:g=-0.6,equalizer=f=1650:t=q:w=1.6:g=0.5,equalizer=f=2450:t=q:w=1.3:g=1.1,equalizer=f=3800:t=q:w=2.0:g=0.7,volume=0.95[FCv];
EOF

# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
# BLOCCHI SURROUND
# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────

# Microboost a campana: 3200 Hz, Q 1.2 storico; +0.1 dB nei preset spaziali, +0.2 dB in VOICEITA.
# Applicato una sola volta su SL_final/SR_final, dopo preset e decorrelazione, nel blocco finale.
# WIDE conserva il highshelf a 3500 Hz dopo gli amix, indipendente dal microboost finale.
# SONAR: cupola sonora con boost verticale, più presenza medio-alta per SL/SR, e un layer di decorrelazione a basso livello per aria.
read -r -d '' SUR_FILTERS_SONAR <<'EOF' || true
[SL]asplit=4[SLd_in][SLp_in][SLh_in][SLlate_in];
[SLd_in]adelay=0,highpass=f=20:t=q:w=0.707,volume=0.95[SLd];
[SLp_in]adelay=18,highpass=f=1500,equalizer=f=6500:t=q:w=1.2:g=2.0,equalizer=f=11000:t=q:w=1.0:g=-1.2,volume=1.00[SLp];
[SLh_in]adelay=32,highpass=f=2500,lowpass=f=14000,allpass=f=900:t=q:w=0.70,allpass=f=2200:t=q:w=0.70,equalizer=f=8000:t=q:w=2.5:g=0.8,equalizer=f=11000:t=q:w=1.2:g=1.0,__HEIGHT_GAIN_FILTER__volume=0.60[SLh];
[SLlate_in]adelay=38,highpass=f=150,lowpass=f=1500,volume=0.58[SLlate];
[SLd][SLp][SLh][SLlate]amix=inputs=4:weights='1 0.6 0.4 0.2':normalize=0,volume=1.05[SL_out];
[SR]asplit=4[SRd_in][SRp_in][SRh_in][SRlate_in];
[SRd_in]adelay=0,highpass=f=20:t=q:w=0.707,volume=0.95[SRd];
[SRp_in]adelay=18,highpass=f=1500,equalizer=f=6500:t=q:w=1.2:g=2.0,equalizer=f=11000:t=q:w=1.0:g=-1.2,volume=1.00[SRp];
[SRh_in]adelay=32,highpass=f=2500,lowpass=f=14000,allpass=f=1050:t=q:w=0.70,allpass=f=2400:t=q:w=0.70,equalizer=f=8000:t=q:w=2.5:g=0.8,equalizer=f=11000:t=q:w=1.2:g=1.0,__HEIGHT_GAIN_FILTER__volume=0.60[SRh];
[SRlate_in]adelay=41,highpass=f=150,lowpass=f=1500,volume=0.58[SRlate];
[SRd][SRp][SRh][SRlate]amix=inputs=4:weights='1 0.6 0.4 0.2':normalize=0,volume=1.05[SR_out];
EOF

# AEGIS: cupola sonora con boost più bilanciato e meno artificiale, più presenza medio-alta per SL/SR, e un layer di decorrelazione a basso livello per aria.
read -r -d '' SUR_FILTERS_AEGIS <<'EOF' || true
[SL]asplit=4[SLd_in][SLp_in][SLh_in][SLlate_in];
[SLd_in]adelay=0,highpass=f=20:t=q:w=0.707,volume=0.95[SLd];
[SLp_in]adelay=18,highpass=f=1500,equalizer=f=6500:t=q:w=1.2:g=1.6,equalizer=f=11000:t=q:w=1.0:g=-1.4,volume=0.95[SLp];
[SLh_in]adelay=32,highpass=f=2500,lowpass=f=14000,allpass=f=900:t=q:w=0.70,allpass=f=2200:t=q:w=0.70,equalizer=f=8000:t=q:w=3.0:g=-4.0,equalizer=f=11000:t=q:w=1.2:g=0.6,__HEIGHT_GAIN_FILTER__volume=0.48[SLh];
[SLlate_in]adelay=39,highpass=f=150,lowpass=f=1300,volume=0.42[SLlate];
[SLd][SLp][SLh][SLlate]amix=inputs=4:weights='1.05 0.80 0.70 0.45':normalize=0,volume=0.95[SL_out];
[SR]asplit=4[SRd_in][SRp_in][SRh_in][SRlate_in];
[SRd_in]adelay=0,highpass=f=20:t=q:w=0.707,volume=0.95[SRd];
[SRp_in]adelay=18,highpass=f=1500,equalizer=f=6500:t=q:w=1.2:g=1.6,equalizer=f=11000:t=q:w=1.0:g=-1.4,volume=0.95[SRp];
[SRh_in]adelay=32,highpass=f=2500,lowpass=f=14000,allpass=f=1050:t=q:w=0.70,allpass=f=2400:t=q:w=0.70,equalizer=f=8000:t=q:w=3.0:g=-4.0,equalizer=f=11000:t=q:w=1.2:g=0.6,__HEIGHT_GAIN_FILTER__volume=0.48[SRh];
[SRlate_in]adelay=42,highpass=f=150,lowpass=f=1300,volume=0.42[SRlate];
[SRd][SRp][SRh][SRlate]amix=inputs=4:weights='1.05 0.80 0.70 0.45':normalize=0,volume=0.95[SR_out];
EOF

# WIDE: allargamento laterale più marcato, con boost più evidente sulle sub-bande filtrate, e un layer di decorrelazione a basso livello per aria.
read -r -d '' SUR_FILTERS_WIDE <<'EOF' || true
[SL]asplit=3[SLd_in][SLe_in][SLx_in];
[SLd_in]adelay=1,highpass=f=20:t=q:w=0.707,volume=1.00[SLd];
[SLe_in]adelay=9,highpass=f=280,lowpass=f=7000,allpass=f=1200:t=q:w=0.65,volume=0.42[SLe];
[SLx_in]adelay=22,highpass=f=600,lowpass=f=5000,allpass=f=700:t=q:w=0.70,allpass=f=2600:t=q:w=0.70,volume=0.17[SLx];
[SLd][SLe][SLx]amix=inputs=3:weights='1.00 0.90 0.80':normalize=0,lowshelf=f=250:g=0.5:t=q:w=0.7,highshelf=f=3500:g=0.1:t=q:w=0.8,volume=1.00[SL_out];
[SR]asplit=3[SRd_in][SRe_in][SRx_in];
[SRd_in]adelay=1,highpass=f=20:t=q:w=0.707,volume=1.00[SRd];
[SRe_in]adelay=10,highpass=f=280,lowpass=f=7000,allpass=f=1350:t=q:w=0.65,volume=0.42[SRe];
[SRx_in]adelay=24,highpass=f=600,lowpass=f=5000,allpass=f=820:t=q:w=0.70,allpass=f=2400:t=q:w=0.70,volume=0.17[SRx];
[SRd][SRe][SRx]amix=inputs=3:weights='1.00 0.90 0.80':normalize=0,lowshelf=f=250:g=0.5:t=q:w=0.7,highshelf=f=3500:g=0.1:t=q:w=0.8,volume=1.00[SR_out];
EOF

# AURA: allargamento posteriore. Due layer (diretto + allpass decorrelato), presenza medio-alta contenuta. Il più morbido tra i preset spaziali.
read -r -d '' SUR_FILTERS_AURA <<'EOF' || true
[SL]asplit=2[SLd_in][SLa_in];
[SLd_in]adelay=1,highpass=f=20:t=q:w=0.707,volume=1.00[SLd];
[SLa_in]adelay=8,highpass=f=800,lowpass=f=4500,allpass=f=1400:t=q:w=0.65,volume=0.22[SLa];
[SLd][SLa]amix=inputs=2:weights='1.00 0.85':normalize=0,volume=0.95[SL_out];
[SR]asplit=2[SRd_in][SRa_in];
[SRd_in]adelay=1,highpass=f=20:t=q:w=0.707,volume=1.00[SRd];
[SRa_in]adelay=9,highpass=f=800,lowpass=f=4500,allpass=f=1550:t=q:w=0.65,volume=0.22[SRa];
[SRd][SRa]amix=inputs=2:weights='1.00 0.85':normalize=0,volume=0.95[SR_out];
EOF

# VOICEITA: questo blocco applica solo HPF, senza espansione spaziale o guadagno aggiunto.
# Il microboost SL/SR a 3200 Hz, +0.2 dB, Q 1.2 viene applicato nel blocco finale di output.
read -r -d '' SUR_FILTERS_VOICEITA <<'EOF' || true
[SL]highpass=f=20:t=q:w=0.707[SL_out];
[SR]highpass=f=20:t=q:w=0.707[SR_out];
EOF

# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
# PROFILI PRESET
# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────

# Riusa presence, late, diretto e gain finale dal template legacy senza riscriverli.
# VHCF sostituisce l'unico ramo diretto con y=(1-beta)*x+beta*FIR(x), x=SLd/SRd.
# Rimuove il ramo height empirico, conservando i pesi del preset scelto.
build_vhcf_height_graph() {
  local line side expected weights template="$1"
  case "$SUR_MODE" in
    sonar) weights='1 0.6 0.4 0.2' ;;
    aegis) weights='1.05 0.80 0.70 0.45' ;;
    *) err "Template VHCF non previsto per $SUR_MODE" >&2; return 1 ;;
  esac
  # Ogni trasformazione richiede una sola occorrenza del frammento atteso.
  # Se cambia il template legacy, interrompere invece di produrre un graph parziale.
  for side in SL SR; do
    for expected in \
      "[${side}]asplit=4[${side}d_in][${side}p_in][${side}h_in][${side}late_in];" \
      $'\n'"[${side}d_in]" "[${side}d];" $'\n'"[${side}h_in]" "[${side}h];" \
      "[${side}d][${side}p][${side}h][${side}late]amix=inputs=4:weights='$weights':normalize=0,"; do
      if [[ "$template" != *"$expected"* || "${template#*"$expected"}" == *"$expected"* ]]; then
        err "Template VHCF incoerente: attesa una sola occorrenza di $expected" >&2
        return 1
      fi
    done
  done
  printf '[1:a:0]asplit=2[VHCF_SL][VHCF_SR];\n'
  while IFS= read -r line; do
    case "$line" in
      '[SL]asplit='*|'[SR]asplit='*)
        side="${line:1:2}"
        printf '[%s]asplit=3[%sd_in][%sp_in][%slate_in];\n' "$side" "$side" "$side" "$side"
        ;;
      '[SLh_in]'*|'[SRh_in]'*) ;; # Solo il ramo height legacy.
      '[SLp_in]'*|'[SRp_in]'*)
        side="${line:1:2}"
        printf '%s,volume=%s[%sp];\n' "${line%"[${side}p];"}" "$VHCF_PRESENCE_SCALE" "$side"
        ;;
      '[SLlate_in]'*|'[SRlate_in]'*)
        side="${line:1:2}"
        printf '%s,volume=%s[%slate];\n' "${line%"[${side}late];"}" "$VHCF_LATE_SCALE" "$side"
        ;;
      '[SLd_in]'*|'[SRd_in]'*)
          side="${line:1:2}"
          [[ "$line" == *"[${side}d];" ]] || { err "Ramo diretto VHCF incoerente: $side" >&2; return 1; }
          printf '%s,asplit=2[%sdry][%sfir_in];\n' "${line%"[${side}d];"}" "$side" "$side"
          printf '[%sfir_in][VHCF_%s]afir=%s[%swet];\n' "$side" "$side" "$VHCF_AFIR_OPTS" "$side"
          printf "[%sdry][%swet]amix=inputs=2:weights='%s %s':normalize=0:duration=first[%sd];\n" \
            "$side" "$side" "$VHCF_DIRECT_WEIGHT" "$VHCF_WET_WEIGHT" "$side"
        ;;
      '[SLd][SLp][SLh]'*|'[SRd][SRp][SRh]'*)
        side="${line:1:2}"
        line="${line//"[${side}h]"/}"
        line="${line/inputs=4/inputs=3}"
        line="${line/1 0.6 0.4 0.2/1 0.6 0.2}"
        printf '%s\n' "${line/1.05 0.80 0.70 0.45/1.05 0.80 0.45}"
        ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <<<"$1"
}

# Funzione per impostare i blocchi di processing in base al preset selezionato. Ogni preset ha un set specifico di filtri e guadagni.
set_preset_profile() {
  case "$SUR_MODE" in
    sonar)
      SUR_BLOCK="$SUR_FILTERS_SONAR"
      if [[ "$HEIGHT_ENGINE" != "legacy" ]]; then
        SUR_BLOCK="$(build_vhcf_height_graph "$SUR_FILTERS_SONAR")" || return 1
      fi
      VOICE_BLOCK="${VOICE_EQ_BASE}${VOICE_DELTA_SONAR}"
      DECORR_GAIN="$DECORR_GAIN_SONAR"
      MODE_TITLE="SONAR"
      ;;
    aegis)
      SUR_BLOCK="$SUR_FILTERS_AEGIS"
      if [[ "$HEIGHT_ENGINE" != "legacy" ]]; then
        SUR_BLOCK="$(build_vhcf_height_graph "$SUR_FILTERS_AEGIS")" || return 1
      fi
      VOICE_BLOCK="${VOICE_EQ_BASE}${VOICE_DELTA_AEGIS}"
      DECORR_GAIN="$DECORR_GAIN_AEGIS"
      MODE_TITLE="AEGIS"
      ;;
    aura)
      SUR_BLOCK="$SUR_FILTERS_AURA"
      VOICE_BLOCK="${VOICE_EQ_BASE}${VOICE_DELTA_AURA}"
      DECORR_GAIN="$DECORR_GAIN_AURA"
      MODE_TITLE="AURA"
      ;;
    wide)
      SUR_BLOCK="$SUR_FILTERS_WIDE"
      VOICE_BLOCK="${VOICE_EQ_BASE}${VOICE_DELTA_WIDE}"
      DECORR_GAIN="$DECORR_GAIN_WIDE"
      MODE_TITLE="WIDE"
      ;;
    voiceita)
      SUR_BLOCK="$SUR_FILTERS_VOICEITA"
      VOICE_BLOCK="${VOICE_DELTA_VOICEITA}"
      DECORR_GAIN="$DECORR_GAIN_VOICEITA"
      MODE_TITLE="VOICEITA"
      ;;
    *)
      err "Preset '$SUR_MODE' non riconosciuto."
      exit 1
      ;;
  esac
  if [[ ( "$SUR_MODE" == "sonar" || "$SUR_MODE" == "aegis" ) && "$HEIGHT_ENGINE" == "vhcf" ]]; then
    MODE_TITLE+=" VHCF"
  fi
  SUR_BLOCK="${SUR_BLOCK//__HEIGHT_GAIN_FILTER__/$HEIGHT_GAIN_FILTER}"
  case "$SUR_MODE" in
    sonar|aegis) info "Contributo verticale: intensita fissa (output 5.1)" ;;
  esac
}

# Funzione per costruire il blocco di split dei canali in ingresso con mapping posizionale.
build_input_split_graph() {
  local front_filters="highpass=f=20:t=q:w=0.707"
  cat <<EOF
[0:${A_STREAM_INDEX}]${INPUT_AFORMAT},
pan=5.1(side)|${INPUT_PAN_MAP}[base];
[base]channelsplit=channel_layout=5.1(side)[FL][FR][FC][LFE][SL][SR];
[FL]${front_filters}[FLp];
[FR]${front_filters}[FRp];
EOF
}

# Il blocco di processing surround psicoacustico: se DECORR_GAIN è 0, salto completamente la decorrelazione.
# VOICEITA usa questo bypass, senza ritardi o layer di ambienza.
build_surround_psycho_graph() {
  if [[ "${DECORR_GAIN:-0}" = "0" ]]; then
    cat <<EOF
[SL_out]anull[SL_final];
[SR_out]anull[SR_final];
EOF
  else
    cat <<EOF
[SL_out]asplit=2[SL_main][SL_air_in];
[SL_air_in]highpass=f=1600,lowpass=f=9500,adelay=12,allpass=f=1400:t=q:w=0.60,allpass=f=3400:t=q:w=0.65,equalizer=f=7200:t=q:w=2.0:g=-1.0,volume=${DECORR_GAIN}[SL_air];
[SL_main][SL_air]amix=inputs=2:weights='1 1':normalize=0[SL_final];
[SR_out]asplit=2[SR_main][SR_air_in];
[SR_air_in]highpass=f=1600,lowpass=f=9500,adelay=15,allpass=f=1650:t=q:w=0.60,allpass=f=3150:t=q:w=0.65,equalizer=f=7200:t=q:w=2.0:g=-1.0,volume=${DECORR_GAIN}[SR_air];
[SR_main][SR_air]amix=inputs=2:weights='1 1':normalize=0[SR_final];
EOF
  fi
}

# Blocco finale: microboost surround, limiter FC/LFE, join, master e trim finale.
# - nessun passa-alto sul LFE; il preparatore Atmos non ne applica per default;
#   ATMOS_HIGHPASS_HZ=20 nel preparatore e' una scelta opzionale e cumulativa;
# - il file resta 5.1 con un solo canale LFE; l'eventuale doppio sub (5.2) e' gestito dall'AVR;
# - unisce i sei canali in 5.1(side);
# - FL/FR: solo highpass 20 Hz prima del master;
# - nessuno shelf condiviso a 12 kHz; soglie lineari FC 0.89, LFE 0.90, master 0.92;
# - mantiene il limiter finale come protezione globale;
# - applica il trim statico ai sei canali dopo il master, prima della codifica.
# - EQ dei preset nei rispettivi rami.
build_output_join_graph() {
  # ABC solo sui segnali finali: nessuna modifica agli ingressi di VHCF/ambience.
  # FL/FR e surround non hanno limiter individuali: resta il solo master esistente.
  # Dopo preset e decorrelazione, prima dei limiter; una sola volta per surround.
  local surround_presence_gain="0.1"
  [[ "$SUR_MODE" = "voiceita" ]] && surround_presence_gain="0.2"
  cat <<EOF
[FLp]${ABC_MAINS_FILTER}aformat=channel_layouts=mono[FLf];
[FRp]${ABC_MAINS_FILTER}aformat=channel_layouts=mono[FRf];
[FCv]${ABC_MAINS_FILTER}${ABC_FC_FILTER:-}alimiter=${FC_LIMITER_OPTS},aformat=channel_layouts=mono[FCf];
[LFE]aformat=channel_layouts=mono,${ABC_BASS_FILTER}${ABC_LFE_FILTER}alimiter=limit=0.90:attack=2.0:release=120:level=0:latency=1[LFEf];
[SL_final]equalizer=f=3200:t=q:w=1.2:g=${surround_presence_gain},${ABC_MAINS_FILTER}aformat=channel_layouts=mono[SLf];
[SR_final]equalizer=f=3200:t=q:w=1.2:g=${surround_presence_gain},${ABC_MAINS_FILTER}aformat=channel_layouts=mono[SRf];
[FLf][FRf][FCf][LFEf][SLf][SRf]join=inputs=6:channel_layout=5.1(side):map=0.0-FL|1.0-FR|2.0-FC|3.0-LFE|4.0-SL|5.0-SR,
alimiter=${MASTER_LIMITER_OPTS},${FINAL_TRIM_FILTER}aformat=sample_fmts=fltp:sample_rates=48000:channel_layouts=5.1(side)[aout]
EOF
}

# Assembla cinque blocchi: input split, voce, surround del preset, decorrelazione e output join.
# Il microboost appartiene all'output join: riceve SL_final/SR_final dopo la decorrelazione
# (bypass in VOICEITA), prima di join 5.1 e processing finale condiviso.
build_filter_complex() {
  local input_graph psycho_graph output_graph
  input_graph="$(build_input_split_graph)"
  psycho_graph="$(build_surround_psycho_graph)"
  output_graph="$(build_output_join_graph)"
  printf '%s\n%s\n%s\n%s\n%s\n' "$input_graph" "$VOICE_BLOCK" "$SUR_BLOCK" "$psycho_graph" "$output_graph"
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

# Codifica la traccia DSP e copia gli altri stream nello stesso processo FFmpeg.
# Il contenitore MKV temporaneo passa il controllo di formato prima della pubblicazione.
encode_and_mux_output() {
  local output_file="$1" filter_complex="$2" orig_title encode_rc
  local -a cmd=(ffmpeg -hide_banner -nostdin -nostats -progress pipe:1 -xerror -loglevel warning -y)

  cmd+=(
    "${INPUT_DECODER_OPTS[@]}" -i "$CUR_FILE"
  )
  # Il media resta input 0; il FIR è sempre input 1 e non viene mai mappato in output.
  if [[ ( "$SUR_MODE" == "sonar" || "$SUR_MODE" == "aegis" ) && "$HEIGHT_ENGINE" == "vhcf" ]]; then
    cmd+=( -i "$VHCF_FIR" )
  fi
  cmd+=(
    -map_metadata 0 -map_chapters 0
    -filter_complex "$filter_complex"
    -map "0:V:0?" -c:v copy
    -map "0:s?" -c:s copy
    -map "0:t?" -c:t copy
    -map "[aout]" -c:a:0 "$OUT_CODEC" -b:a:0 "$BITRATE" -dialnorm -31 -ar:a:0 48000 -ac:a:0 6
    -metadata:s:a:0 title="${OUT_CODEC^^} 5.1 ${MODE_TITLE}"
    -disposition:a:0 default
  )

  [[ -n "$A_LANG" && "${A_LANG,,}" != "und" ]] && cmd+=( -metadata:s:a:0 language="$A_LANG" )

  if [[ "$KEEP_ORIG" = "si" ]]; then
    orig_title="$(get_audio_title_by_index "$CUR_FILE" "$A_STREAM_INDEX" || true)"
    [[ -z "${orig_title// }" ]] && orig_title="Original Audio"
    cmd+=( -map 0:"$A_STREAM_INDEX" -c:a:1 copy -metadata:s:a:1 title="$orig_title" -disposition:a:1 0 )
  fi

  cmd+=( "$output_file" )
  printf '==> Elaborazione in corso...\n' >&2
  # Mantiene visibili i messaggi FFmpeg, senza il giallo di Guessed Channel Layout.
  AV_LOG_FORCE_NOCOLOR=1 "${cmd[@]}" | show_processing_progress
  encode_rc=$?
  printf '\n' >&2
  return "$encode_rc"
}

# Controllo strutturale della traccia DSP primaria nel candidato MKV.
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
  [[ "$codec" == "$OUT_CODEC" && "$channels" == "6" && "$layout" == "5.1(side)" &&
     "$rate" == "48000" && "$default" == "1" ]]
}

# Riserva i temporanei sullo stesso filesystem dell'output; pubblica solo dopo
# il controllo di formato. Errori e interruzioni lasciano candidato e graph.
process_verified_output() {
  local graph="$1" work_dir mux_file
  work_dir="$(mktemp -d "$(dirname -- "$OUT_FILE")/.$(basename -- "${OUT_FILE%.mkv}").partial.XXXXXX")" || {
    err "Impossibile riservare la directory temporanea"
    return 1
  }
  section "ELABORAZIONE"
  info "Temporanei: $work_dir"
  mux_file="$work_dir/mux.mkv"
  printf '%s\n' "$graph" >"$work_dir/filter_complex.txt" || return 1

  if ! encode_and_mux_output "$mux_file" "$graph"; then
    err "Encoding/mux fallito; output finale invariato. Temporanei: $work_dir"
    return 1
  fi
  section "VERIFICA OUTPUT"
  if ! verify_mux_audio_layout "$mux_file"; then
    err "Traccia primaria non conforme ($OUT_CODEC, 5.1(side), 48 kHz, default). Temporanei: $work_dir"
    return 1
  fi
  if ! mv -f -- "$mux_file" "$OUT_FILE"; then
    err "Pubblicazione fallita; temporanei conservati: $work_dir"
    return 1
  fi
  # Solo file creati da questa esecuzione nella directory riservata da mktemp.
  rm -f -- "$work_dir/filter_complex.txt"
  rmdir -- "$work_dir" || warn "Directory temporanea conservata: $work_dir"
  printf '\n'
  info "Formato verificato: ${OUT_CODEC^^} | 5.1(side) | 48 kHz | traccia default"
  ok "Creato: $OUT_FILE"
  return 0
}

trap 'warn "Interrotto: temporanei conservati per il debug"; exit 130' INT
trap 'warn "Terminato: temporanei conservati per il debug"; exit 143' TERM

# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
# CICLO ELABORAZIONE
# ─────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
# Il ciclo principale elabora tutti i file trovati, uno alla volta. Per ogni file:
OVERWRITE_ALL=false
# Ogni comando del batch e' un nuovo processo: eredita la scelta "tutti"
# dal file temporaneo condiviso, creato e rimosso da run_processing.sh.
if [[ -n "${CLEARVOICE_BATCH_OVERWRITE_FILE:-}" && -f "$CLEARVOICE_BATCH_OVERWRITE_FILE" ]]; then
  OVERWRITE_ALL=true
fi
OK_COUNT=0
ERR_COUNT=0

for CUR_FILE in "${FILES[@]}"; do
  section "SORGENTE"
  info "Input: $CUR_FILE"
  # Se è stato specificato un file di input, lo uso. Altrimenti, controllo se il file è già stato processato (nome con suffisso _AC3_ o _EAC3_ + preset). Se sì, skippo il file e loggo un warning.
  if [[ -z "$INPUT_FILE" ]]; then
    case "$(basename "$CUR_FILE")" in
      *_AC3_Aegis.mkv|*_AC3_Sonar.mkv|*_AC3_Wide.mkv|*_AC3_Aura.mkv|*_AC3_Voice.mkv|*_AC3_Voiceita.mkv|\
      *_EAC3_Aegis.mkv|*_EAC3_Sonar.mkv|*_EAC3_Wide.mkv|*_EAC3_Aura.mkv|*_EAC3_Voice.mkv|*_EAC3_Voiceita.mkv|\
      *_AC3_Sonar_VHCF.mkv|*_EAC3_Sonar_VHCF.mkv|*_AC3_Sonar_NoHeight.mkv|*_EAC3_Sonar_NoHeight.mkv|\
      *_AC3_Aegis_VHCF.mkv|*_EAC3_Aegis_VHCF.mkv)
        warn "File già processato → salto: $CUR_FILE"
        continue
        ;;
    esac
  fi

  # Una sorgente senza 5.1 si salta; un errore di lettura deve far fallire il batch.
  if PROBE_RESULT=$(probe_audio_stream "$CUR_FILE"); then
    :
  else
    PROBE_STATUS=$?
    if [[ "$PROBE_STATUS" -eq 1 ]]; then
      warn "Nessuna traccia audio 5.1 idonea → salto: $CUR_FILE"
    else
      err "Probe audio fallito → salto: $CUR_FILE"
      ((ERR_COUNT++))
    fi
    continue
  fi
  IFS='|' read -r A_STREAM_INDEX A_CHANNELS A_LAYOUT A_IS_DEFAULT A_LANG <<<"$PROBE_RESULT"

  # Sanificazione: ffprobe su Windows può emettere CRLF; strip \r e spazi da A_CHANNELS.
  A_CHANNELS="${A_CHANNELS//[$'\r\n ']/}"

  # Se non è un 5.1, skippo il file prima ancora di fare il layout detection (evita warn fuorvianti).
  if ! [[ "$A_CHANNELS" =~ ^[0-9]+$ ]] || [[ "$A_CHANNELS" -ne 6 ]]; then
    warn "Non è un 5.1 (Canali: $A_CHANNELS) → Salto."
    continue
  fi

  # La DRC Dolby va esclusa prima del DSP: l'AVR non puo' annullarla nel render.
  # Opzione privata solo sullo stream AC3/EAC3 selezionato; altri codec invariati.
  A_CODEC=$(ffprobe -v error -select_streams "$A_STREAM_INDEX" \
    -show_entries stream=codec_name -of default=nw=1:nk=1 "$CUR_FILE" \
    2>/dev/null </dev/null) || { err "Probe codec fallito → salto: $CUR_FILE"; ((ERR_COUNT++)); continue; }
  A_CODEC="${A_CODEC//$'\r'/}"
  [[ -n "$A_CODEC" ]] || { err "Codec audio non rilevabile → salto: $CUR_FILE"; ((ERR_COUNT++)); continue; }
  INPUT_DECODER_OPTS=()
  case "$A_CODEC" in
    ac3|eac3)
      INPUT_DECODER_OPTS=("-drc_scale:${A_STREAM_INDEX}" 0)
      info "Decoder ${A_CODEC^^}: DRC Dolby disattivata prima del DSP"
      ;;
  esac

  # Normalizzo anche il layout: su Windows/Git Bash ffprobe può lasciare un CR finale.
  A_LAYOUT="${A_LAYOUT//$'\r'/}"

  # Mapping input robusto e non distruttivo: per ogni layout 5.1 supportato copio sempre
  # i sei canali per indice. Cosi' aformat non puo' attivare una rimappatura automatica.
  # Ordine canonico atteso: c0 FL, c1 FR, c2 FC, c3 LFE, c4 surround L, c5 surround R.
  # Per PCM/unknown e' un'assunzione sui campioni, non una prova dal titolo:
  # verificare l'identita' dei canali nel render prima della pubblicazione definitiva.
  INPUT_AFORMAT="aformat=sample_rates=48000:sample_fmts=fltp"
  INPUT_PAN_MAP="FL=c0|FR=c1|FC=c2|LFE=c3|SL=c4|SR=c5"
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

  # Imposto il profilo preset per questo file, costruisco il filter_complex dinamicamente, e preparo il comando ffmpeg. Se il file esiste già, chiedo conferma prima di sovrascrivere.
  report_atmos_source "$CUR_FILE"
  set_preset_profile || { ((ERR_COUNT++)); continue; }
  info "ABC: ${BASS_CONTROL^^} | Mains: ${MAINS_BASS_TRIM_DB} dB | LFE: ${LFE_TRIM_DB} dB | FC extra: $(LC_ALL=C printf '%+.2f' "$ABC_FC_EXTRA_DB") dB | Bass Trim legacy (6 canali): ${BASS_TRIM_DB} dB"
  OUT_FILE="${CUR_FILE%.*}_${OUT_CODEC^^}_${SUR_MODE^}.mkv"
  if [[ "$SUR_MODE" == "sonar" || "$SUR_MODE" == "aegis" ]]; then
    case "$HEIGHT_ENGINE" in
      vhcf) OUT_FILE="${OUT_FILE%.mkv}_VHCF.mkv" ;;
    esac
  fi

  # Se il file di output esiste già, chiedo conferma prima di sovrascrivere (con opzione "tutti" per sovrascrivere tutto senza chiedere).
  if [[ -f "$OUT_FILE" ]]; then
    if [[ "$OVERWRITE_ALL" == false ]]; then
      # Se la sessione è interattiva, chiedo conferma all'utente. Altrimenti, skippo il file e loggo un warning.
      # Preferisco il terminale già collegato a stdin (Git Bash/mintty).
      # Riapro /dev/tty solo quando stdin è rediretto.
      if [[ -t 0 ]]; then
        exec {CONFIRM_FD}<&0
      elif { exec {CONFIRM_FD}</dev/tty; } 2>/dev/null; then
        :
      else
        warn "Output già esistente e sessione non interattiva → salto: $OUT_FILE"
        continue
      fi
      if [[ -n "${CONFIRM_FD:-}" ]]; then
        # Il terminale puo' arrivare qui con -icrnl (osservato in Git Bash):
        # Invio produce CR, mentre read aspetta LF. Ripristino la conversione.
        if command -v stty >/dev/null 2>&1; then
          stty icrnl -igncr -inlcr <&"$CONFIRM_FD" 2>/dev/null || true
        fi
        echo -ne "${C_WARN} Il file '$OUT_FILE' esiste già. Sovrascrivere? [s/n/t]: "
        ans=""
        if ! read -r ans <&"$CONFIRM_FD"; then
          exec {CONFIRM_FD}<&-
          unset CONFIRM_FD
          warn "Conferma non leggibile → salto: $OUT_FILE"
          continue
        fi
        exec {CONFIRM_FD}<&-
        unset CONFIRM_FD
        ans="${ans//$'\r'/}"
        case "${ans,,}" in
          t|tutti)
            if [[ -n "${CLEARVOICE_BATCH_OVERWRITE_FILE:-}" ]]; then
              if ! printf 'all\n' > "$CLEARVOICE_BATCH_OVERWRITE_FILE"; then
                err "Impossibile condividere la scelta tutti con il batch → salto: $OUT_FILE"
                ((ERR_COUNT++))
                continue
              fi
            fi
            OVERWRITE_ALL=true
            info "God mode attivato: sovrascriverò tutto da qui in poi senza pietà."
            ;;
          s|si|y|yes)
            info "Piallo e sovrascrivo questo file."
            ;;
          *)
            info "Skippo '$CUR_FILE' e passo al prossimo."
            continue
            ;;
        esac
      else
        warn "Output già esistente e sessione non interattiva → salto: $OUT_FILE"
        continue
      fi
    else
      info "Sovrascrittura automatica di '$OUT_FILE'..."
    fi
  fi

  FILTER_COMPLEX="$(build_filter_complex)"
  if process_verified_output "$FILTER_COMPLEX"; then
    ((OK_COUNT++))
  else
    ((ERR_COUNT++))
  fi
done
# Log finale: riepilogo con exit code reale (1 se almeno un file è fallito).
# Conteggio per il solo riepilogo: ogni file termina in riuscito, fallito o saltato.
SKIP_COUNT=$(( ${#FILES[@]} - OK_COUNT - ERR_COUNT ))
section "ESITO ELABORAZIONE"
info "Riusciti: $OK_COUNT | Falliti: $ERR_COUNT | Saltati: $SKIP_COUNT"
if (( ERR_COUNT > 0 )); then
  err "Elaborazione completata con errori."
  exit 1
fi
# Nessun file effettivamente elaborato (tutti saltati: non-5.1, già processati o non interattivi):
# lo segnalo esplicitamente così un'automazione non scambia un "niente da fare" per un successo pieno.
if (( OK_COUNT == 0 )); then
  warn "Nessun file elaborato."
  exit 0
fi
exit 0
