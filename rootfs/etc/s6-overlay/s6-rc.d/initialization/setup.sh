set -euo pipefail

mkdir -p /data/scans /data/sane.d /tmp/scanservjs
CUPS_USER=$(bashio::config 'cups_username' 'print')
CUPS_PASS=$(bashio::config 'cups_password' '')
if ! id "$CUPS_USER" &>/dev/null; then
    useradd --groups=lp,lpadmin --create-home --home-dir="/home/$CUPS_USER" --shell=/usr/sbin/nologin "$CUPS_USER"
fi
if [[ -n "$CUPS_PASS" ]]; then
    printf '%s:%s\n' "$CUPS_USER" "$CUPS_PASS" | chpasswd
else
    bashio::log.warning 'Using default CUPS password; set cups_password in app configuration'
fi

if [[ ! -L /etc/cups ]]; then
    mkdir -p /data/cups
    cp -an /etc/cups/. /data/cups/
    rm -rf /etc/cups
    ln -s /data/cups /etc/cups
fi
if [[ ! -L /etc/sane.d ]]; then
    cp -an /etc/sane.d/. /data/sane.d/
    rm -rf /etc/sane.d
    ln -s /data/sane.d /etc/sane.d
fi

hostname=$(bashio::info.hostname)
result=$(bashio::api.supervisor GET /core/api/config true || true)
internal=$(jq -r '.internal_url // empty' <<< "$result" | cut -d/ -f3 | cut -d: -f1 || true)
external=$(jq -r '.external_url // empty' <<< "$result" | cut -d/ -f3 | cut -d: -f1 || true)
config=$(jq --arg internal "$internal" --arg external "$external" --arg hostname "$hostname" '{internal: $internal, external: $external, hostname: $hostname}' /data/options.json)
for pair in 'cupsd.conf:/etc/cups/cupsd.conf' 'avahi-daemon.conf:/etc/avahi/avahi-daemon.conf' 'sane.conf:/etc/sane.d/saned.conf' 'scanservjs.config.js:/data/scanservjs.config.js'; do
    tempio -template "/usr/share/${pair%%:*}.tempio" -out "${pair#*:}" <<< "$config"
done

packages=()
case "$(bashio::config 'printer_support' 'full')" in
    common) packages+=(printer-driver-escpr printer-driver-splix openprinting-ppds) ;;
    full) packages+=(printer-driver-all-enforce openprinting-ppds hpijs-ppds hp-ppd hplip libsane-hpaio) ;;
esac
langs=''
if bashio::config.exists 'ocr_languages'; then
    langs=$(bashio::config 'ocr_languages[]')
fi
labels="      { key: 'eng', name: 'English' }"
options="'eng'"
for lang in $langs; do
    case "$lang" in
        deu) name=German ;; fra) name=French ;; spa) name=Spanish ;;
        ita) name=Italian ;; por) name=Portuguese ;; nld) name=Dutch ;;
        rus) name=Russian ;; jpn) name=Japanese ;; ara) name=Arabic ;;
        chi_sim) name='Chinese (Simplified)' ;; chi_tra) name='Chinese (Traditional)' ;;
        *) continue ;;
    esac
    packages+=("tesseract-ocr-$lang")
    labels="$labels,\n      { key: '$lang', name: '$name' }"
    options="$options, '$lang'"
done
if ((${#packages[@]})); then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -o Dpkg::Options::=--force-confold "${packages[@]}"
    apt-get clean
    rm -rf /var/lib/apt/lists/*
fi
if [[ -f /data/sane.d/dll.conf ]] && ! grep -qx hpaio /data/sane.d/dll.conf; then
    printf '%s\n' hpaio >> /data/sane.d/dll.conf
fi
sed -i "s/      { key: 'eng', name: 'English' }/$labels/; s/options: \['eng'\]/options: [$options]/" /data/scanservjs.config.js
chown -R root:scanner /dev/bus/usb/ 2>/dev/null || true
chmod -R g+rw /dev/bus/usb/ 2>/dev/null || true
chown -R scanservjs:scanner /data/scans /tmp/scanservjs
chmod 750 /data/scans /tmp/scanservjs
rm -f /data/cups/cache/* /data/cups/remote.cache 2>/dev/null || true
