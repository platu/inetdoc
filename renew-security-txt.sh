#!/usr/bin/env bash
# renew-security-txt.sh : renouvelle et signe .well-known/security.txt,
# puis génère le répertoire WKD (méthode directe) à partir de pgp-key.txt.
# Usage : renew-security-txt.sh [--wkd-only]
# Les identifiants de clé sont lus dans renew-security-txt.env (format dotenv).
set -euo pipefail
export LC_ALL=C
if GPG_TTY=$(tty 2>/dev/null); then export GPG_TTY; fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/renew-security-txt.env}"
readonly DOMAIN=inetdoc.net
readonly ADDRS=(security philippe.latu) # parties locales publiées en WKD
readonly WEBDIR="${WEBDIR:-${HOME}/inetdoc/.well-known}"
readonly PUBKEY="${WEBDIR}/pgp-key.txt"
readonly OUT="${WEBDIR}/security.txt"
readonly WKDDIR="${WEBDIR}/openpgpkey"
readonly MIN_KEY_DAYS=60   # marge minimale avant expiration des clés
readonly MAX_FILE_DAYS=364 # RFC 9116 : moins d'un an
readonly SAFETY_DAYS=2     # Expires reste avant l'expiration de la sous-clé

die() {
	echo "ERREUR : $*" >&2
	exit 1
}
ok() { echo "OK     : $*"; }

MODE=all
case "${1:-}" in
"") ;;
--wkd-only) MODE=wkd ;;
*) die "usage : ${0##*/} [--wkd-only]" ;;
esac

