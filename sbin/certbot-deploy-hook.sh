#!/usr/bin/env bash

# Deploy hook for certbot and acme.sh.
#
# certbot: add to root's crontab:
# 30 5 1,15 * * /usr/local/bin/certbot renew -q --reuse-key --deploy-hook '/srv/scripts/sbin/certbot-deploy-hook.sh'
#
# acme.sh: pass --reloadcmd '/srv/scripts/sbin/certbot-deploy-hook.sh' when issuing or installing
#
# To run manually, use one of:
# sudo /srv/scripts/sbin/certbot-deploy-hook.sh /etc/letsencrypt/live/DOMAINNAME
# sudo /srv/scripts/sbin/certbot-deploy-hook.sh /etc/acme/DOMAINNAME
# sudo RENEWED_LINEAGE=/etc/letsencrypt/live/DOMAINNAME /srv/scripts/sbin/certbot-deploy-hook.sh
# sudo CERT_PATH=/etc/acme/DOMAINNAME /srv/scripts/sbin/certbot-deploy-hook.sh
#
# Set debug=1 in the environment for extra logging.
# Exit status is non-zero if any deploy step failed; the remaining steps still run.

# Needed for wildcard certs
set -o noglob

# Files this script creates (keys, pfx, archives) are private unless a step sets a mode
umask 077

have() { command -v "$1" > /dev/null 2>&1; }

