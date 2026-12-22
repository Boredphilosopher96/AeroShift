#!/bin/bash
# Run it once on your machine. Creates a self-signed certificate and saves it to the secrets of the GitHub repository, so
# that all the releases are signed with the same certificate. See "Signing releases" in dev-docs/development.md
set -e # Exit if one of commands exit with non-zero exit code
set -u # Treat unset variables and parameters other than the special parameters ‘@’ or ‘*’ as an error
set -o pipefail # Any command failed in the pipe fails the whole pipe

repo="Boredphilosopher96/AeroShift"
backup="$HOME/aeroshift-codesign.p12"
force=0
while test $# -gt 0; do
    case $1 in
        --repo) repo="$2"; shift 2;;
        --backup) backup="$2"; shift 2;;
        --force) force=1; shift;;
        *) echo "Unknown option $1. Usage: $0 [--repo <owner/name>] [--backup <path>] [--force]" > /dev/stderr; exit 1;;
    esac
done

openssl=/usr/bin/openssl # 'security import' can't read .p12 files that are created by OpenSSL 3+ with default settings

gh auth status > /dev/null 2>&1 || { echo "Please run 'gh auth login' first" > /dev/stderr; exit 1; }
secrets="$(gh secret list --repo "$repo")"
if grep -q "^CODESIGN_P12_BASE64" <<< "$secrets" && test $force = 0; then
    echo "$repo already has a certificate. If you replace it, all the users have to grant the Accessibility permission again." > /dev/stderr
    echo "Use --force to proceed" > /dev/stderr
    exit 1
fi

if test -e "$backup"; then
    echo "Using the existing certificate $backup"
    read -rsp "Password of the certificate: " password; echo
    export password
else
    echo "Choose a password for the certificate, and save it to your password manager"
    read -rsp "Password: " password; echo
    read -rsp "Repeat the password: " password2; echo
    test "$password" = "$password2" || { echo "Passwords don't match" > /dev/stderr; exit 1; }
    test ${#password} -ge 8 || { echo "The password must have at least 8 characters" > /dev/stderr; exit 1; }
    export password

    umask 077
    work_dir="$(mktemp -d)"
    trap 'rm -rf "$work_dir"' EXIT
    cat > "$work_dir/openssl.conf" <<< "
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = aeroshift-codesign-certificate
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
"
    # 20 years. The certificate must outlive all the releases
    $openssl req -x509 -newkey rsa:2048 -sha256 -days 7300 -nodes -config "$work_dir/openssl.conf" \
        -keyout "$work_dir/key.pem" -out "$work_dir/cert.pem" 2> /dev/null
    $openssl pkcs12 -export -name aeroshift-codesign-certificate -passout env:password \
        -inkey "$work_dir/key.pem" -in "$work_dir/cert.pem" -out "$work_dir/certificate.p12"
    mv -n "$work_dir/certificate.p12" "$backup"
fi

$openssl pkcs12 -in "$backup" -passin env:password -nokeys 2> /dev/null | $openssl x509 -noout -fingerprint -sha1 -enddate 2> /dev/null ||
    { echo "Can't read $backup. Is the password correct?" > /dev/stderr; exit 1; }

base64 -i "$backup" | gh secret set CODESIGN_P12_BASE64 --repo "$repo"
printf '%s' "$password" | gh secret set CODESIGN_P12_PASSWORD --repo "$repo"

echo
echo "Done. The next release will be signed."
echo "Move $backup to a safe place. If it's lost, all the users will have to grant the permission again"