# load_env <fichier> : lit des lignes CLE=VALEUR (dotenv), sans exécuter de code
load_env() {
	local file=$1 line key value
	[[ -r ${file} ]] || die "fichier d'environnement introuvable ou illisible : ${file}"
	while IFS= read -r line || [[ -n ${line} ]]; do
		line=${line#"${line%%[![:space:]]*}"} # supprime les espaces de début
		line=${line%"${line##*[![:space:]]}"} # supprime les espaces de fin
		[[ -z ${line} || ${line} == \#* ]] && continue
		line=${line%% \#*} # commentaire en fin de ligne
		line=${line#export }
		[[ ${line} =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || die "ligne invalide dans ${file} : ${line}"
		key=${BASH_REMATCH[1]}
		value=${BASH_REMATCH[2]}
		case ${value} in
		\"*\") value=${value:1:-1} ;;
		\'*\') value=${value:1:-1} ;;
		*) ;;
		esac
		case ${key} in
		PRIMARY | SIGNKEY) printf -v "${key}" '%s' "${value}" ;;
		*) die "variable inconnue dans ${file} : ${key}" ;;
		esac
	done <"${file}"
}

PRIMARY=""
SIGNKEY=""
load_env "${ENV_FILE}"
PRIMARY=${PRIMARY//[[:space:]]/}
PRIMARY=${PRIMARY^^}
SIGNKEY=${SIGNKEY//[[:space:]]/}
SIGNKEY=${SIGNKEY^^}
[[ ${PRIMARY} =~ ^[0-9A-F]{40}$ ]] || die "PRIMARY (${ENV_FILE}) : 40 caractères hexadécimaux attendus"
[[ ${SIGNKEY} =~ ^[0-9A-F]{16}$ ]] || die "SIGNKEY (${ENV_FILE}) : 16 caractères hexadécimaux attendus"
readonly PRIMARY SIGNKEY

NOW=$(date -u +%s)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# key_field <keyid> <type pub|sub> : affiche "validité expiration"
key_field() {
	gpg --with-colons --list-keys "${PRIMARY}" | awk -F: -v id="$1" -v t="$2" \
		'$1==t && $5 ~ id"$" {print $2, ($7==""?0:$7); exit}'
}

# check_key <libellé> <keyid> <type> : vérifie statut et marge, renvoie l'expiration (epoch)
check_key() {
	local label=$1 id=$2 type=$3 validity exp days key_fields expiry
	key_fields=$(key_field "${id}" "${type}")
	read -r validity exp <<<"${key_fields}" || true
	[[ -n ${validity:-} ]] || die "${label} (${id}) introuvable dans le trousseau"
	case "${validity}" in
	e) die "${label} (${id}) est EXPIRÉE" ;;
	r) die "${label} (${id}) est RÉVOQUÉE" ;;
	- | q | n | m | f | u) ;;
	*) die "${label} (${id}) a un statut de validité inattendu (${validity})" ;;
	esac
	[[ ${exp} -ne 0 ]] || {
		echo "OK     : ${label} (${id}) sans expiration" >&2
		echo 0
		return
	}
	days=$(((exp - NOW) / 86400))
	expiry=$(date -u -d @"${exp}" +%F)
	((exp > NOW)) || die "${label} (${id}) a expiré le ${expiry}"
	((days >= MIN_KEY_DAYS)) ||
		die "${label} (${id}) expire le ${expiry} (dans ${days} j < ${MIN_KEY_DAYS} j) : prolonger la clé"
	echo "OK     : ${label} (${id}) valide jusqu'au ${expiry} (${days} j)" >&2
	echo "${exp}"
}

echo "== 1. Validité des clés =="
PRIM_EXP=$(check_key "Clé primaire" "${PRIMARY: -16}" pub)
SIGN_EXP=$(check_key "Sous-clé de signature" "${SIGNKEY}" sub)
if [[ ${MODE} == all ]]; then
	gpg --with-colons --list-secret-keys "${PRIMARY}" |
		awk -F: -v id="${SIGNKEY}" '$1=="ssb" && $5 ~ id"$" && $15!="#" {f=1} END{exit !f}' ||
		die "clé secrète de ${SIGNKEY} absente de ce trousseau (stub '#')"
	ok "clé secrète de signature disponible"
fi

echo "== 2. Clé publique publiée =="
[[ -s ${PUBKEY} ]] || die "${PUBKEY} absent ou vide"
gpg --show-keys --with-colons --fingerprint "${PUBKEY}" | awk -F: '$1=="fpr"{print $10}' >"${TMP}/fprs"
grep -qx "${PRIMARY}" "${TMP}/fprs" || die "empreinte primaire absente de ${PUBKEY}"
grep -q "${SIGNKEY}$" "${TMP}/fprs" || die "sous-clé ${SIGNKEY} absente de ${PUBKEY} : réexporter la clé"
gpg --show-keys --with-colons "${PUBKEY}" | awk -F: '$1=="uid"{print $10}' >"${TMP}/uids"
for addr in "${ADDRS[@]}"; do
	grep -qF "<${addr}@${DOMAIN}>" "${TMP}/uids" || die "uid ${addr}@${DOMAIN} absent de ${PUBKEY} : réexporter la clé"
done
PUB_EXP=$(gpg --show-keys --with-colons "${PUBKEY}" |
	awk -F: -v id="${SIGNKEY}" '$1=="sub" && $5 ~ id"$" {print ($7==""?0:$7)}')
[[ ${PUB_EXP} == "${SIGN_EXP}" ]] ||
	die "expiration de la sous-clé dans pgp-key.txt (${PUB_EXP}) différente du trousseau (${SIGN_EXP}) : réexporter"
fingerprint_count=$(wc -l <"${TMP}/fprs")
ok "${fingerprint_count} empreintes dans pgp-key.txt, uid et expiration de la sous-clé cohérents"

if [[ ${MODE} == all ]]; then
	echo "== 3. Calcul de Expires =="
	LIMIT=$((NOW + MAX_FILE_DAYS * 86400))
	if ((SIGN_EXP != 0)); then
		CAP=$((SIGN_EXP - SAFETY_DAYS * 86400))
		((CAP < LIMIT)) && LIMIT=${CAP}
	fi
	((PRIM_EXP != 0 && PRIM_EXP - 86400 < LIMIT)) && LIMIT=$((PRIM_EXP - 86400))
	EXPIRES="$(date -u -d @"${LIMIT}" +%F)T00:00:00Z"
	EXP_EPOCH=$(date -u -d "${EXPIRES}" +%s)
	((EXP_EPOCH - NOW > 30 * 86400)) || die "Expires (${EXPIRES}) trop proche : prolonger d'abord les clés"
	ok "Expires: ${EXPIRES} (dans $(((EXP_EPOCH - NOW) / 86400)) j)"

	echo "== 4. Génération et signature =="
	cat >"${TMP}/security.txt.in" <<EOF
Contact: mailto:security@${DOMAIN}
Contact: https://${DOMAIN}/contact.html
Expires: ${EXPIRES}
Canonical: https://${DOMAIN}/.well-known/security.txt
Encryption: https://${DOMAIN}/.well-known/pgp-key.txt
Preferred-Languages: fr, en
Policy: https://${DOMAIN}/security-policy.html
Acknowledgments: https://${DOMAIN}/security/acknowledgements
EOF
	gpg --local-user "${SIGNKEY}!" --digest-algo SHA512 --clearsign \
		--output "${TMP}/security.txt" "${TMP}/security.txt.in"
	ok "fichier signé"

	echo "== 5. Vérification avec un trousseau vierge =="
	export GNUPGHOME="${TMP}/gnupg"
	mkdir -m 700 "${GNUPGHOME}"
	gpg --quiet --import "${PUBKEY}" 2>/dev/null
	VALID=$(gpg --status-fd 1 --verify "${TMP}/security.txt" 2>/dev/null | awk '$2=="VALIDSIG"{print $3}')
	[[ ${VALID} == *"${SIGNKEY}" ]] || die "signature invalide ou faite par une autre clé (${VALID})"
	ok "signature valide, clé ${VALID}"
	grep -q "^Expires: ${EXPIRES}\$" "${TMP}/security.txt" || die "Expires incohérent dans le fichier signé"
	unset GNUPGHOME

	echo "== 6. Déploiement de security.txt (dépôt local) =="
	[[ -f ${OUT} ]] && cp -p "${OUT}" "${OUT}.bak"
	install -m 644 "${TMP}/security.txt" "${OUT}.new" && mv "${OUT}.new" "${OUT}"
	ok "${OUT} mis à jour (sauvegarde : ${OUT}.bak)"
fi

echo "== 7. Génération WKD (méthode directe) =="
WKD_STAGE="${TMP}/openpgpkey"
mkdir -p "${WKD_STAGE}/hu"
: >"${WKD_STAGE}/policy"
gpg --dearmor <"${PUBKEY}" >"${TMP}/key.bin"
wkd_hashes=$(gpg --show-keys --with-wkd-hash "${PUBKEY}" |
	grep -oE "[ybndrfg8ejkmcpqxot1uwisza345h769]{32}@${DOMAIN//./\\.}" |
	sed 's/@.*//' | sort -u) || true
wkd_count=$(wc -w <<<"${wkd_hashes}")
((wkd_count == ${#ADDRS[@]})) ||
	die "${wkd_count} hachage(s) WKD trouvé(s) pour ${DOMAIN}, ${#ADDRS[@]} attendu(s)"
for h in ${wkd_hashes}; do
	cp "${TMP}/key.bin" "${WKD_STAGE}/hu/${h}"
done
sort "${TMP}/fprs" >"${TMP}/fprs.sorted"
for f in "${WKD_STAGE}"/hu/*; do
	gpg --show-keys --with-colons "${f}" | awk -F: '$1=="fpr"{print $10}' | sort |
		diff -q - "${TMP}/fprs.sorted" >/dev/null || die "contenu WKD incohérent : ${f##*/}"
done
rm -rf "${WKDDIR}"
cp -a "${WKD_STAGE}" "${WKDDIR}"
chmod -R a+rX "${WKDDIR}"
ok "WKD généré : ${wkd_count} fichier(s) dans ${WKDDIR}/hu"

echo "== 8. Contrôle en ligne (valable après commit et déploiement) =="
curl -sIL "https://${DOMAIN}/.well-known/security.txt" | grep -iE '^HTTP|^content-type' || true
curl -sL "https://${DOMAIN}/.well-known/security.txt" | grep '^Expires' || true
for f in "${WKDDIR}"/hu/*; do
	h=${f##*/}
	printf 'WKD %s : ' "${h}"
	curl -s -o /dev/null -w '%{http_code} %{content_type}\n' \
		"https://${DOMAIN}/.well-known/openpgpkey/hu/${h}" || true
done