hostname=${HOSTNAME:-$(uname -n)}
hostname=${hostname%%.*}
progname=${0##*/}
progname=${progname%.sh}

print_log() { date +"%b %e %H:%M:%S $hostname $progname[$$]: $*"; }
err() { print_log "Error: $*" >&2; }
die() { err "$*"; exit 1; }
debug_log() { [ -n "$debug" ] && print_log "$*"; return 0; }

usage() { echo "usage: $0 [/etc/acme/DOMAINNAME|/etc/letsencrypt/live/DOMAINNAME]" >&2; exit 1; }

## Work out which certificate we are deploying

if [ -n "$1" ]; then
  arg=${1%/}
  case $arg in
    /etc/letsencrypt/*) RENEWED_LINEAGE=/etc/letsencrypt/live/${arg##*/} ;;
    /etc/acme/*)        unset RENEWED_LINEAGE CA_CERT_PATH CERT_FULLCHAIN_PATH CERT_KEY_PATH
                        CERT_PATH=$arg ;;
    *)                  usage ;;
  esac
fi

if [ -n "$RENEWED_LINEAGE" ]; then
  # certbot: $RENEWED_LINEAGE is /etc/letsencrypt/live/CERTNAME
  RENEWED_LINEAGE=${RENEWED_LINEAGE%/}
  CERT_PATH=$RENEWED_LINEAGE/cert.pem
  CA_CERT_PATH=$RENEWED_LINEAGE/chain.pem
  CERT_FULLCHAIN_PATH=$RENEWED_LINEAGE/fullchain.pem
  CERT_KEY_PATH=$RENEWED_LINEAGE/privkey.pem
  config_home=${RENEWED_LINEAGE%/*/*}
  domain=${RENEWED_LINEAGE##*/}
elif [ -n "$CERT_PATH" ]; then
  # acme.sh: CERT_PATH is the domain directory, or the .cer file (as exported to --reloadcmd).
  # acme.sh names wildcard directories "*.domain" and ECC certs "DOMAIN_ecc".
  CERT_PATH=${CERT_PATH%/}
  if [ -d "$CERT_PATH" ]; then
    acme_dir=$CERT_PATH
    domain=${acme_dir##*/}
    domain=${domain%_ecc}
    CERT_PATH=$acme_dir/$domain.cer
  else
    acme_dir=${CERT_PATH%/*}
    domain=${CERT_PATH##*/}
    domain=${domain%.cer}
  fi
  CA_CERT_PATH=${CA_CERT_PATH:-$acme_dir/ca.cer}
  CERT_FULLCHAIN_PATH=${CERT_FULLCHAIN_PATH:-$acme_dir/fullchain.cer}
  CERT_KEY_PATH=${CERT_KEY_PATH:-$acme_dir/$domain.key}
  config_home=${acme_dir%/*}
  # Certs installed outside the acme.sh home (--cert-file etc.) still use /etc/acme/domains.ini
  [ ! -r "$config_home/domains.ini" ] && [ -r /etc/acme/domains.ini ] && config_home=/etc/acme
else
  err "CERT_PATH (acme.sh) or RENEWED_LINEAGE (certbot) must be set"
  usage
fi

safe_domain=${domain//\*/wildcard}

[ -n "$domain" ] || die "Cannot work out the domain name"
[ -d "$config_home" ] || die "Cannot find config_home directory ($config_home)"
for f in "$CERT_PATH" "$CA_CERT_PATH" "$CERT_FULLCHAIN_PATH" "$CERT_KEY_PATH"; do
  [ -r "$f" ] || die "Cannot read $f"
done

# Refuse to deploy a key that does not belong to the cert
cert_pub=$(openssl x509 -noout -pubkey -in "$CERT_PATH" | openssl pkey -pubin -outform DER 2> /dev/null | sha256sum)
key_pub=$(openssl pkey -in "$CERT_KEY_PATH" -pubout -outform DER 2> /dev/null | sha256sum)
[ "$cert_pub" = "$key_pub" ] || die "$CERT_KEY_PATH does not match $CERT_PATH"

debug_log "domain=$domain safe_domain=$safe_domain config_home=$config_home"
debug_log "CERT_PATH=$CERT_PATH CA_CERT_PATH=$CA_CERT_PATH"
debug_log "CERT_FULLCHAIN_PATH=$CERT_FULLCHAIN_PATH CERT_KEY_PATH=$CERT_KEY_PATH"

## Settings

inifile=$config_home/domains.ini

# Example $config_home/domains.ini
#[example.com]
#services=nginx,smtpd
#docker=homeassistant,plex,caddy=/srv/docker/caddy,smtpd=/srv/docker/mail/compose.yaml
#plex_domain=plex.example.com
#plex_password=PlexSSLPass
#docker_compose_yaml=/path/to/docker-compose.yml
#docker_reload=web:nginx,proxy:caddy,plex:restart
#
#[fkb.example.com]
#fully_kiosk_browser=1
#cmdfile=/root/.fkburl
#webdir=/var/www/html
#weburl=http://192.168.0.1
#
#[router.example.com]
#mikrotik_router=router.example.com
#mikrotik_user=certdeploy
#mikrotik_key=/root/.ssh/mikrotik_ed25519
#mikrotik_services=www-ssl,api-ssl

## services is a comma separated list of systemd services to be reloaded (or restarted
##   if the service has no reload action), via systemctl reload-or-restart
## docker is a comma separated list of docker compose services to be restarted.
##   Each entry is either SERVICE, which uses docker_compose_yaml
##   (default: /srv/docker/compose.yaml), or SERVICE=PATH, where PATH is a compose
##   file or a project directory containing compose.yaml, compose.yml,
##   docker-compose.yaml or docker-compose.yml. Paths cannot contain spaces or commas.
##   Services that share a compose file are restarted together.
## Some services can load a new cert without a container restart. Services named
##   caddy, nginx or postgres are reloaded instead of restarted:
##     caddy:    caddy reload --force (run in /etc/caddy, admin API on 127.0.0.1:2019)
##     nginx:    nginx -t && nginx -s reload
##     postgres: SIGHUP (postgres re-reads its ssl files on reload)
##   If a reload fails, the service is restarted instead.
## docker_reload is a comma separated list of SERVICE:TYPE overrides, where TYPE is
##   caddy, nginx, postgres or restart. Use it when a service's name doesn't match what
##   it runs (web:nginx), or to force a restart (nginx:restart).

## For Plex:
## plex_domain is the friendly name stored in the pfx file
## plex_password is the pfx password (default: PlexSSLPass); it must match Plex's settings

## For Fully Kiosk Browser:
## The script /srv/scripts/sbin/gen_fully_cert script must exist
## cmdfile is a file that contains the REST command url for FKB like
##   fullykioskcommand="https://fkb.example.com:2323/?password=fkbpassword&type=json"
## webdir is a path on the system running this script to copy the FKB cert zip file to
## weburl is the URL to the web server on the system running this script from where FKB
## can download the cert zip file

## For MikroTik RouterOS (v7):
## mikrotik_router is the router's hostname or IP (ssh must be enabled)
## mikrotik_user defaults to $SUDO_USER, then $LOGNAME
## mikrotik_key is the ssh private key used to log in (required)
## mikrotik_services is a comma separated list of /ip service entries to switch to the
##   new cert (default: www-ssl)
## Each cert is imported under a unique name (DOMAIN_NOTAFTER), assigned to the services,
## then older certs named DOMAIN or DOMAIN_* that no ip service uses are removed.

# Use /etc/pki/tls on Red Hat style systems, /etc/ssl elsewhere; SSLDIR overrides
if [ -n "$SSLDIR" ]; then
  ssldir=$SSLDIR
elif [ -d /etc/pki/tls/private ] && [ ! -d /etc/ssl/private ]; then
  ssldir=/etc/pki/tls
else
  ssldir=/etc/ssl
fi

libpath="${0%/*}"/../lib:$HOME/src/scripts/lib:/srv/scripts/lib
PATH="$libpath" . _config 2> /dev/null || die "Cannot load _config library"

if [ -r "$inifile" ]; then
  services_list=$(get_config_value "$inifile" "$safe_domain" services)
  docker_list=$(get_config_value "$inifile" "$safe_domain" docker)
  plex_domain=$(get_config_value "$inifile" "$safe_domain" plex_domain)
  plex_password=$(get_config_value "$inifile" "$safe_domain" plex_password)
  fully_kiosk_browser=$(get_config_value "$inifile" "$safe_domain" fully_kiosk_browser)
  splunkdir=$(get_config_value "$inifile" "$safe_domain" splunkdir)
  postgresuser=$(get_config_value "$inifile" "$safe_domain" postgresuser)
  postgresdir=$(get_config_value "$inifile" "$safe_domain" postgresdir)
  webdir=$(get_config_value "$inifile" "$safe_domain" webdir)
  weburl=$(get_config_value "$inifile" "$safe_domain" weburl)
  cmdfile=$(get_config_value "$inifile" "$safe_domain" cmdfile)
  docker_compose_yaml=$(get_config_value "$inifile" "$safe_domain" docker_compose_yaml)
  docker_reload=$(get_config_value "$inifile" "$safe_domain" docker_reload)
  mikrotik_router=$(get_config_value "$inifile" "$safe_domain" mikrotik_router)
  mikrotik_user=$(get_config_value "$inifile" "$safe_domain" mikrotik_user)
  mikrotik_key=$(get_config_value "$inifile" "$safe_domain" mikrotik_key)
  mikrotik_services=$(get_config_value "$inifile" "$safe_domain" mikrotik_services)
else
  print_log "No $inifile; only copying cert files"
fi

## Deploy steps. Each returns non-zero on failure.

deploy_local_files() {
  local crt=$ssldir/certs/$safe_domain.crt
  local ca=$ssldir/certs/${safe_domain}_ca.crt
  local bundle=$ssldir/certs/${safe_domain}_bundle.pem
  local key=$ssldir/private/$safe_domain.key
  local archive=$ssldir/private/${safe_domain}_archive.pem

  print_log "Copying cert files to $ssldir"
  install -m 644 -o root -g root "$CERT_PATH" "$crt" &&
    install -m 644 -o root -g root "$CA_CERT_PATH" "$ca" &&
    install -m 644 -o root -g root "$CERT_FULLCHAIN_PATH" "$bundle" ||
    { err "Copying certs to $ssldir/certs failed"; return 1; }

  # Copy the private key only if it is new or has changed
  if ! cmp -s "$CERT_KEY_PATH" "$key"; then
    install -m 600 -o root -g root "$CERT_KEY_PATH" "$key" ||
      { err "Copying key to $key failed"; return 1; }
  fi

  cat "$CERT_KEY_PATH" "$CERT_FULLCHAIN_PATH" > "$archive" &&
    chmod 600 "$archive" && chown root:root "$archive" &&
    touch -r "$CERT_FULLCHAIN_PATH" "$archive" ||
    { err "Writing $archive failed"; return 1; }
}

# If plex_domain is defined in the ini file, generate the Plex pfx file
deploy_plex() {
  [ -n "$plex_domain" ] || return 0
  print_log "Updating Plex pfx file"
  # As of Plex 1.32.0.6918 including a switch to OpenSSLv3, less secure encryption methods were dropped
  # https://forums.plex.tv/t/pms-ssl-uses-plex-direct-lets-encrypt-ssl-certificate-instead-of-custom-configured-certificate/837747
  openssl pkcs12 -export \
    -in "$CERT_FULLCHAIN_PATH" -inkey "$CERT_KEY_PATH" \
    -out "$ssldir/private/${safe_domain}_archive.pfx" -name "$plex_domain" \
    -password "pass:${plex_password:-PlexSSLPass}" \
    -certpbe AES-256-CBC -keypbe AES-256-CBC -macalg SHA256 ||
    { err "Creating Plex pfx file failed"; return 1; }
}

# If fully_kiosk_browser is defined in the ini file, generate and push the zip file FKB wants
deploy_fkb() {
  [ -n "$fully_kiosk_browser" ] || return 0
  local gen=/srv/scripts/sbin/gen_fully_cert tmpdir fullykioskcommand zipfile=$ssldir/private/$safe_domain.p12.zip
  local missing=
  [ -n "$weburl" ] || missing+=" weburl"
  [ -d "$webdir" ] || missing+=" webdir"
  [ -r "$cmdfile" ] || missing+=" cmdfile"
  [ -x "$gen" ] || missing+=" $gen"
  have zip || missing+=" zip"
  have curl || missing+=" curl"
  [ -z "$missing" ] || { err "Cannot update Fully Kiosk Browser cert for $safe_domain, missing:$missing"; return 1; }

  . "$cmdfile"
  [ -n "$fullykioskcommand" ] || { err "fullykioskcommand not defined in $cmdfile"; return 1; }
  debug_log "fullykioskcommand=$fullykioskcommand"

  print_log "Updating Fully Kiosk Browser cert for $safe_domain"
  "$gen" "$CERT_KEY_PATH" "$CERT_PATH" "$safe_domain" || { err "$gen failed"; return 1; }

  tmpdir=$(mktemp -d "$webdir/tmpdir.XXXXXXXXXXXXXXXXXX") || { err "Cannot create temp dir in $webdir"; return 1; }
  # Always remove the web-reachable copy, even if a step below fails
  trap 'rm -rf "$tmpdir"; trap - RETURN' RETURN
  cp "$zipfile" "$tmpdir" || { err "Cannot copy $zipfile"; return 1; }
  chmod -R o+rX "$tmpdir"

  local fkb="curl -kfsS -o /dev/null"
  $fkb "$fullykioskcommand&cmd=deleteFile&filename=/storage/emulated/0/Android/data/de.ozerov.fully/fully-remote-admin-ca.p12"
  sleep 2
  $fkb "$fullykioskcommand&cmd=loadZipFile&url=$weburl/${tmpdir##*/}/$safe_domain.p12.zip&dir=/storage/emulated/0" ||
    { err "Fully Kiosk Browser did not load the cert zip"; return 1; }
  sleep 2
  $fkb "$fullykioskcommand&cmd=restartApp" || { err "Fully Kiosk Browser restart failed"; return 1; }
}

# Reload (or restart) systemd services
restart_services() {
  [ -n "$services_list" ] || return 0
  local rc=0
  if [[ ,$services_list, = *,splunk,* ]]; then
    if [ -n "$splunkdir" ]; then
      local dir=$splunkdir/etc/auth/letsencrypt
      mkdir -p "$dir" &&
        cat "$CERT_PATH" "$CERT_KEY_PATH" "$CA_CERT_PATH" > "$dir/server.pem" &&
        chmod 600 "$dir/server.pem" &&
        chown -R splunk:splunk "$dir" ||
        { err "Writing $dir/server.pem failed"; rc=1; }
    else
      err "splunkdir not defined for $safe_domain"; rc=1
    fi
  fi
  print_log "Reloading services: $services_list"
  systemctl reload-or-restart $(echo $services_list | sed -r 's/,/ /g;s/\.service//g;s/( |$)/.service /g') ||
    { err "Reloading $services_list failed"; rc=1; }
  return $rc
}

# Print the compose file in project directory $1
compose_file_in() {
  local f
  for f in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
    [ -r "$1/$f" ] && { echo "$1/$f"; return 0; }
  done
  return 1
}

# Print how compose service $1 picks up a new cert: caddy, nginx, postgres or restart
docker_reload_type() {
  local entry
  for entry in ${docker_reload//,/ }; do
    if [ "${entry%%:*}" = "$1" ]; then
      echo "${entry#*:}"
      return
    fi
  done
  case $1 in
    caddy|nginx|postgres) echo "$1" ;;
    *) echo restart ;;
  esac
}

# Reload service $2 in compose file $1 using reload type $3
docker_reload_service() {
  local file=$1 svc=$2
  case $3 in
    caddy)
      # --force: the config is unchanged, only the cert files are new
      docker compose -f "$file" exec -T -w /etc/caddy "$svc" \
        caddy reload --address 127.0.0.1:2019 --force ;;
    nginx)
      docker compose -f "$file" exec -T "$svc" sh -c 'nginx -t -q && nginx -s reload' ;;
    postgres)
      docker compose -f "$file" kill -s HUP "$svc" ;;
    *)
      echo "unknown reload type '$3' in docker_reload"
      return 1 ;;
  esac
}

