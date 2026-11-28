#!/usr/bin/env bash
# renew-security-txt.sh : renouvelle et signe .well-known/security.txt
set -euo pipefail
export LC_ALL=C

readonly PRIMARY=911ED30B23D99B395918B95E8EFAD958AFC149A2
readonly SIGNKEY=CDF98632B25223ED
readonly WEBDIR="${WEBDIR:-${HOME}/inetdoc/.well-known}"
readonly PUBKEY="${WEBDIR}/pgp-key.txt"
readonly OUT="${WEBDIR}/security.txt"
readonly MIN_KEY_DAYS=60   # marge minimale avant expiration des clés
readonly MAX_FILE_DAYS=364 # RFC 9116 : moins d'un an
readonly SAFETY_DAYS=2     # Expires reste avant l'expiration de la sous-clé

die() {
	echo "ERREUR : $*" >&2
	exit 1
}
ok() { echo "OK     : $*"; }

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
gpg --with-colons --list-secret-keys "${PRIMARY}" |
	awk -F: -v id="${SIGNKEY}" '$1=="ssb" && $5 ~ id"$" && $15!="#" {f=1} END{exit !f}' ||
	die "clé secrète de ${SIGNKEY} absente de ce trousseau (stub '#')"
ok "clé secrète de signature disponible"

echo "== 2. Calcul de Expires =="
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

echo "== 3. Clé publique publiée =="
[[ -s ${PUBKEY} ]] || die "${PUBKEY} absent ou vide"
gpg --show-keys --with-colons --fingerprint "${PUBKEY}" | awk -F: '$1=="fpr"{print $10}' >"${TMP}/fprs"
grep -qx "${PRIMARY}" "${TMP}/fprs" || die "empreinte primaire absente de ${PUBKEY}"
grep -q "${SIGNKEY}$" "${TMP}/fprs" || die "sous-clé ${SIGNKEY} absente de ${PUBKEY} : réexporter la clé"
fingerprint_count=$(wc -l <"${TMP}/fprs")
ok "${fingerprint_count} empreintes dans pgp-key.txt, dont la sous-clé de signature"

echo "== 4. Génération et signature =="
cat >"${TMP}/security.txt.in" <<EOF
Contact: mailto:security@inetdoc.net
Contact: https://inetdoc.net/contact.html
Expires: ${EXPIRES}
Canonical: https://inetdoc.net/.well-known/security.txt
Encryption: https://inetdoc.net/.well-known/pgp-key.txt
Preferred-Languages: fr, en
Policy: https://inetdoc.net/security-policy.html
Acknowledgments: https://inetdoc.net/security/acknowledgements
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

echo "== 6. Déploiement =="
[[ -f ${OUT} ]] && cp -p "${OUT}" "${OUT}.bak"
install -m 644 "${TMP}/security.txt" "${OUT}.new" && mv "${OUT}.new" "${OUT}"
ok "${OUT} mis à jour (sauvegarde : ${OUT}.bak)"

echo "== 7. Contrôle en ligne (si joignable) =="
curl -sIL https://inetdoc.net/.well-known/security.txt | grep -iE '^HTTP|^content-type' || true
curl -sL https://inetdoc.net/.well-known/security.txt | grep '^Expires' || true
