#!/usr/bin/env bash
# Собирает конфиг каждой ноды в файл с её именем (шаг 4 в README.md).
# Запуск в каталоге с controlplane.yaml и worker.yaml:  bash ../v01/gen-nodes.sh [export_file]
set -euo pipefail

patches=$(cd "$(dirname "$0")" && pwd)
export_file=$(realpath "${1:-export_file}")
vars='ip_mask_net ip_gateway ip_dns1 ip_dns2 ip_registry dns_host vip_kube_api ip_host pause_version disk_id install_image'
pause_version=$(talosctl image default | awk -F: '/pause/ {print $2}')

gen_node() ( # подоболочка: переменные одной ноды не попадают в другую
  role=$1 dns_host=$2 net='' disk_id='' install_image='' ip_host='' cis=yes kubelet_certs=''
  . "$export_file"
  if [ -f "$dns_host.env" ]; then . "./$dns_host.env"; fi
  if [ -z "$ip_host" ]; then ip_host=$(dig +short "$dns_host.$domain" | tail -1); fi
  if [ -z "$ip_host" ]; then echo "$dns_host: нет IP в DNS, задай ip_host в $dns_host.env" >&2; exit 1; fi

  files=("$patches/patch.yml")
  if [ "$role" = controlplane ]; then files+=("$patches/patch-controlplane.yml"); fi
  if [ -n "$net" ]; then files+=("$patches/$net.yml"); fi
  if [ -n "$disk_id" ]; then files+=("$patches/install-san.yml"); fi
  case "$cis" in
    no) ;;
    yes)
      files+=("$patches/patch-cis.yml")
      if [ "$role" = controlplane ]; then files+=("$patches/patch-cis-controlplane.yml"); fi
      ;;
    *) echo "$dns_host: cis может быть yes или no" >&2; exit 1 ;;
  esac
  case "$kubelet_certs" in
    '') ;;
    rotate | verify)
      files+=("$patches/patch-kubelet-certs.yml")
      if [ "$kubelet_certs" = verify ] && [ "$role" = controlplane ]; then
        files+=("$patches/patch-kubelet-certs-controlplane.yml")
      fi
      ;;
    *) echo "$dns_host: kubelet_certs может быть пустым, rotate или verify" >&2; exit 1 ;;
  esac

  script=() missing=()
  for v in $vars; do
    if [ -n "${!v:-}" ]; then
      script+=(-e "s|$v|${!v}|g")
    elif grep -hv '^ *#' "${files[@]}" | grep -q "$v"; then
      missing+=("$v")
    fi
  done
  if [ ${#missing[@]} -gt 0 ]; then echo "$dns_host: не заданы ${missing[*]}" >&2; exit 1; fi

  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  args=()
  for f in "${files[@]}"; do
    sed "${script[@]}" "$f" > "$tmp/${f##*/}"
    args+=(--patch "@$tmp/${f##*/}")
  done
  talosctl machineconfig patch "$role.yaml" "${args[@]}" -o "$tmp/out"
  sed -i '/auto: stable/d' "$tmp/out"
  talosctl validate -m metal -c "$tmp/out" >/dev/null
  mv "$tmp/out" "$dns_host"
  if grep -q 'REDACTED' "$dns_host"; then echo "$dns_host: в патче заглушка вместо сертификата" >&2; fi
  echo "$dns_host: готов ($role, $ip_host, сеть ${net:-DHCP}, диск ${disk_id:-/dev/sda}, CIS $cis, сертификаты kubelet ${kubelet_certs:-нет})"
)

. "$export_file"
for f in controlplane.yaml worker.yaml; do
  grep -qE "^ *dnsDomain: $cluster_name\.$domain( |\$)" "$f" ||
    echo "Внимание: в $f домен кластера не $cluster_name.$domain, проверь --dns-domain в talosctl gen config" >&2
done
for h in $first_master $masters_hosts; do gen_node controlplane "$h"; done
for h in $worker_hosts; do gen_node worker "$h"; done