# Reload or restart docker compose services
restart_docker() {
  [ -n "$docker_list" ] || return 0
  local default_yaml=${docker_compose_yaml:-/srv/docker/compose.yaml} rc=0
  local entry name file postgres=
  local -A services_by_file=()
  local -a files=()
  docker compose version > /dev/null 2>&1 || { err "docker compose not available"; return 1; }

  # Group services by compose file, keeping the order they first appear in
  for entry in ${docker_list//,/ }; do
    name=${entry%%=*}
    if [[ $entry == *=* ]]; then file=${entry#*=}; else file=$default_yaml; fi
    if [ -d "$file" ]; then
      file=$(compose_file_in "${file%/}") || { err "No compose file in ${entry#*=} for $name"; rc=1; continue; }
    fi
    [ -r "$file" ] || { err "Cannot read $file for $name"; rc=1; continue; }
    [ -n "${services_by_file[$file]+set}" ] || files+=("$file")
    services_by_file[$file]+=" $name"
    [ "$name" = postgres ] && postgres=1
  done

  if [ -n "$postgres" ]; then
    if [ -n "$postgresdir" ] && [ -n "$postgresuser" ]; then
      install -m 644 -o "$postgresuser" "$CA_CERT_PATH" "$postgresdir/ca.crt" &&
        install -m 644 -o "$postgresuser" "$CERT_PATH" "$postgresdir/server.crt" &&
        install -m 600 -o "$postgresuser" "$CERT_KEY_PATH" "$postgresdir/server.key" ||
        { err "Copying certs to $postgresdir failed"; rc=1; }
    else
      err "postgresdir or postgresuser not defined for $safe_domain"; rc=1
    fi
  fi
  local svc type out restart_list
  for file in "${files[@]}"; do
    restart_list=
    for svc in ${services_by_file[$file]}; do
      type=$(docker_reload_type "$svc")
      if [ "$type" != restart ]; then
        print_log "Reloading container $svc ($type) ($file)"
        if out=$(docker_reload_service "$file" "$svc" "$type" 2>&1); then
          debug_log "$out"
          continue
        fi
        print_log "Warning: reloading $svc failed, restarting instead: $out"
      fi
      restart_list+=" $svc"
    done
    [ -n "$restart_list" ] || continue
    print_log "Restarting containers:$restart_list ($file)"
    docker compose -f "$file" restart $restart_list ||
      { err "Restarting$restart_list ($file) failed"; rc=1; }
  done
  return $rc
}

# Upload, switch to, and clean up certs on a MikroTik RouterOS device
deploy_mikrotik() {
  [ -n "$mikrotik_router" ] || return 0
  local mikrotik_user=${mikrotik_user:-${SUDO_USER:-$LOGNAME}}
  local mikrotik_services=${mikrotik_services:-www-ssl}
  [ -n "$mikrotik_key" ] || { err "mikrotik_key must be defined"; return 1; }
  [ -r "$mikrotik_key" ] || { err "Cannot read $mikrotik_key"; return 1; }

  local mt_dest=$mikrotik_user@$mikrotik_router
  local mt_ssh_opts=(-i "$mikrotik_key" -o BatchMode=yes -o ConnectTimeout=15)
  local not_after mt_suffix mt_cert_name mt_ca_name mt_rsc mt_out

  # Unique name per issued cert, so the new cert never collides with the one in use
  not_after=$(openssl x509 -noout -enddate -in "$CERT_PATH" | cut -d= -f2)
  mt_suffix=$(date -u -d "$not_after" +%Y%m%d-%H%M%S 2> /dev/null) ||
    { err "Cannot read expiry date from $CERT_PATH"; return 1; }
  mt_cert_name=${safe_domain}_$mt_suffix

  # Name the intermediate by its CN (e.g. R12) so it is imported only once per intermediate
  mt_ca_name=$(openssl x509 -noout -subject -nameopt RFC2253 -in "$CA_CERT_PATH" | sed -n 's/^subject= *.*CN=\([^,]*\).*/\1/p')
  [ -z "$mt_ca_name" ] && mt_ca_name=lets-encrypt-ca

  # Use safe (no "*") file names on the router
  local mt_cert_file=$safe_domain.crt
  local mt_key_file=$safe_domain.key
  local mt_ca_file=${safe_domain}_ca.crt
  local mt_rsc_file=${safe_domain}_deploy.rsc

  mt_rsc=$(mktemp) || { err "mktemp failed"; return 1; }
  trap 'rm -f "$mt_rsc"; trap - RETURN' RETURN
  # Values from this script
  cat > "$mt_rsc" <<EOF
{
:local newName "$mt_cert_name"
:local domainName "$domain"
:local safeName "$safe_domain"
:local certFile "$mt_cert_file"
:local keyFile "$mt_key_file"
:local caFile "$mt_ca_file"
:local caName "$mt_ca_name"
:local svcList [:toarray "$mikrotik_services"]
EOF
  # RouterOS logic (quoted heredoc: no bash expansion)
  cat >> "$mt_rsc" <<'EOF'
:if ([:len [/certificate find where name=$newName]] = 0) do={
  /certificate import file-name=$certFile name=$newName passphrase=""
}
:if ([:len [/certificate find where name=$newName]] = 0) do={
  :error "deploy: import of $newName failed"
}
:if ([:len [/certificate find where name=$newName and private-key]] = 0) do={
  /certificate import file-name=$keyFile passphrase=""
}
:if ([:len [/certificate find where name=$newName and private-key]] = 0) do={
  :error "deploy: private key was not matched to $newName"
}
:if ([:len [/certificate find where common-name=$caName]] = 0) do={
  /certificate import file-name=$caFile name=$caName passphrase=""
}
:foreach s in=$svcList do={
  /ip service set [find where name=$s] certificate=$newName
  :log info "deploy: $s now uses $newName"
}
:local p1 ($domainName . "_")
:local p2 ($safeName . "_")
:foreach c in=[/certificate find where name!=$newName] do={
  :local n [/certificate get $c name]
  :local match false
  :if (($n = $domainName) || ($n = $safeName)) do={ :set match true }
  :if (([:pick $n 0 [:len $p1]] = $p1) || ([:pick $n 0 [:len $p2]] = $p2)) do={ :set match true }
  :if ($match) do={
    :if ([:len [/ip service find where certificate=$n]] = 0) do={
      /certificate remove $c
      :log info "deploy: removed old certificate $n"
    } else={
      :log warning "deploy: $n is still used by an ip service, not removed"
    }
  }
}
:foreach f in={$certFile;$keyFile;$caFile} do={
  /file remove [find where name=$f]
}
}
EOF

  print_log "Uploading $mt_cert_name to MikroTik $mikrotik_router"
  scp -q "${mt_ssh_opts[@]}" "$CERT_PATH" "$mt_dest:$mt_cert_file" &&
    scp -q "${mt_ssh_opts[@]}" "$CERT_KEY_PATH" "$mt_dest:$mt_key_file" &&
    scp -q "${mt_ssh_opts[@]}" "$CA_CERT_PATH" "$mt_dest:$mt_ca_file" &&
    scp -q "${mt_ssh_opts[@]}" "$mt_rsc" "$mt_dest:$mt_rsc_file" ||
    { err "Upload to $mikrotik_router failed"; return 1; }

  mt_out=$(ssh "${mt_ssh_opts[@]}" "$mt_dest" "/import file-name=\"$mt_rsc_file\"" 2>&1)
  ssh "${mt_ssh_opts[@]}" "$mt_dest" "/file remove [find where name=\"$mt_rsc_file\"]" > /dev/null 2>&1
  if [[ $mt_out != *"executed successfully"* ]]; then
    err "MikroTik deploy script failed on $mikrotik_router: $mt_out"
    err "Check the router log (/log print where message~\"deploy\")"
    return 1
  fi
  print_log "MikroTik $mikrotik_router: services $mikrotik_services now use $mt_cert_name"
}

## Main

rc=0
deploy_local_files || rc=1
deploy_plex || rc=1
deploy_fkb || rc=1
restart_services || rc=1
restart_docker || rc=1
deploy_mikrotik || rc=1

[ $rc -ne 0 ] && err "One or more deploy steps failed for $safe_domain"
exit $rc
